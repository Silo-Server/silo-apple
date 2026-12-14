#if !os(tvOS)
import Foundation

/// At most one in-memory validator per account. Revalidate on every read,
/// including a silent wake. A changed login or membership starts a fresh read.
actor SyncProfilesRead {
    static let shared = SyncProfilesRead()
    private var last = [String: (etag: String, data: Data)]()

    func read(_ api: SyncProfilesAPI) async throws -> Data {
        guard let url = URL(string: api.transport.destination + "/api/v2/profiles/set") else { throw SyncFailure.malformed }
        let key = Data([api.target.id, api.target.join, api.transport.base, api.headers["Authorization"] ?? ""]
            .joined(separator: "\n").utf8).syncHash.syncEncoded
        let previous = last[key]
        var request = URLRequest(url: url)
        request.allHTTPHeaderFields = api.headers
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(previous?.etag, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await api.transport.send(request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw SyncFailure.identity }
        if http.statusCode == 304, let previous { return previous.data }
        guard http.statusCode == 200 else { throw SyncFailure.server(http.statusCode) }
        guard data.count <= 1_048_576 else { throw SyncFailure.tooLarge }
        if let tag = http.value(forHTTPHeaderField: "ETag"), tag.hasPrefix("\""), tag.hasSuffix("\"") {
            if last.count >= 16 { last.removeAll() }
            last[key] = (tag, data)
        } else { last[key] = nil }
        return data
    }
}

/// Foundation decodes values before it exposes them. Keep the exact text of a
/// marked setting (including JSON null, exponent spelling and object order)
/// from the validated response, indexed by the profile's array position.
struct SyncProfilesTexts {
    private let bytes: [UInt8]
    private var cursor = 0
    private var texts = [String: [String: String]]()

    static func decode(_ data: Data) throws -> SyncJSON {
        var result = try data.syncObject
        var reader = Self(bytes: Array(data))
        try reader.value(path: [])
        for field in ["items", "local_only", "overrides"] where result[field] != nil {
            var rows = try result.syncObjects(field)
            for i in rows.indices {
                let raw = reader.texts["\(field)/\(i)"] ?? [:]
                if field == "overrides" {
                    rows[i]["_value_text"] = raw["value"]
                } else if field == "items" || rows[i]["settings"] != nil {
                    guard let values = rows[i]["settings"] as? SyncJSON, Set(values.keys) == Set(raw.keys) else {
                        throw SyncFailure.malformed
                    }
                    rows[i]["_setting_texts"] = raw
                }
            }
            result[field] = rows
        }
        return result
    }

    private mutating func skipWhitespace() {
        while cursor < bytes.count && [9, 10, 13, 32].contains(bytes[cursor]) { cursor += 1 }
    }

    private mutating func stringEnd() throws {
        guard cursor < bytes.count && bytes[cursor] == 34 else { throw SyncFailure.malformed }
        cursor += 1
        while cursor < bytes.count {
            let c = bytes[cursor]
            cursor += 1
            if c == 34 { return }
            if c == 92 { cursor += 1 }
        }
        throw SyncFailure.malformed
    }

    private mutating func value(path: [String]) throws {
        skipWhitespace()
        guard cursor < bytes.count, path.count <= 68 else { throw SyncFailure.malformed }
        let kind = bytes[cursor]
        if kind == 34 { try stringEnd(); return }
        guard kind == 123 || kind == 91 else {
            while cursor < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[cursor]) { cursor += 1 }
            return
        }
        cursor += 1
        skipWhitespace()
        var index = 0
        while cursor < bytes.count && bytes[cursor] != (kind == 123 ? 125 : 93) {
            var key = String(index)
            if kind == 123 {
                let start = cursor
                try stringEnd()
                if path.count <= 3 { key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<cursor])) }
                skipWhitespace()
                guard cursor < bytes.count && bytes[cursor] == 58 else { throw SyncFailure.malformed }
                cursor += 1
            }
            skipWhitespace()
            let start = cursor
            try value(path: path + [key])
            if (path.count == 3 && ["items", "local_only"].contains(path[0]) && path[2] == "settings") ||
                (path.count == 2 && path[0] == "overrides" && key == "value") {
                let row = path[0] + "/" + path[1]
                guard texts[row]?[key] == nil else { throw SyncFailure.malformed }
                texts[row, default: [:]][key] = String(decoding: bytes[start..<cursor], as: UTF8.self)
            }
            index += 1
            skipWhitespace()
            if cursor < bytes.count && bytes[cursor] == 44 { cursor += 1; skipWhitespace() }
        }
        guard cursor < bytes.count else { throw SyncFailure.malformed }
        cursor += 1
    }
}
#endif
