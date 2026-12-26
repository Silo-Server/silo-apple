import Foundation

/// Process-wide reusable date/time formatters. `DateFormatter` construction
/// is expensive — share instances instead of building them per render.
enum DateFormatters {
    /// Wall-clock time parser for the server's "HH:mm" / "HH:mm:ss" strings.
    static func parseWallClockTime(_ raw: String) -> DateComponents? {
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else {
            return nil
        }
        return DateComponents(hour: parts[0], minute: parts[1])
    }

    /// Localized short time ("9:00 PM" / "21:00" per locale) from an
    /// RFC3339 instant string. Returns nil when parsing fails.
    static func localShortTime(fromRFC3339 raw: String) -> String? {
        guard let date = parseRFC3339(raw) else {
            return nil
        }
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: AppLanguage.formattingLocale))
    }

    /// Localized short time from a wall-clock "HH:mm" string, interpreted
    /// in the device timezone.
    static func localShortTime(fromWallClock raw: String) -> String? {
        guard let components = parseWallClockTime(raw),
              let date = Calendar.current.date(
                bySettingHour: components.hour ?? 0,
                minute: components.minute ?? 0,
                second: 0,
                of: Date()
              ) else {
            return nil
        }
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: AppLanguage.formattingLocale))
    }

    /// An RFC 3339 instant, with or without fractional seconds, cut to whole
    /// milliseconds.
    static func parseRFC3339(_ raw: String) -> Date? {
        parseServerInstant(raw) ?? rfc3339Fractional.date(from: raw) ?? rfc3339.date(from: raw)
    }

    /// Reads the one form the server writes, `2026-04-13T04:46:42.211Z`,
    /// without the formatters: they cost about 0.05 ms a date, and a response
    /// can hold hundreds. The result is the exact `Date` they return, which
    /// stored dates are compared with. nil for every other form, which is
    /// theirs to read or refuse.
    private static func parseServerInstant(_ raw: String) -> Date? {
        raw.utf8.withContiguousStorageIfAvailable { text -> Date? in
            func has(_ mark: Unicode.Scalar, at index: Int) -> Bool { text[index] == UInt8(ascii: mark) }
            func number(_ range: Range<Int>) -> Int? {
                var value = 0
                for byte in text[range] {
                    guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
                    value = value * 10 + Int(byte - UInt8(ascii: "0"))
                }
                return value
            }
            guard text.count == 24,
                  has("-", at: 4), has("-", at: 7), has("T", at: 10), has(":", at: 13), has(":", at: 16),
                  has(".", at: 19), has("Z", at: 23),
                  let year = number(0..<4), year >= 1970,
                  let month = number(5..<7), (1...12).contains(month),
                  let day = number(8..<10), (1...31).contains(day),
                  let hour = number(11..<13), hour < 24,
                  let minute = number(14..<16), minute < 60,
                  let second = number(17..<19), second < 60,
                  let millisecond = number(20..<23) else { return nil }
            // Days since 1970, counting years from March so a leap day is last.
            let marchYear = month > 2 ? year : year - 1
            let marchMonth = month > 2 ? month - 3 : month + 9
            let days = marchYear * 365 + marchYear / 4 - marchYear / 100 + marchYear / 400
                + (153 * marchMonth + 2) / 5 + day - 719_469
            let seconds = ((days * 24 + hour) * 60 + minute) * 60 + second
            return Date(timeIntervalSince1970: Double(seconds * 1000 + millisecond) / 1000)
        } ?? nil
    }

    private static let rfc3339: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let rfc3339Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
