import Foundation

/// The device's storage as downloads see it. There is no default limit on
/// downloads; what stops them is running out of room, short of the last few
/// gigabytes, which iOS and other apps need.
struct DownloadSpace: Equatable, Sendable {
    let total: Int64
    /// Free now, including what iOS would clear for a download.
    let available: Int64

    /// Left free on the device: a tenth of it, within bounds that keep a
    /// small device usable and don't waste a large one.
    var reserve: Int64 { min(20_000_000_000, max(5_000_000_000, total / 10)) }

    /// Whether the rest of a file fits. `expected` is 0 while the size is
    /// unknown; `received` is already on the device.
    func fits(expected: Int64, received: Int64 = 0) -> Bool {
        available - max(0, expected - received) >= reserve
    }

    /// "1.2 GB", and zero in words rather than the dash of an unknown size.
    var availableText: String { LocaleFormat.bytes(max(0, available)) }

    /// Nil when the volume can't be read, and on Apple TV, which has no
    /// downloads. Not for view bodies.
    static func current() -> DownloadSpace? {
        #if os(tvOS)
        return nil
        #else
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [
            .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let total = values?.volumeTotalCapacity, total > 0,
              let available = values?.volumeAvailableCapacityForImportantUsage else { return nil }
        return DownloadSpace(total: Int64(total), available: available)
        #endif
    }
}
