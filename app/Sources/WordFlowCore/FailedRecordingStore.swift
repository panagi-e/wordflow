// When the backend cannot be reached at all (crashed, restarting, still
// starting), the recording would otherwise be lost: it never got to the backend,
// so it is not in History. The app keeps such recordings here, as WAV files in
// Application Support, and sends them again once the backend is back (AC-6.7).
// A recording the backend did answer for, but with an error (an HTTP error
// status or an unreadable reply), is retried only a few times: the attempt count
// is kept in the file name, and after `maxAttempts` the file is set aside (renamed
// to .bad) so it is never resent in a loop and no longer counts as unsent.
// Pure Foundation so it is unit-tested without the app.

import Foundation

public final class FailedRecordingStore {
    public let directory: URL
    /// Never hoard: beyond this many unsent recordings the oldest are dropped.
    public let limit: Int

    /// Rejected sends allowed per recording before it is set aside.
    public static let maxAttempts = 3

    public enum RejectionOutcome: Equatable {
        /// Kept to send again; the file now lives at this URL.
        case willRetry(URL)
        /// Rejected too often: moved aside to this URL and no longer pending.
        case setAside(URL)
    }

    public init(directory: URL, limit: Int = 20) {
        self.directory = directory
        self.limit = limit
    }

    /// ~/Library/Application Support/WordFlow/unsent-recordings
    public static func defaultDirectory(under support: URL? = nil) -> URL {
        (support ?? RuntimeLocation.applicationSupport()).appendingPathComponent("unsent-recordings")
    }

    /// Save one recording's WAV bytes. Returns the file it was written to, or
    /// throws if it could not be saved (so the caller never claims it is safe).
    @discardableResult
    public func save(_ wav: Data, now: Date = Date()) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Sortable by time; the UUID suffix keeps two saves in one millisecond apart.
        let millis = Int64(now.timeIntervalSince1970 * 1000)
        let stamp = String(format: "%015lld", millis)
        let url = directory.appendingPathComponent("\(stamp)-\(UUID().uuidString).wav")
        try wav.write(to: url, options: .atomic)
        trimToLimit()
        return url
    }

    /// The unsent recordings, oldest first.
    public func pending() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public var count: Int { pending().count }

    public func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Recordings set aside after being rejected `maxAttempts` times, oldest first.
    public func setAside() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "bad" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// How many times the backend has rejected this recording so far, read from
    /// its file name ("<stamp>-<uuid>.a<N>.wav"; no ".a<N>" means none).
    public func attempts(of url: URL) -> Int {
        let inner = url.deletingPathExtension().pathExtension
        guard inner.hasPrefix("a"), let count = Int(inner.dropFirst()) else { return 0 }
        return count
    }

    /// Note that the backend answered this recording with an error. Below
    /// `maxAttempts` it is renamed with the new count and kept for another try;
    /// at the limit it is set aside (renamed to .bad).
    @discardableResult
    public func recordRejection(_ url: URL) throws -> RejectionOutcome {
        let count = attempts(of: url) + 1
        var stem = url.deletingPathExtension()
        if attempts(of: url) > 0 { stem = stem.deletingPathExtension() }
        let name = stem.lastPathComponent
        if count >= Self.maxAttempts {
            let destination = directory.appendingPathComponent("\(name).bad")
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: url, to: destination)
            trimSetAside()
            return .setAside(destination)
        }
        let destination = directory.appendingPathComponent("\(name).a\(count).wav")
        try FileManager.default.moveItem(at: url, to: destination)
        return .willRetry(destination)
    }

    private func trimToLimit() {
        let files = pending()
        guard files.count > limit else { return }
        for url in files.prefix(files.count - limit) { remove(url) }
    }

    private func trimSetAside() {
        let files = setAside()
        guard files.count > limit else { return }
        for url in files.prefix(files.count - limit) { remove(url) }
    }
}

/// Why sending a recording to the backend failed, which decides what happens
/// to it: a transport failure (the backend never answered: down, restarting,
/// timed out) keeps it to send again as often as needed; any answer that was
/// an error (an HTTP error status, an unreadable reply) counts as a rejection.
public enum SendFailure: Equatable, Sendable {
    case unreachable
    case rejected

    public static func classify(_ error: Error) -> SendFailure {
        error is URLError ? .unreachable : .rejected
    }
}
