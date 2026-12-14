import Foundation
import Network

/// Parse the original authority before Foundation can rewrite a numeric
/// hostname, discard a port's leading zero or convert non-ASCII characters.
struct SyncWireAddress {
    let origin: String
    private let path: Substring

    static func typed(_ input: String) throws -> String {
        var scalars = input.unicodeScalars[...]
        while scalars.first?.properties.isWhitespace == true { scalars.removeFirst() }
        while scalars.last?.properties.isWhitespace == true { scalars.removeLast() }
        guard scalars.first != "\u{FEFF}" else { throw SyncFailure.malformed }
        return try SyncWireAddress(String(scalars), typed: true).serverAddress()
    }

    init(_ text: String, typed: Bool = false) throws {
        guard let divider = text.range(of: "://") else { throw SyncFailure.malformed }
        let scheme = text[..<divider.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { throw SyncFailure.malformed }
        let rest = text[divider.upperBound...]
        let authority = rest.prefix { !"/?#".contains($0) }
        guard !authority.contains("@"), typed || authority.utf8.allSatisfy({ $0 < 128 }) else { throw SyncFailure.malformed }
        let host: String
        var suffix: Substring
        if authority.first == "[", let close = authority.firstIndex(of: "]") {
            let literal = String(authority[...close].dropFirst().dropLast())
            guard !literal.contains("."), !literal.contains("%"), let address = IPv6Address(literal),
                  !address.rawValue.starts(with: [UInt8](repeating: 0, count: 10) + [255, 255])
            else { throw SyncFailure.malformed }
            host = "[\(address)]"
            suffix = authority[authority.index(after: close)...]
        } else {
            let name = authority.prefix { $0 != ":" }
            if typed {
                var raw = String(name)
                // A terminal UTS #46 separator would create an empty label
                // immediately before the suffix used for IDNA conversion.
                if let last = raw.last, ".。．｡".contains(last) { raw.removeLast() }
                if !raw.utf8.allSatisfy({ $0 < 128 }) {
                    guard raw.unicodeScalars.allSatisfy({ !$0.isASCII || CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) })
                    else { throw SyncFailure.malformed }
                    // IDNA mapping must precede case folding. Append a nonnumeric
                    // label to prevent URL from interpreting short IPv4 forms.
                    raw = raw.replacingOccurrences(of: "ẞ", with: "ß")
                    guard let converted = URL(string: "http://" + raw + ".a/")?.absoluteString,
                          converted.hasPrefix("http://"), converted.hasSuffix(".a/") else { throw SyncFailure.malformed }
                    raw = String(converted.dropFirst(7).dropLast(3))
                }
                host = raw.lowercased()
            } else {
                host = name.lowercased()
            }
            guard host.utf8.allSatisfy({ $0 < 128 }), Self.validName(host) else { throw SyncFailure.malformed }
            suffix = authority[name.endIndex...]
        }
        if !suffix.isEmpty {
            guard let port = UInt16(suffix.dropFirst()), port != 0,
                  suffix == ":\(port)" else { throw SyncFailure.malformed }
            if port == (scheme == "https" ? 443 : 80) {
                guard typed else { throw SyncFailure.malformed }
                suffix = ""
            }
        }
        origin = "\(scheme)://\(host)\(suffix)"
        path = rest[authority.endIndex...].prefix { $0 != "?" && $0 != "#" }
    }

    static func validName(_ name: String) -> Bool {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.count <= 253, let tail = labels.last, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }
        }) else { return false }
        if tail.allSatisfy(\.isNumber) || (tail.hasPrefix("0x") && tail.dropFirst(2).allSatisfy(\.isHexDigit)) {
            return labels.count == 4 && labels.allSatisfy { UInt8($0).map(String.init) == String($0) }
        }
        return true
    }

    func serverAddress() throws -> String {
        var trimmed = path
        while trimmed.last == "/" { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return origin }
        for segment in trimmed.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let value = String(segment)
            let dots = value.replacingOccurrences(of: "%2E", with: ".")
            guard dots != ".", dots != "..",
                  value.range(of: #"\A(?:[A-Za-z0-9._~!$&'()*+,;=:@-]|%[0-9A-F]{2})+\z"#,
                              options: .regularExpression) != nil else { throw SyncFailure.malformed }
        }
        return origin + trimmed
    }
}
