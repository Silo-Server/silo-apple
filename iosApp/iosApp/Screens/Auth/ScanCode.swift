import Foundation

/// The scan code a Silo web page draws for the app's own scanner ("Open in
/// Silo", "Join with the Silo app"): an app code and the server address as
/// text, never a link (`docs/architecture/app-keys.md`, App codes, in
/// silo-server).
///
///     SILOSCANA <app code: 64 letters> <server address: two letters a byte>
///
/// Each byte is two letters from `A` to `P` (0 to 15, the high half first).
/// The web writer is `web/src/lib/scanCode.ts`; `Tests/Fixtures/ScanCode`
/// carries its test vectors, which this reader must agree with case by case,
/// including which check refuses an invalid text.
struct ScanCode: Equatable, Sendable {
    /// The app code as the server issued it: 43 characters of unpadded base64url.
    let appCode: String
    /// The server address in its one spelling (`isServerAddress`).
    let serverAddress: String

    /// Why a text is not a scan code, in the order the checks run.
    enum Failure: String, Error, Equatable, Sendable {
        /// Longer than any scan code (331 bytes of UTF-8).
        case tooLong = "too_long"
        /// Has a `:`, so it is a link or address, not a scan code.
        case link
        /// Doesn't start with `SILOSCAN`.
        case prefix
        /// Not version `A` followed by one space.
        case version
        /// Not exactly three parts separated by single spaces.
        case parts
        /// The code part is not 32 bytes in letters.
        case appCode = "app_code"
        /// The address part is not a server address in letters.
        case address
    }

    static let prefix = "SILOSCAN"
    static let versionedPrefix = "SILOSCANA "
    /// The longest server address a scan code carries, in UTF-8 bytes.
    static let maxAddressBytes = 128
    /// `SILOSCANA`, the code and the longest address, with their spaces.
    static let maxTextBytes = versionedPrefix.utf8.count + 64 + 1 + maxAddressBytes * 2

    /// Reads a scanned text. Nothing is trimmed: a scanner hands over exactly
    /// what the code holds, and the format has no white space to forgive.
    static func parse(_ text: String) -> Result<ScanCode, Failure> {
        let bytes = Array(text.utf8)
        if bytes.count > maxTextBytes { return .failure(.tooLong) }
        if bytes.contains(UInt8(ascii: ":")) { return .failure(.link) }
        if !bytes.starts(with: prefix.utf8) { return .failure(.prefix) }
        if !bytes.starts(with: versionedPrefix.utf8) { return .failure(.version) }

        let parts = bytes.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
        // An empty address part is the address's fault, not the parts'.
        guard parts.count == 3, !parts[1].isEmpty else { return .failure(.parts) }

        guard parts[1].count == 64, let codeBytes = decodeLetters(parts[1]), codeBytes.count == 32 else {
            return .failure(.appCode)
        }
        guard let addressBytes = decodeLetters(parts[2]), !addressBytes.isEmpty,
              addressBytes.count <= maxAddressBytes,
              let address = String(validating: addressBytes, as: UTF8.self),
              isServerAddress(address)
        else { return .failure(.address) }

        return .success(ScanCode(appCode: base64URL(codeBytes), serverAddress: address))
    }

    // MARK: - Letters

    private static func decodeLetters<C: Collection>(_ letters: C) -> [UInt8]? where C.Element == UInt8 {
        guard letters.count.isMultiple(of: 2) else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(letters.count / 2)
        var high: UInt8?
        for letter in letters {
            guard letter >= UInt8(ascii: "A"), letter <= UInt8(ascii: "P") else { return nil }
            let nibble = letter - UInt8(ascii: "A")
            if let h = high {
                out.append(h << 4 | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        return out
    }

    private static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Server address

    /// Whether `address` is a server address in its one spelling, the rule
    /// the web writer checks before drawing (`isServerAddress` in
    /// `scanCode.ts`): http or https in lower case; a lower-case host (labels
    /// of a-z, 0-9, `-` and `_`, an IPv4 address of four decimal numbers, or
    /// an IPv6 literal in RFC 5952 form); a port only when it isn't the
    /// default; no user, query or fragment; and a path with no empty, `.` or
    /// `..` segment, no trailing slash and nothing a path can't hold unescaped.
    static func isServerAddress(_ address: String) -> Bool {
        guard !address.contains("?"), !address.contains("#") else { return false }
        let scheme: String
        if address.hasPrefix("https://") {
            scheme = "https"
        } else if address.hasPrefix("http://") {
            scheme = "http"
        } else {
            return false
        }
        let rest = address.dropFirst(scheme.count + 3)
        let authority: Substring
        let path: Substring
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[..<slash]
            path = rest[slash...]
        } else {
            authority = rest
            path = ""
        }
        guard !authority.contains("@") else { return false }

        var port: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return false }
            let literal = authority[authority.index(after: authority.startIndex)..<close]
            let after = authority[authority.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return false }
                port = after.dropFirst()
            }
            guard isIPv6(literal) else { return false }
        } else {
            var host = authority
            if let colon = authority.firstIndex(of: ":") {
                host = authority[..<colon]
                port = authority[authority.index(after: colon)...]
            }
            guard isHostName(host) else { return false }
        }
        if let port {
            guard let first = port.first, first != "0", port.count <= 5,
                  port.allSatisfy(\.isASCIIDigit), let value = Int(port), value <= 65535,
                  port != (scheme == "https" ? "443" : "80")
            else { return false }
        }
        if path.isEmpty { return true }
        if path.hasSuffix("/") { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().allSatisfy(isPathSegment)
    }

    private static func isHostName(_ host: Substring) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.allSatisfy { $0.isLowerHostCharacter }
        }) else { return false }
        // A last label a URL parser reads as a number must be part of an IPv4 address.
        let last = labels[labels.count - 1]
        let numeric = last.allSatisfy(\.isASCIIDigit)
            || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigitLower))
        return !numeric || isIPv4(host)
    }

    private static func isIPv4(_ host: Substring) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard (1...3).contains(part.count), part.allSatisfy(\.isASCIIDigit) else { return false }
            if part.count > 1, part.first == "0" { return false }
            return Int(part).map { $0 <= 255 } ?? false
        }
    }

    /// An IPv6 literal (no brackets) in RFC 5952 form. IPv4-mapped addresses,
    /// zones and dotted IPv4 tails are refused: platforms write them differently.
    private static func isIPv6(_ text: Substring) -> Bool {
        guard !text.isEmpty, text.allSatisfy({ $0 == ":" || $0.isHexDigitLower }) else { return false }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        func groups(_ part: String) -> [String] {
            part.isEmpty ? [] : part.components(separatedBy: ":")
        }
        let head = groups(halves[0])
        let tail = halves.count == 2 ? groups(halves[1]) : []
        guard (head + tail).allSatisfy({ (1...4).contains($0.count) }) else { return false }
        let missing = 8 - head.count - tail.count
        guard halves.count == 2 ? missing >= 1 : missing == 0 else { return false }
        let values = (head + Array(repeating: "0", count: missing) + tail).compactMap { UInt16($0, radix: 16) }
        guard values.count == 8 else { return false }
        if values[0..<5].allSatisfy({ $0 == 0 }), values[5] == 0xffff { return false }

        // RFC 5952: compress the longest run of two or more zero groups, the first on a tie.
        var bestStart = -1
        var bestLength = 1
        var i = 0
        while i < 8 {
            guard values[i] == 0 else { i += 1; continue }
            var j = i
            while j < 8, values[j] == 0 { j += 1 }
            if j - i > bestLength { (bestStart, bestLength) = (i, j - i) }
            i = j
        }
        let hex = values.map { String($0, radix: 16) }
        let canonical = bestStart < 0
            ? hex.joined(separator: ":")
            : hex[0..<bestStart].joined(separator: ":") + "::" + hex[(bestStart + bestLength)...].joined(separator: ":")
        return canonical == text
    }

    private static func isPathSegment(_ segment: Substring) -> Bool {
        guard !segment.isEmpty else { return false }
        let lowered = segment.lowercased()
        if ["." , "..", "%2e", "%2e%2e", ".%2e", "%2e."].contains(lowered) { return false }
        var index = segment.startIndex
        while index < segment.endIndex {
            let character = segment[index]
            if character == "%" {
                let first = segment.index(after: index)
                guard first < segment.endIndex else { return false }
                let second = segment.index(after: first)
                guard second < segment.endIndex,
                      segment[first].isHexDigitUpper, segment[second].isHexDigitUpper
                else { return false }
                index = segment.index(after: second)
                continue
            }
            guard character.isASCIILetter || character.isASCIIDigit
                    || "-._~!$&'()*+,;=:@".contains(character)
            else { return false }
            index = segment.index(after: index)
        }
        return true
    }
}

/// Byte-wise checks, as the writer's regexes test code units: a letter with a
/// combining mark is one `Character` but never one of these.
private extension Character {
    private var ascii: UInt8? { isASCII ? asciiValue : nil }
    private func ascii(in ranges: ClosedRange<UInt8>...) -> Bool {
        guard let value = ascii else { return false }
        return ranges.contains { $0.contains(value) }
    }
    var isASCIIDigit: Bool { ascii(in: 0x30...0x39) }
    var isHexDigitLower: Bool { ascii(in: 0x30...0x39, 0x61...0x66) }
    var isHexDigitUpper: Bool { ascii(in: 0x30...0x39, 0x41...0x46) }
    var isLowerHostCharacter: Bool { ascii(in: 0x30...0x39, 0x61...0x7A) || self == "-" || self == "_" }
    var isASCIILetter: Bool { ascii(in: 0x41...0x5A, 0x61...0x7A) }
}
