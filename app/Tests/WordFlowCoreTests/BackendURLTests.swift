// The backend URL rules: user text is percent-encoded exactly once, "?" starts
// a real query, and the token file is read the way the backend writes it.

import Foundation
import Testing
@testable import WordFlowCore

struct BackendURLTests {
    private let base = URL(string: "http://127.0.0.1:8770")!

    @Test("history search puts q in the query, encoded once")
    func historySearchQuery() {
        let url = BackendURL.make(base: base, path: "/history", query: [("q", "hello world")])
        #expect(url?.absoluteString == "http://127.0.0.1:8770/history?q=hello%20world")
        #expect(url?.path == "/history")
    }

    @Test("query values escape &, =, + and #")
    func queryReservedCharacters() {
        let url = BackendURL.make(base: base, path: "/history", query: [("q", "C++ & a=b #1")])
        #expect(url?.absoluteString == "http://127.0.0.1:8770/history?q=C%2B%2B%20%26%20a%3Db%20%231")
    }

    @Test("no query leaves the path alone")
    func plainPath() {
        let url = BackendURL.make(base: base, path: "/history/12/inserted")
        #expect(url?.absoluteString == "http://127.0.0.1:8770/history/12/inserted")
    }

    @Test("dictionary entries with spaces and slashes are encoded once")
    func dictionaryDelete() {
        let byQuery = BackendURL.make(base: base, path: "/dictionary", query: [("canonical", "New York")])
        #expect(byQuery?.absoluteString == "http://127.0.0.1:8770/dictionary?canonical=New%20York")
        let segment = BackendURL.encode("TCP/IP")
        #expect(segment == "TCP%2FIP")
        let byPath = BackendURL.make(base: base, path: "/dictionary/\(BackendURL.encode("Claude Code"))")
        #expect(byPath?.absoluteString == "http://127.0.0.1:8770/dictionary/Claude%20Code")
    }

    @Test("non-ASCII text is percent-encoded as UTF-8")
    func unicode() {
        #expect(BackendURL.encode("café") == "caf%C3%A9")
    }

    @Test("a trailing slash on the base does not double up")
    func trailingSlash() {
        let url = BackendURL.make(base: URL(string: "http://127.0.0.1:8770/")!, path: "/health")
        #expect(url?.absoluteString == "http://127.0.0.1:8770/health")
    }
}

struct BackendTokenTests {
    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wordflow-token-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a missing or empty token file reads as nil")
    func missingToken() throws {
        let dir = tempDirectory()
        let file = BackendToken.file(inDataDirectory: dir)
        #expect(file.lastPathComponent == "api_token")
        #expect(BackendToken.read(from: file) == nil)
        try Data("\n".utf8).write(to: file)
        #expect(BackendToken.read(from: file) == nil)
    }

    @Test("the token is read trimmed")
    func readsToken() throws {
        let file = BackendToken.file(inDataDirectory: tempDirectory())
        try Data("abc123\n".utf8).write(to: file)
        #expect(BackendToken.read(from: file) == "abc123")
    }

    @Test("the data folder comes from config.json data_path")
    func dataDirectoryFromConfig() throws {
        let dir = tempDirectory()
        let config = dir.appendingPathComponent("config.json")
        #expect(BackendToken.dataDirectory(fromConfig: config) == nil)
        try Data(#"{"data_path": "/tmp/wf-data", "backend_port": 8770}"#.utf8).write(to: config)
        #expect(BackendToken.dataDirectory(fromConfig: config)?.path == "/tmp/wf-data")
    }
}
