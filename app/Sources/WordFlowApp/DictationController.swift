// Wires the whole dictation loop together: the hotkey tap feeds the § state
// machine, whose commands drive capture, transcription, ordered insertion, and
// the pill. This is the app-side core loop of P1.

import AppKit
import Combine
import Foundation
import WordFlowCore

@MainActor
final class DictationController: ObservableObject {
    enum PillState: Equatable {
        case hidden
        case starting      // capture requested, samples not yet flowing
        case listening     // audio flowing (AC-1.6)
        case locked        // hands-free
        case processing    // transcribing
        case notice(String)  // a brief outcome message before hiding
    }

    @Published private(set) var pill: PillState = .hidden
    @Published private(set) var statusMessage: String?
    @Published private(set) var secureInputActive = false
    @Published private(set) var inFlight = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var needsAccessibility = false
    @Published private(set) var hotkeyActive = false
    /// Recordings that never reached the backend, kept on disk to send again.
    @Published private(set) var unsentCount = 0

    var isRecording: Bool { pill == .starting || pill == .listening || pill == .locked }

    private let stateMachine = HotkeyStateMachine()
    private let monitor = HotkeyMonitor()
    private let capture = MicCapture()
    private let inserter = TextInserter()
    private let client: BackendClient
    private let microphones: MicrophoneListModel
    private lazy var insertionQueue = InsertionQueue.sequenced { [weak self] sequence, text in
        self?.performInsertion(text, sequence: sequence)
    }
    /// History ids of dictations waiting in the insertion queue, by sequence, so
    /// each is marked inserted only if its own insertion really happened.
    private var dictationIDs: [Int: Int] = [:]
    /// Outcomes of insertions performed since the last notice was shown, and
    /// whether each of those dictations is in History.
    private var insertOutcomes: [Int: (outcome: InsertionOutcome, inHistory: Bool)] = [:]
    private let unsent = FailedRecordingStore(directory: FailedRecordingStore.defaultDirectory())
    private var resending = false

    private var pendingTapTick: DispatchWorkItem?
    private var wasLockedAtStop = false
    private var secureInputTimer: Timer?
    private var messageClear: DispatchWorkItem?
    private var noticeHide: DispatchWorkItem?
    private var micReadyTimeout: DispatchWorkItem?
    private let micReadyTimeoutSeconds: TimeInterval = 3
    private var accessibilityPoll: Timer?
    private var hotkey: HotkeyKind = Hotkey.appDefault
    private var cancellables = Set<AnyCancellable>()

    init(client: BackendClient, microphones: MicrophoneListModel) {
        self.client = client
        self.microphones = microphones
        monitor.onEvent = { [weak self] event in self?.feed(event) }
        monitor.isRecording = { [weak self] in self?.isRecording ?? false }
        unsentCount = unsent.count
    }

    // MARK: - Lifecycle

    func start(hotkey: HotkeyKind) {
        self.hotkey = hotkey
        monitor.setHotkey(hotkey)
        ensureHotkeyEnabled(promptIfNeeded: true)
        capture.onFirstBuffer = { [weak self] in self?.onSamplesFlowing() }
        capture.onSpeech = { [weak self] in self?.feed(.speechDetected) }
        capture.$level
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.level = $0 }
            .store(in: &cancellables)
    }

    /// Clicking the pill cancels, the same as Esc (AC-8.2-a).
    func requestCancel() {
        feed(.escape)
    }

    /// Manual dictation from the menu: works even when the hotkey is unavailable
    /// (Accessibility not granted, secure input, an unusual keyboard). Start on
    /// the first click, stop and transcribe on the next.
    func toggleDictate() {
        switch pill {
        case .hidden, .notice:
            beginCapture()
        case .starting, .listening, .locked:
            finishAndTranscribe()
        case .processing:
            break
        }
    }

    /// Whether a dictation is currently being recorded, for the menu label.
    var isDictating: Bool { isRecording }

    func stop() {
        monitor.disable()
        secureInputTimer?.invalidate()
    }

    func setHotkey(_ kind: HotkeyKind) {
        hotkey = kind
        monitor.setHotkey(kind)
    }

    /// Pause and resume disable/enable the tap, so § types normally while paused.
    func setPaused(_ paused: Bool, hotkey: HotkeyKind) {
        self.hotkey = hotkey
        if paused { monitor.disable() } else { monitor.setHotkey(hotkey); ensureHotkeyEnabled(promptIfNeeded: false) }
    }

    /// Try to enable the event tap. If it fails (Accessibility not granted),
    /// flag it, optionally trigger the system grant dialog, and poll so the
    /// hotkey turns on by itself the moment the user flips the switch.
    private func ensureHotkeyEnabled(promptIfNeeded: Bool) {
        // A modifier hotkey (e.g. Right Option) is delivered to the tap even
        // while another app holds secure input, so this works where a character
        // key like § would be suppressed. The tap needs Accessibility.
        let trusted = Accessibility.isTrusted
        hotkeyActive = trusted && monitor.enable()
        wfLog("ensureHotkeyEnabled: hotkey=\(hotkey.rawValue) active=\(hotkeyActive) trusted=\(trusted)")
        if trusted {
            needsAccessibility = false
        } else {
            needsAccessibility = true
            if promptIfNeeded { Accessibility.prompt() }
            accessibilityPoll?.invalidate()
            accessibilityPoll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, Accessibility.isTrusted else { return }
                    self.monitor.setHotkey(self.hotkey)
                    if self.monitor.enable() {
                        self.hotkeyActive = true
                        self.needsAccessibility = false
                        self.accessibilityPoll?.invalidate()
                        self.statusMessage = nil
                    }
                }
            }
        }
    }

    func openAccessibilitySettings() {
        Accessibility.openSettings()
    }

    /// Recovery: re-run the last dictation's kept audio (optionally on Whisper)
    /// and put the result on the clipboard, so a wrong transcription can be
    /// recovered rather than lost.
    func reTranscribeLast(model: String?) {
        flash("Re-transcribing the last dictation…")
        Task {
            do {
                let result = try await client.retranscribeLast(model: model)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard result.nothing_heard != true, !text.isEmpty else {
                    flash("Nothing heard in the last recording. The recording is kept.")
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                let via = model.map { " with \($0 == "whisper" ? "Whisper" : $0)" } ?? ""
                flash("Re-transcribed\(via) and copied to the clipboard. Paste with Cmd-V.")
            } catch let error as BackendHTTPError where error.status == 409 {
                flash("Nothing to re-transcribe. Turn on “Keep recent audio” in Settings first.")
            } catch let error as BackendHTTPError {
                let reason = error.detail ?? "backend error \(error.status)"
                flash("Could not re-transcribe: \(reason). The recording is kept.")
            } catch {
                flash("Could not reach the backend to re-transcribe.")
            }
        }
    }

    // MARK: - Event handling

    private func feed(_ event: HotkeyEvent) {
        let commands = stateMachine.handle(event)
        for command in commands { run(command) }
        scheduleTapTickIfNeeded()
    }

    private func scheduleTapTickIfNeeded() {
        pendingTapTick?.cancel()
        guard stateMachine.phase == .pendingTap else { return }
        let work = DispatchWorkItem { [weak self] in self?.feed(.tick) }
        pendingTapTick = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + stateMachine.doubleTapWindow + 0.05, execute: work)
    }

    private func run(_ command: HotkeyCommand) {
        switch command {
        case .startCapture:
            beginCapture()
        case .stopAndTranscribe:
            finishAndTranscribe()
        case .discardSilently:
            discard()
        case .enterLocked:
            pill = .locked
        case .cancel:
            cancel()
        }
    }

    // MARK: - Capture and transcription

    private func beginCapture() {
        guard !capture.isCapturing else { return }
        pill = .starting
        wasLockedAtStop = false
        Task {
            if MicCapture.microphonePermission() == .undetermined {
                _ = await MicCapture.requestMicrophoneAccess()
            }
            guard MicCapture.microphonePermission() == .granted else {
                pill = .hidden
                flash("Turn on Microphone access for WordFlow in System Settings.")
                stateMachine.handle(.escape)  // reset the machine
                return
            }
            do {
                try await capture.start(deviceID: microphones.captureDeviceID)
                scheduleMicReadyTimeout()
            } catch {
                pill = .hidden
                flash("The microphone could not start: \(error.localizedDescription)")
                stateMachine.handle(.escape)
            }
        }
    }

    private func onSamplesFlowing() {
        micReadyTimeout?.cancel()
        if pill == .starting { pill = .listening }
    }

    /// If no audio arrives soon after "getting mic ready", the input device is
    /// dead or wrong (a silent webcam, a Bluetooth mic that never engaged, a
    /// default that flipped). Rather than hang on the starting pill, drop it and
    /// point at the two fixes: pick another mic, or Restart WordFlow.
    private func scheduleMicReadyTimeout() {
        micReadyTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pill == .starting, self.capture.isCapturing else { return }
            wfLog("mic-ready timeout: no audio after \(self.micReadyTimeoutSeconds)s")
            let name = self.microphones.selection.uid == InputDevice.systemDefaultUID
                ? "the system-default microphone"
                : "“\(self.microphones.selection.name)”"
            Task {
                await self.capture.cancel()
                self.pill = .hidden
                self.flash("No audio from \(name). Pick another mic from the Microphone menu, or use Restart WordFlow.")
                self.stateMachine.handle(.escape)
            }
        }
        micReadyTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + micReadyTimeoutSeconds, execute: work)
    }

    private func finishAndTranscribe() {
        micReadyTimeout?.cancel()
        wasLockedAtStop = stateMachine.isLocked
        let target = inserter.frontmostTarget()
        let sequence = insertionQueue.submit()
        inFlight += 1
        pill = .processing
        let locked = wasLockedAtStop
        Task {
            let samples = await capture.stop()
            // Exact zeros mean the mic delivered no signal at all, not a quiet
            // room. Say so plainly instead of the vague "Nothing heard", and do
            // not send dead audio to the backend.
            if LevelMeter.isDigitalSilence(samples) {
                let mic = capture.openedDeviceName.map { "“\($0)”" } ?? "The microphone"
                wfLog("capture: digital silence from \(mic), not transcribed")
                insertionQueue.complete(sequence, text: nil)
                inFlight = max(0, inFlight - 1)
                let message = "\(mic) sent only silence. Reconnect it, or pick another mic."
                flash(message)
                finishWithNotice(withFlushedOutcomes(message))
                return
            }
            let wavData = AudioWAV.wav(from: samples)
            var notice = "Nothing heard."
            do {
                let result = try await client.transcribe(
                    audioBase64: wavData.base64EncodedString(), sampleRate: AudioWAV.targetSampleRate,
                    targetApp: target.app, targetBundleID: target.bundleID, locked: locked)
                if result.failed == true {
                    // The backend could not transcribe, but it kept the audio in
                    // a History entry marked failed (AC-6.7).
                    insertionQueue.complete(sequence, text: nil)
                    wfLog("transcribe: backend reported a failure: \(result.error ?? "unknown")")
                    notice = result.dictation_id != nil
                        ? "Could not transcribe. The recording is kept in History: use Recover last dictation to try again."
                        : "Could not transcribe this dictation."
                } else if result.nothing_heard {
                    insertionQueue.complete(sequence, text: nil)
                    notice = "Nothing heard."
                } else {
                    if let id = result.dictation_id { dictationIDs[sequence] = id }
                    // Inserts now, or later behind an earlier dictation still in flight.
                    insertionQueue.complete(sequence, text: result.text)
                    notice = insertionNotice()
                        ?? "Transcribed. It goes in after the dictation before it finishes."
                }
            } catch {
                wfLog("transcribe: request failed: \(error.localizedDescription)")
                insertionQueue.complete(sequence, text: nil)
                switch SendFailure.classify(error) {
                case .unreachable:
                    // The backend never answered (down, restarting, timed out), so
                    // nothing reached History. Keep the recording on disk instead.
                    notice = keepUnsent(wavData)
                case .rejected:
                    // The backend answered with an error. Keep the recording, but
                    // count this as one of its few allowed attempts.
                    notice = keepRejected(wavData)
                }
            }
            // A slot that completed without text can flush later dictations
            // queued behind it: report their outcomes too (clipboard, secure
            // input) rather than dropping them.
            inFlight = max(0, inFlight - 1)
            finishWithNotice(withFlushedOutcomes(notice))
        }
    }

    private func discard() {
        micReadyTimeout?.cancel()
        // A sub-500 ms tap with no speech: discard silently, no notice (AC-1.2-a).
        Task {
            await capture.cancel()
            if inFlight == 0 { pill = .hidden }
        }
    }

    private func cancel() {
        pendingTapTick?.cancel()
        micReadyTimeout?.cancel()
        Task {
            await capture.cancel()
            pill = inFlight > 0 ? .processing : .hidden
        }
    }

    /// Show a brief outcome in the pill, then hide it once nothing is in flight.
    private func finishWithNotice(_ message: String) {
        guard inFlight == 0 else { pill = .processing; return }
        pill = .notice(message)
        noticeHide?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .notice = self.pill, self.inFlight == 0 { self.pill = .hidden }
        }
        noticeHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    private func performInsertion(_ text: String, sequence: Int) {
        let outcome = inserter.insert(text)
        let id = dictationIDs.removeValue(forKey: sequence)
        insertOutcomes[sequence] = (outcome, id != nil)
        if let id {
            let inserted = outcome == .inserted
            Task { await client.markInserted(id, inserted: inserted) }
        }
    }

    /// Add the outcome of any later dictations this one flushed out of the
    /// queue (it completed without text of its own) to its notice.
    private func withFlushedOutcomes(_ notice: String) -> String {
        guard let flushed = insertionNotice() else { return notice }
        return "\(notice) The dictation after it: \(flushed)"
    }

    /// The notice for the insertions just performed (one, or several flushed
    /// together in spoken order), reporting the one that most needs attention.
    /// Nil when nothing was inserted yet (still waiting on an earlier dictation).
    /// Only says "in History" when the backend really recorded the dictations.
    private func insertionNotice() -> String? {
        let recorded = Array(insertOutcomes.values)
        insertOutcomes.removeAll()
        guard !recorded.isEmpty else { return nil }
        let outcomes = recorded.map { $0.outcome }
        let inHistory = recorded.allSatisfy { $0.inHistory }
        if outcomes.contains(.refusedSecureField) {
            let who = inserter.secureInputHolder().map { "\($0) has secure input on" }
                ?? "an app has secure input on"
            let saved = inHistory ? " The text is in History." : ""
            return "Blocked: \(who), which also disables the hotkey. Quit that app or use another field.\(saved)"
        }
        if outcomes.contains(.clipboard) {
            let saved = inHistory ? " (and in History)" : ""
            return "No text field focused, so it is on the clipboard\(saved)."
        }
        if outcomes.contains(.inserted) { return "Inserted" }
        return "Nothing to insert."
    }

    // MARK: - Unsent recordings

    /// Keep a recording the backend never received, and say exactly what
    /// happened to it.
    private func keepUnsent(_ wav: Data) -> String {
        do {
            try unsent.save(wav)
            unsentCount = unsent.count
            return "Could not reach the backend. The recording is saved and will be sent when the backend is back."
        } catch {
            wfLog("could not save the unsent recording: \(error.localizedDescription)")
            return "Could not reach the backend, and the recording could not be saved."
        }
    }

    /// Keep a recording the backend answered with an error, with that answer
    /// counted as one attempt, so it is retried only a few times.
    private func keepRejected(_ wav: Data) -> String {
        do {
            let url = try unsent.save(wav)
            try unsent.recordRejection(url)
            unsentCount = unsent.count
            return "The backend reported an error. The recording is saved; send it again from the menu."
        } catch {
            wfLog("could not save the rejected recording: \(error.localizedDescription)")
            return "The backend reported an error, and the recording could not be saved."
        }
    }

    /// Send recordings kept while the backend was unreachable. Each one that the
    /// backend answers for lands in History and its file is removed; the first
    /// that cannot reach the backend stops the run and keeps the rest. One the
    /// backend answers with an error is kept with the attempt counted, and set
    /// aside after FailedRecordingStore.maxAttempts so it is never resent in a
    /// loop. Called
    /// automatically when the backend is ready, and from the menu (which also
    /// copies the recovered text to the clipboard).
    func resendUnsent(copyToClipboard: Bool) {
        guard !resending else { return }
        let files = unsent.pending()
        unsentCount = files.count
        guard !files.isEmpty else {
            if copyToClipboard { flash("There are no unsent dictations.") }
            return
        }
        resending = true
        Task {
            var texts: [String] = []
            var failedInHistory = 0
            var stillWaiting = 0
            var rejected = 0
            var setAside = 0
            sending: for (index, url) in files.enumerated() {
                guard let data = try? Data(contentsOf: url) else {
                    unsent.remove(url)
                    continue
                }
                do {
                    let result = try await client.transcribe(
                        audioBase64: data.base64EncodedString(), sampleRate: AudioWAV.targetSampleRate,
                        targetApp: nil, targetBundleID: nil, locked: false)
                    // The backend has it now: in History as text, or as a failed
                    // entry with the audio kept. Either way the local copy can go.
                    unsent.remove(url)
                    if result.failed == true {
                        failedInHistory += 1
                    } else if !result.nothing_heard {
                        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { texts.append(text) }
                    }
                } catch {
                    switch SendFailure.classify(error) {
                    case .unreachable:
                        stillWaiting = files.count - index
                        break sending
                    case .rejected:
                        wfLog("resend: backend error for \(url.lastPathComponent): \(error.localizedDescription)")
                        do {
                            switch try unsent.recordRejection(url) {
                            case .willRetry: rejected += 1
                            case .setAside: setAside += 1
                            }
                        } catch {
                            // Could not rename it: drop it rather than resend it forever.
                            unsent.remove(url)
                            setAside += 1
                        }
                    }
                }
            }
            resending = false
            unsentCount = unsent.count
            var parts: [String] = []
            if !texts.isEmpty {
                let noun = texts.count == 1 ? "dictation" : "dictations"
                if copyToClipboard {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(texts.joined(separator: " "), forType: .string)
                    parts.append("Recovered \(texts.count) unsent \(noun) into History and copied to the clipboard.")
                } else {
                    parts.append("Recovered \(texts.count) unsent \(noun) into History.")
                }
            }
            if failedInHistory > 0 {
                parts.append("\(failedInHistory) could not be transcribed; the audio is kept in History.")
            }
            if rejected > 0 {
                parts.append("\(rejected) got a backend error and will be tried again later.")
            }
            if setAside > 0 {
                let noun = setAside == 1 ? "recording" : "recordings"
                parts.append("\(setAside) \(noun) failed \(FailedRecordingStore.maxAttempts) times and "
                             + "\(setAside == 1 ? "was" : "were") set aside in the unsent-recordings folder.")
            }
            if stillWaiting > 0 {
                parts.append("\(stillWaiting) still waiting for the backend.")
            }
            if !parts.isEmpty { flash(parts.joined(separator: " ")) }
        }
    }

    // MARK: - Secure input

    private func startSecureInputPolling() {
        secureInputTimer?.invalidate()
        secureInputTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let active = self.inserter.isSecureInputActive()
                if active != self.secureInputActive {
                    self.secureInputActive = active
                    if active {
                        let who = self.inserter.secureInputHolder().map { "\($0) has secure input on" }
                            ?? "an app has secure input on"
                        self.flash("\(who), so the hotkey is blocked until you quit it or move away from it.")
                    }
                }
            }
        }
    }

    // MARK: - Messages

    private func flash(_ message: String) {
        statusMessage = message
        messageClear?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.statusMessage = nil }
        messageClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }
}
