import Foundation

/// The bytes of one member's value in a JSON object, exactly as they were
/// received. Decoding into a model and encoding again keeps only the fields
/// the model names and can respell numbers; a consumer that must get the
/// server's JSON unchanged (the Silo Direct bundle takes a `playback_plan`
/// that way) gets this slice instead.
enum JSONMemberSlice {
    /// The value of the top-level member `key` of the JSON object in `data`,
    /// or nil when `data` is not an object, is malformed before the member
    /// ends, or has no such member. When a key repeats, the last value
    /// is returned, including when its spelling uses JSON escapes.
    static func value(of key: String, inObject data: Data) -> Data? {
        data.withUnsafeBytes { raw -> Data? in
            var scanner = Scanner(bytes: raw.bindMemory(to: UInt8.self))
            guard let range = scanner.member(key) else { return nil }
            return Data(raw[range])
        }
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0

        init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        private mutating func skipWhitespace() {
            while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard current == byte else { return false }
            index += 1
            return true
        }

        /// The byte range of `key`'s value in the object the scanner is at.
        mutating func member(_ key: String) -> Range<Int>? {
            skipWhitespace()
            guard take(UInt8(ascii: "{")) else { return nil }
            skipWhitespace()
            if take(UInt8(ascii: "}")) { return nil }
            var found: Range<Int>?
            while true {
                skipWhitespace()
                guard let name = string() else { return nil }
                skipWhitespace()
                guard take(UInt8(ascii: ":")) else { return nil }
                skipWhitespace()
                let start = index
                guard skipValue() else { return nil }
                if matches(name, key: key) { found = start..<index }
                skipWhitespace()
                if take(UInt8(ascii: ",")) { continue }
                return take(UInt8(ascii: "}")) ? found : nil
            }
        }

        private func matches(_ name: Range<Int>, key: String) -> Bool {
            guard bytes[name].contains(UInt8(ascii: "\\")) else {
                return bytes[name].elementsEqual(key.utf8)
            }
            // Only decode the quoted name. The bundle needs the original value bytes.
            let quoted = Data(bytes[(name.lowerBound - 1)...name.upperBound])
            guard let decoded = try? JSONDecoder().decode(String.self, from: quoted) else { return false }
            return decoded.utf8.elementsEqual(key.utf8)
        }

        /// Skips a string and returns the range between its quotes.
        private mutating func string() -> Range<Int>? {
            guard take(UInt8(ascii: "\"")) else { return nil }
            let start = index
            while let byte = current {
                index += 1
                if byte == UInt8(ascii: "\\") {
                    // The escaped character, whatever it is, cannot end the string.
                    guard current != nil else { return nil }
                    index += 1
                } else if byte == UInt8(ascii: "\"") {
                    return start..<(index - 1)
                }
            }
            return nil
        }

        private mutating func skipValue() -> Bool {
            guard let first = current else { return false }
            switch first {
            case UInt8(ascii: "\""):
                return string() != nil
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                return skipContainer()
            default:
                // A number, `true`, `false` or `null` runs to the next
                // delimiter. Whether it is well formed is the decoder's
                // business; the slice is only cut where it ends.
                let start = index
                while let byte = current, !Self.endsScalar(byte) { index += 1 }
                return index > start
            }
        }

        /// Skips an object or array by counting brackets outside strings.
        private mutating func skipContainer() -> Bool {
            var depth = 0
            while let byte = current {
                switch byte {
                case UInt8(ascii: "\""):
                    guard string() != nil else { return false }
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                default:
                    break
                }
                index += 1
                if depth == 0 { return true }
            }
            return false
        }

        private static func endsScalar(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: ",") || byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]")
                || byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
    }
}
