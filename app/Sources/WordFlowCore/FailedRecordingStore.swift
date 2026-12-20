// When the backend cannot be reached at all (crashed, restarting, still
// starting), the recording would otherwise be lost: it never got to the backend,
// so it is not in History. The app keeps such recordings here, as WAV files in
// Application Support, and sends them again once the backend is back (AC-6.7).
// Pure Foundation so it is unit-tested without the app.

import Foundation

public final class FailedRecordingStore {
    public let directory: URL
    /// Never hoard: beyond this many unsent recordings the oldest are dropped.
    public let limit: Int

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

    private func trimToLimit() {
        let files = pending()
        guard files.count > limit else { return }
        for url in files.prefix(files.count - limit) { remove(url) }
    }
}
