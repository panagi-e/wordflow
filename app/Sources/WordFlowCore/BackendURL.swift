// URL building and the shared-secret token for the local backend API. Kept in
// WordFlowCore, free of networking, so the encoding rules are unit-tested.
//
// URL.appendingPathComponent must not be used for backend routes: it escapes
// "?" into the path (so "/history?q=..." became "/history%3Fq=...", a 404) and
// re-escapes "%" (so a pre-encoded "New%20York" became "New%2520York").

import Foundation

public enum BackendURL {
    /// RFC 3986 unreserved characters, the only ones left unescaped. ASCII on
    /// purpose: CharacterSet.alphanumerics would let non-ASCII letters through.
    public static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Percent-encode user text for use as one path segment or one query name
    /// or value. "/", "?", "#", "&", "=", "+" and spaces are all escaped.
    public static func encode(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? component
    }

    /// The URL for a backend route. `path` is the literal route, such as
    /// "/history/3/inserted"; any user text inside it must already have been
    /// passed through `encode`. Query names and values are encoded here.
    public static func make(base: URL, path: String, query: [(String, String)] = []) -> URL? {
        var string = base.absoluteString
        while string.hasSuffix("/") { string.removeLast() }
        string += path.hasPrefix("/") ? path : "/" + path
        if !query.isEmpty {
            string += "?" + query.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
        }
        return URL(string: string)
    }
}

/// The shared secret the backend requires on every endpoint but /health. The
/// backend writes it (mode 0600) to `api_token` in the data folder at startup.
public enum BackendToken {
    public static let header = "X-WordFlow-Token"
    public static let fileName = "api_token"

    public static func file(inDataDirectory directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// The token in `file`, trimmed, or nil when the file is missing or empty
    /// (the backend has not started yet).
    public static func read(from file: URL) -> String? {
        guard let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// The data folder named by the backend's config.json (`data_path`), which
    /// is where the backend writes the token; nil if it cannot be read.
    public static func dataDirectory(fromConfig config: URL) -> URL? {
        guard let data = try? Data(contentsOf: config),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = object["data_path"] as? String, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
