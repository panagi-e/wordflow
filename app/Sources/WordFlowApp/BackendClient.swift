// The HTTP client for the local backend on 127.0.0.1:8770. Every request
// carries the shared token from the data folder's api_token file, which the
// backend creates at startup; URLs are built with BackendURL so user text
// (search queries, dictionary entries) is percent-encoded exactly once.

import Foundation
import WordFlowCore

struct BackendError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct HealthStatus: Codable {
    let status: String
    let active_model: String
    let model_loaded: Bool
    let loading: Bool
}

struct TranscriptionResult: Codable {
    let dictation_id: Int?
    let raw: String
    let text: String
    let nothing_heard: Bool
    let flags: [String]
    /// True when the model failed: the dictation is in History marked failed,
    /// with its audio kept for re-transcription. Optional for older backends.
    let failed: Bool?
    let error: String?
}

struct HistoryEntry: Codable, Identifiable, Hashable {
    let id: Int
    let created_at: String
    let target_app: String?
    let model: String
    let raw_text: String
    let cleaned_text: String
    let inserted: Int
    let taught_entries: [String]?
    /// "ok", or "failed" when transcription failed and the audio is kept.
    let status: String?

    var isFailed: Bool { status == "failed" }
}

struct DictionaryEntryDTO: Codable, Identifiable, Hashable {
    var id: String { canonical }
    let canonical: String
    let hints: [String]
    let source_dictation_id: Int?
}

final class BackendClient: @unchecked Sendable {
    let baseURL: URL
    let port: Int
    private let session: URLSession
    private let tokenFile: URL
    private let tokenLock = NSLock()
    private var cachedToken: String?

    init(port: Int = 8770, tokenFile: URL? = nil) {
        self.port = port
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.tokenFile = tokenFile ?? Self.defaultTokenFile()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        self.session = URLSession(configuration: configuration)
    }

    /// Where the backend writes its token: the data folder named in the
    /// config.json the app hands it, falling back to the default data folder.
    static func defaultTokenFile() -> URL {
        let directory = BackendToken.dataDirectory(fromConfig: AppSetup.configPath())
            ?? AppSetup.dataDirectory()
        return BackendToken.file(inDataDirectory: directory)
    }

    func health() async throws -> HealthStatus {
        try await get("/health")
    }

    /// The core loop: hand the captured audio to the backend and get cleaned
    /// text back. The app inserts it and records nothing further.
    func transcribe(audioBase64: String, sampleRate: Int, targetApp: String?,
                    targetBundleID: String?, locked: Bool) async throws -> TranscriptionResult {
        struct Payload: Encodable {
            let audio_base64: String
            let sample_rate: Int
            let target_app: String?
            let target_bundle_id: String?
            let locked: Bool
        }
        return try await send("POST", "/transcribe", body: Payload(
            audio_base64: audioBase64, sample_rate: sampleRate,
            target_app: targetApp, target_bundle_id: targetBundleID, locked: locked))
    }

    func markInserted(_ dictationID: Int, inserted: Bool) async {
        struct Payload: Encodable { let inserted: Bool }
        _ = try? await sendVoid("PUT", "/history/\(dictationID)/inserted",
                                body: Payload(inserted: inserted))
    }

    func history(query: String? = nil) async throws -> [HistoryEntry] {
        let items: [(String, String)] = query.map { [("q", $0)] } ?? []
        return try await get("/history", query: items)
    }

    func deleteHistory(_ id: Int) async throws {
        _ = try await sendVoid("DELETE", "/history/\(id)", body: Optional<Int>.none)
    }

    func clearHistory() async throws {
        _ = try await sendVoid("POST", "/history/clear", body: Optional<Int>.none)
    }

    struct CorrectionOffer: Codable { let heard: String; let corrected: String }
    struct CorrectionResult: Codable { let saved: Bool; let offer: CorrectionOffer? }

    func correct(_ id: Int, text: String) async throws -> CorrectionOffer? {
        struct Payload: Encodable { let text: String }
        let result: CorrectionResult = try await send("POST", "/history/\(id)/correct", body: Payload(text: text))
        return result.offer
    }

    func dictionary() async throws -> [DictionaryEntryDTO] {
        try await get("/dictionary")
    }

    func addDictionaryEntry(canonical: String, hints: [String], sourceDictationID: Int?) async throws {
        struct Payload: Encodable { let canonical: String; let hints: [String]; let source_dictation_id: Int? }
        _ = try await sendVoid("POST", "/dictionary",
                               body: Payload(canonical: canonical, hints: hints, source_dictation_id: sourceDictationID))
    }

    func deleteDictionaryEntry(_ canonical: String) async throws {
        // A query parameter, not a path segment, so any spelling (spaces, "/",
        // "+") reaches the backend intact. BackendURL encodes it exactly once.
        _ = try await sendVoid("DELETE", "/dictionary", query: [("canonical", canonical)],
                               body: Optional<Int>.none)
    }

    func switchModel(_ name: String) async throws {
        struct Payload: Encodable { let name: String }
        _ = try await sendVoid("POST", "/model", body: Payload(name: name))
    }

    struct BakeoffResult: Codable, Identifiable { var id: String { model }; let model: String; let text: String; let error: String? }
    struct AccuracyScore: Codable, Identifiable { var id: String { model }; let model: String; let wer: Double; let reference_words: Int; let transcript: String; let error: String? }
    struct AccuracyRun: Codable, Identifiable { let id: Int; let created_at: String; let model: String; let wer: Double; let reference_words: Int }

    func bakeoff(audioBase64: String, sampleRate: Int) async throws -> [BakeoffResult] {
        struct Payload: Encodable { let audio_base64: String; let sample_rate: Int }
        struct Response: Codable { let results: [BakeoffResult] }
        let response: Response = try await send("POST", "/bakeoff", body: Payload(audio_base64: audioBase64, sample_rate: sampleRate))
        return response.results
    }

    func accuracy(audioBase64: String, referenceText: String, sampleRate: Int) async throws -> [AccuracyScore] {
        struct Payload: Encodable { let audio_base64: String; let reference_text: String; let sample_rate: Int }
        struct Response: Codable { let scores: [AccuracyScore] }
        let response: Response = try await send("POST", "/accuracy", body: Payload(audio_base64: audioBase64, reference_text: referenceText, sample_rate: sampleRate))
        return response.scores
    }

    func accuracyRuns() async throws -> [AccuracyRun] {
        try await get("/accuracy")
    }

    struct RetranscribeResult: Codable { let text: String; let dictation_id: Int?; let nothing_heard: Bool? }

    /// Re-run the most recent kept dictation's audio, optionally on another model.
    func retranscribeLast(model: String?) async throws -> RetranscribeResult {
        struct Payload: Encodable { let model: String? }
        return try await send("POST", "/history/retranscribe-last", body: Payload(model: model))
    }

    /// Re-run one history entry's kept audio (e.g. a failed dictation).
    func retranscribe(_ id: Int, model: String?) async throws -> RetranscribeResult {
        struct Payload: Encodable { let model: String? }
        return try await send("POST", "/history/\(id)/retranscribe", body: Payload(model: model))
    }

    func keepAudio() async throws -> Bool {
        struct Response: Codable { let keep_audio: Bool }
        let response: Response = try await get("/settings")
        return response.keep_audio
    }

    func setKeepAudio(_ on: Bool) async throws {
        struct Payload: Encodable { let key: String; let value: Bool }
        _ = try await sendVoid("PUT", "/settings", body: Payload(key: "keep_audio", value: on))
    }

    func cleanupToggles() async throws -> [String: Bool] {
        try await get("/cleanup")
    }

    func setCleanupToggles(_ toggles: [String: Bool]) async throws {
        struct Payload: Encodable { let toggles: [String: Bool] }
        _ = try await sendVoid("PUT", "/cleanup", body: Payload(toggles: toggles))
    }

    // MARK: - Plumbing

    private func makeRequest(_ method: String, _ path: String, query: [(String, String)]) throws -> URLRequest {
        guard let url = BackendURL.make(base: baseURL, path: path, query: query) else {
            throw BackendError(message: "Could not build a backend URL for \(path).")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    private func get<T: Decodable>(_ path: String, query: [(String, String)] = []) async throws -> T {
        let request = try makeRequest("GET", path, query: query)
        return try await perform(request, path: path)
    }

    private func send<T: Decodable, B: Encodable>(_ method: String, _ path: String, body: B) async throws -> T {
        var request = try makeRequest(method, path, query: [])
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await perform(request, path: path)
    }

    @discardableResult
    private func sendVoid<B: Encodable>(_ method: String, _ path: String, query: [(String, String)] = [],
                                        body: B?) async throws -> Bool {
        var request = try makeRequest(method, path, query: query)
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (_, http) = try await execute(request)
        guard (200..<300).contains(http.statusCode) else {
            throw BackendError(message: "The backend answered with an error for \(path).")
        }
        return true
    }

    private func perform<T: Decodable>(_ request: URLRequest, path: String) async throws -> T {
        let (data, http) = try await execute(request)
        guard (200..<300).contains(http.statusCode) else {
            throw BackendError(message: "The backend answered with an error for \(path).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Send with the token attached. The backend writes the token file only
    /// once it starts, and a fresh data folder gets a new token, so on 401/403
    /// the file is read again and the request retried once if it changed.
    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let sent = currentToken(reload: false)
        let first = try await attempt(request, token: sent)
        guard first.1.statusCode == 401 || first.1.statusCode == 403 else { return first }
        let fresh = currentToken(reload: true)
        guard let fresh, fresh != sent else { return first }
        return try await attempt(request, token: fresh)
    }

    private func attempt(_ request: URLRequest, token: String?) async throws -> (Data, HTTPURLResponse) {
        var request = request
        if let token {
            request.setValue(token, forHTTPHeaderField: BackendToken.header)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BackendError(message: "The backend sent an unexpected response.")
        }
        return (data, http)
    }

    private func currentToken(reload: Bool) -> String? {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if reload || cachedToken == nil {
            cachedToken = BackendToken.read(from: tokenFile)
        }
        return cachedToken
    }
}
