// AC-6.7: a dictation that never reached the backend is kept on disk by the app
// so it can be sent again, instead of being lost.

import Foundation
import Testing
@testable import WordFlowCore

struct AC_6_7_FailedRecordingTests {
    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("wordflow-unsent-\(UUID().uuidString)")
    }

    @Test("AC-6.7-c a saved recording is listed, read back intact, and removable")
    func test_save_list_remove() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FailedRecordingStore(directory: dir)
        #expect(store.count == 0)

        let bytes = Data([0x52, 0x49, 0x46, 0x46, 1, 2, 3])
        let url = try store.save(bytes)
        #expect(store.pending().map(\.lastPathComponent) == [url.lastPathComponent])
        #expect(try Data(contentsOf: url) == bytes)

        store.remove(url)
        #expect(store.count == 0)
    }

    @Test("unsent recordings are listed oldest first")
    func test_oldest_first() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FailedRecordingStore(directory: dir)
        let later = try store.save(Data([2]), now: Date(timeIntervalSince1970: 2_000))
        let earlier = try store.save(Data([1]), now: Date(timeIntervalSince1970: 1_000))
        #expect(store.pending().map(\.lastPathComponent) == [earlier, later].map(\.lastPathComponent))
    }

    @Test("the store never keeps more than its limit, dropping the oldest")
    func test_limit() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FailedRecordingStore(directory: dir, limit: 2)
        _ = try store.save(Data([1]), now: Date(timeIntervalSince1970: 1))
        let b = try store.save(Data([2]), now: Date(timeIntervalSince1970: 2))
        let c = try store.save(Data([3]), now: Date(timeIntervalSince1970: 3))
        #expect(store.pending().map(\.lastPathComponent) == [b, c].map(\.lastPathComponent))
    }
}
