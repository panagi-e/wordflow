// Backend provisioning at first run. The shipped app needs no Python or uv on
// the machine: on first launch it provisions the backend into Application
// Support, once per Mac, with a progress view rather than a terminal. Ported
// from Polenta; the installer steps are injected so tests drive every outcome
// without a network or a real toolchain (AC-12.1-b).

import CryptoKit
import Foundation

public enum RuntimeLocation {
    /// ~/Library/Application Support/WordFlow
    public static func applicationSupport() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("WordFlow")
    }

    /// The provisioned environment, kept separate from the data folder.
    public static func runtimeDirectory(under support: URL? = nil) -> URL {
        (support ?? applicationSupport()).appendingPathComponent("runtime")
    }

    /// The user's portable data folder (history, dictionary, config, logs).
    public static func dataDirectory(under support: URL? = nil) -> URL {
        (support ?? applicationSupport()).appendingPathComponent("data")
    }

    /// The Hugging Face model cache, rebuilt per Mac by the downloader.
    public static func modelsDirectory(under support: URL? = nil) -> URL {
        (support ?? applicationSupport()).appendingPathComponent("models")
    }

    public static func markerFile(runtime: URL) -> URL {
        runtime.appendingPathComponent(".provisioned")
    }

    /// The interpreter of the provisioned environment.
    public static func venvPython(runtime: URL) -> URL {
        runtime.appendingPathComponent("venv/bin/python3")
    }

    /// Written only after the speech models downloaded completely, so an
    /// interrupted download is resumed on the next launch instead of skipped.
    public static func modelsMarkerFile(under support: URL? = nil) -> URL {
        (support ?? applicationSupport()).appendingPathComponent(".models-ready")
    }
}

/// A short, stable digest of the backend bundled in the app (its source, its
/// pyproject.toml and uv.lock). It goes into the provisioning marker, so a new
/// app version, or any change to the bundled backend, re-provisions the runtime
/// instead of running the old backend code forever.
public enum BackendFingerprint {
    public static func of(directory: URL) -> String {
        let fm = FileManager.default
        guard let walker = fm.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return "none" }
        var files: [(String, URL)] = []
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        for case let url as URL in walker {
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            if path.contains("/__pycache__/") || url.pathExtension == "pyc" { continue }
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile else { continue }
            let relative = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
            files.append((relative, url))
        }
        var hasher = SHA256()
        for (relative, url) in files.sorted(by: { $0.0 < $1.0 }) {
            hasher.update(data: Data(relative.utf8))
            hasher.update(data: Data([0]))
            if let data = try? Data(contentsOf: url) { hasher.update(data: data) }
            hasher.update(data: Data([0]))
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16))
    }
}

/// The marker's content; bump to force re-provisioning after a breaking runtime
/// change. Re-provisioning over a complete runtime is quick: only the backend
/// package reinstalls.
/// 1: the initial WordFlow backend (FastAPI, MLX speech models, cleanup,
///    dictionary, history).
/// 2: audio level normalisation, ffmpeg-free Parakeet with a long-audio chunking
///    safety valve, single-thread model executor, and the keep-recent-audio
///    recovery path (re-transcribe last, prune to the last few).
public let runtimeVersion = "2"

/// The marker content a complete install of this app writes: the runtime layout
/// version, the app version (CFBundleShortVersionString, stamped from the
/// release tag) and the bundled backend's fingerprint. Any difference means the
/// runtime on disk was built for another backend and must be re-provisioned.
public func provisioningMarker(appVersion: String, backendFingerprint: String) -> String {
    "\(runtimeVersion) app=\(appVersion) backend=\(backendFingerprint)"
}

public protocol RuntimeInstalling {
    /// Fetch the standalone CPython build for Apple Silicon.
    func fetchPython(into runtime: URL) throws
    /// Create the environment with uv.
    func createEnvironment(at runtime: URL) throws
    /// Install the pinned dependencies (from the bundled uv.lock).
    func installDependencies(at runtime: URL) throws
    /// Start the backend once and check it imports.
    func verifyBackendStarts(at runtime: URL) throws
}

public final class Provisioner {
    public enum State: Equatable {
        case notStarted
        case inProgress(step: String)
        case ready
        case failed(String)
    }

    public private(set) var state: State = .notStarted
    public var onStep: ((String) -> Void)?

    private let runtime: URL
    private let installer: RuntimeInstalling
    private let marker: String

    /// `marker` is what a complete run writes; pass `provisioningMarker(...)`
    /// in the app so an update re-provisions.
    public init(runtime: URL, installer: RuntimeInstalling, marker: String = runtimeVersion) {
        self.runtime = runtime
        self.installer = installer
        self.marker = marker
    }

    /// True when the runtime is absent, incomplete, or built for another
    /// backend: the marker is missing (an interrupted install never writes it),
    /// differs from `marker` (an older app version or backend), or the
    /// environment's interpreter is gone. The app then offers setup again,
    /// which resumes over whatever is already there.
    public static func needsProvisioning(runtime: URL, marker: String = runtimeVersion) -> Bool {
        let file = RuntimeLocation.markerFile(runtime: runtime)
        guard let content = try? String(contentsOf: file, encoding: .utf8),
              content.trimmingCharacters(in: .whitespacesAndNewlines) == marker else { return true }
        let python = RuntimeLocation.venvPython(runtime: runtime).path
        return !FileManager.default.isExecutableFile(atPath: python)
    }

    /// True when the runtime is absent or incomplete; false when present and
    /// valid. A directory without a matching marker is a partial install.
    public static func isFirstRun(runtime: URL) -> Bool {
        needsProvisioning(runtime: runtime)
    }

    /// Runs every step in order. Steps are idempotent, so a previous partial
    /// attempt is simply run over. Only a complete run writes the marker; any
    /// existing marker is removed first, so a run interrupted part-way (even
    /// over a previously complete runtime) is detected on the next launch.
    @discardableResult
    public func provision() -> State {
        let steps: [(String, (URL) throws -> Void)] = [
            ("Fetching Python", installer.fetchPython(into:)),
            ("Creating the environment", installer.createEnvironment(at:)),
            ("Installing the backend", installer.installDependencies(at:)),
            ("Checking the backend starts", installer.verifyBackendStarts(at:)),
        ]
        do {
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
            let markerFile = RuntimeLocation.markerFile(runtime: runtime)
            if FileManager.default.fileExists(atPath: markerFile.path) {
                try FileManager.default.removeItem(at: markerFile)
            }
            for (name, step) in steps {
                state = .inProgress(step: name)
                onStep?(name)
                try step(runtime)
            }
            try marker.write(
                to: RuntimeLocation.markerFile(runtime: runtime), atomically: true, encoding: .utf8)
            state = .ready
        } catch {
            state = .failed(
                "Setting up the backend did not finish: \(error.localizedDescription) "
                + "Check the network is available and press Retry.")
        }
        return state
    }
}
