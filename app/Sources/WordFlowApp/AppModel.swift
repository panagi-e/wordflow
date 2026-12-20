// The app's shared state: the supervised backend, the dictation controller, the
// microphone list, the pill, and the persisted hotkey and model choice. On first
// launch of the installed app it provisions the Python backend into Application
// Support before booting it (AC-12.1-b); in a dev run the backend is found via
// environment variables and setup is skipped.

import AppKit
import Combine
import Foundation
import SwiftUI
import WordFlowCore

@MainActor
final class AppModel: ObservableObject {
    let client = BackendClient()
    let microphones = MicrophoneListModel()
    let controller: DictationController
    let supervisor: BackendSupervisor
    private let pillController = PillController()
    private let setupWindow = SetupWindowController()

    @Published var hotkeyKind: HotkeyKind {
        didSet {
            HotkeyPreference(store: UserDefaults.standard).save(hotkeyKind)
            controller.setHotkey(hotkeyKind)
        }
    }
    @Published var paused = false {
        didSet { controller.setPaused(paused, hotkey: hotkeyKind) }
    }
    @Published private(set) var activeModel = "parakeet"
    @Published private(set) var backendState: BackendSupervisor.State = .starting
    @Published var settingsTab: SettingsTab = .general

    /// First-run setup progress, shown in the setup window.
    enum SetupPhase: Equatable {
        case ready
        case needsSetup
        case working(String)
        case failed(String)
    }
    @Published private(set) var setup: SetupPhase = .ready

    enum SettingsTab: Hashable {
        case general, microphone, model, cleanup, dictationData
    }

    private let configPath: String
    private var cancellables = Set<AnyCancellable>()

    init() {
        // Right Option by default: every Mac keyboard has it (MacBook built-in
        // keyboards have no Right Control), and as a modifier it works even while
        // another app holds macOS secure input (which suppresses character keys
        // like § but not modifier events). A key the user saved is kept, and an
        // upgrade from a build that defaulted to Right Control (saving nothing)
        // keeps Right Control. Another key can be picked in Settings. Checked
        // before AppSetup.ensure() creates the data folder.
        let kind = HotkeyPreference(store: UserDefaults.standard).restoreOrMigrate(
            defaultKind: Hotkey.appDefault,
            existingInstall: HotkeyPreference.previousInstallExists(
                applicationSupport: RuntimeLocation.applicationSupport()))
        self.hotkeyKind = kind

        let config = AppSetup.ensure()
        self.configPath = config.path
        self.controller = DictationController(client: client, microphones: microphones)
        self.supervisor = BackendSupervisor(client: client, configPath: config.path)

        controller.start(hotkey: kind)
        pillController.attach(to: controller)

        // The health poll republishes the state every few seconds even when it
        // has not changed, so only real changes are handled here, and kept
        // recordings are resent only on the transition into a loaded backend.
        supervisor.$state
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                let wasReady = Self.isReady(self.backendState)
                self.backendState = state
                if case .running(let model, _) = state {
                    self.activeModel = model
                }
                // Send any dictation kept while the backend was unreachable.
                if Self.isReady(state), !wasReady, self.controller.unsentCount > 0 {
                    self.controller.resendUnsent(copyToClipboard: false)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controller.stop()
                self?.supervisor.stop()
            }
        }

        // Boot the backend if it is fully set up for this app version;
        // otherwise present setup (first run, an install that was interrupted,
        // or an update whose backend differs) and boot once it finishes.
        if Self.isSetUp() {
            setup = .ready
            supervisor.start()
        } else {
            setup = .needsSetup
            setupWindow.present(model: self)
            // An interrupted setup or an app update: carry on without waiting
            // for a click (a brand-new install still asks first).
            if Self.hasPreviousInstall() { runSetup() }
        }
    }

    /// Whether the backend can run as is. A dev run (WORDFLOW_BACKEND_PYTHON)
    /// is trusted. Otherwise the provisioned runtime must carry the marker for
    /// this bundle's version and backend (written only after a complete,
    /// verified install), and the speech models must have finished downloading.
    /// The interpreter merely existing is not enough: an interrupted install
    /// leaves one behind.
    static func isSetUp() -> Bool {
        if ProcessInfo.processInfo.environment["WORDFLOW_BACKEND_PYTHON"] != nil {
            return BackendSupervisor.pythonExecutable() != nil
        }
        guard let installer = RealRuntimeInstaller() else {
            // No bundled backend to install from: run whatever is provisioned.
            return BackendSupervisor.pythonExecutable() != nil
        }
        let runtime = RuntimeLocation.runtimeDirectory()
        return !Provisioner.needsProvisioning(runtime: runtime, marker: installer.expectedMarker())
            && modelsPresent()
    }

    nonisolated private static func isReady(_ state: BackendSupervisor.State) -> Bool {
        if case .running(_, true) = state { return true }
        return false
    }

    /// Whether the setup still to do is an update or a resume rather than a
    /// first run, for the setup window's wording.
    static func hasPreviousInstall() -> Bool {
        FileManager.default.fileExists(atPath: RuntimeLocation.runtimeDirectory().path)
    }

    // MARK: - First-run setup

    /// Bring the setup window back (it can be closed before setup finishes).
    func showSetup() {
        setupWindow.present(model: self)
    }

    func runSetup() {
        guard let installer = RealRuntimeInstaller() else {
            setup = .failed("This build is missing its bundled backend, so it cannot set itself up.")
            return
        }
        setup = .working("Starting…")
        let runtime = RuntimeLocation.runtimeDirectory()
        let configPath = self.configPath
        let marker = installer.expectedMarker()
        Task.detached(priority: .userInitiated) {
            // Re-run the install whenever the runtime is not complete for this
            // bundle; every step is idempotent, so an interrupted attempt resumes.
            if Provisioner.needsProvisioning(runtime: runtime, marker: marker) {
                let provisioner = Provisioner(runtime: runtime, installer: installer, marker: marker)
                provisioner.onStep = { step in
                    Task { @MainActor in self.setup = .working(step) }
                }
                let result = provisioner.provision()
                if case .failed(let message) = result {
                    await MainActor.run { self.setup = .failed(message) }
                    return
                }
            }
            // Fetch the speech models if they are not already in the cache.
            if !Self.modelsPresent() {
                await MainActor.run { self.setup = .working("Downloading the speech models (about 2 GB, once)…") }
                do {
                    try Self.downloadModels(runtime: runtime, configPath: configPath)
                    // Only now is the download known to be complete.
                    try? "1".write(to: RuntimeLocation.modelsMarkerFile(), atomically: true, encoding: .utf8)
                } catch {
                    await MainActor.run {
                        self.setup = .failed(error.localizedDescription)
                    }
                    return
                }
            }
            await MainActor.run {
                self.setup = .ready
                self.setupWindow.dismiss()
                self.supervisor.start()
            }
        }
    }

    /// Whether the speech models finished downloading: the marker written after
    /// a successful download, and the model still in the Hugging Face cache. A
    /// cache folder alone is not enough, since an interrupted download leaves
    /// one behind; the downloader then resumes it (and succeeds offline when
    /// the cache is already complete).
    nonisolated static func modelsPresent() -> Bool {
        let hub = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        let parakeet = hub.appendingPathComponent("models--mlx-community--parakeet-tdt-0.6b-v2")
        return FileManager.default.fileExists(atPath: RuntimeLocation.modelsMarkerFile().path)
            && FileManager.default.fileExists(atPath: parakeet.path)
    }

    nonisolated private static func downloadModels(runtime: URL, configPath: String) throws {
        let python = runtime.appendingPathComponent("venv/bin/python3")
        let process = Process()
        process.executableURL = python
        process.arguments = ["-m", "wordflow.download", configPath]
        // No progress bars: they flood stderr, and nothing else needs them.
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        // Drain stderr before waiting: a full, unread pipe would block the
        // downloader forever and setup would hang.
        let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            // The downloader ends with one plain sentence on stderr (no
            // traceback); show that line.
            let output = String(data: errorData, encoding: .utf8) ?? ""
            let lastLine = output.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .last(where: { !$0.isEmpty }) ?? ""
            let message = lastLine.isEmpty
                ? "The speech models could not be downloaded. Check the internet connection and press Try again."
                : String(lastLine.prefix(400))
            throw NSError(domain: "WordFlow", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func switchModel(_ name: String) {
        activeModel = name
        Task { try? await client.switchModel(name) }
    }

    var backendSummary: String {
        switch setup {
        case .needsSetup, .failed: return "Setup is not finished"
        case .working: return "Setting up…"
        case .ready: break
        }
        switch backendState {
        case .starting: return "Starting the backend…"
        case .running(let model, let loaded):
            return loaded ? "Ready with \(model)" : "Loading \(model)…"
        case .down(let message): return message
        }
    }
}
