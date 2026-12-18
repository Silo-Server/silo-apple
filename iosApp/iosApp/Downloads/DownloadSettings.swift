import Foundation

/// Device-level download preferences. Persisted to `UserDefaults` in each
/// property's `didSet`, mirroring the `PlayerSettings` convention. These
/// are local decisions (not server-synced): the download quality to
/// request, whether to restrict to Wi-Fi, and the defaults used when
/// creating a new series-monitoring subscription.
@Observable
final class DownloadSettings {
    static let shared = DownloadSettings()

    /// Requested download quality. Coerced to `original` if the active
    /// server doesn't currently offer the stored choice.
    var preferredFormat: String {
        didSet { defaults.set(preferredFormat, forKey: Keys.preferredFormat) }
    }

    /// When true, downloads only transfer over Wi-Fi.
    var wifiOnly: Bool {
        didSet { defaults.set(wifiOnly, forKey: Keys.wifiOnly) }
    }

    /// Default `delete_watched` for new subscriptions.
    var defaultDeleteWatched: Bool {
        didSet { defaults.set(defaultDeleteWatched, forKey: Keys.defaultDeleteWatched) }
    }

    /// Space shared by all profiles and servers on this device. `0` = unlimited.
    var deviceStorageGB: Int {
        didSet { defaults.set(deviceStorageGB, forKey: Keys.deviceStorageGB) }
    }

    var deviceLimitBytes: Int64 {
        Int64(max(0, min(deviceStorageGB, Int(Int64.max / Self.bytesPerGB)))) * Self.bytesPerGB
    }

    /// The filesystem total includes every account. URLSession holds incomplete media
    /// outside that directory, so count a resumed transfer once at its final size.
    nonisolated static func fits(limit: Int64, used: Int64, expected: Int64, received: Int64) -> Bool {
        guard limit > 0 else { return true }
        let available = limit - max(0, used)
        if expected <= 0 { return max(0, received) < available }
        return max(expected, received) <= available
    }

    /// Zero means unlimited. Include a previously saved nonstandard limit exactly once.
    static func storageLimitsGB(including saved: Int) -> [Int] {
        var limits = Array(stride(from: 0, through: 1000, by: 5))
        if saved > 0 && !limits.contains(saved) {
            limits.append(saved)
            limits.sort()
        }
        return limits
    }

    /// Last-chosen ordering for the Downloads Manager list.
    var sortOption: DownloadSortOption {
        didSet { defaults.set(sortOption.rawValue, forKey: Keys.sortOption) }
    }

    /// When true, suppress the "Free up space" reclaim suggestion (the user
    /// prefers to keep watched downloads around).
    var keepWatchedDownloads: Bool {
        didSet { defaults.set(keepWatchedDownloads, forKey: Keys.keepWatchedDownloads) }
    }

    private let defaults: UserDefaults

    /// Internal so tests can verify the contract-known local preferences in an
    /// isolated defaults domain instead of mutating the app-wide singleton.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.preferredFormat: DownloadFormat.original.rawValue,
            Keys.wifiOnly: true,
            Keys.defaultDeleteWatched: false,
            Keys.deviceStorageGB: 0,
            Keys.sortOption: DownloadSortOption.largestFirst.rawValue,
            Keys.keepWatchedDownloads: false,
        ])
        preferredFormat = defaults.string(forKey: Keys.preferredFormat) ?? DownloadFormat.original.rawValue
        wifiOnly = defaults.bool(forKey: Keys.wifiOnly)
        defaultDeleteWatched = defaults.bool(forKey: Keys.defaultDeleteWatched)
        deviceStorageGB = defaults.integer(forKey: Keys.deviceStorageGB)
        sortOption = defaults.string(forKey: Keys.sortOption)
            .flatMap(DownloadSortOption.init(rawValue:)) ?? .largestFirst
        keepWatchedDownloads = defaults.bool(forKey: Keys.keepWatchedDownloads)
    }

    /// The quality to actually request, given what the server offers right
    /// now. Falls back to `original`, which should always be available.
    func resolvedFormat(allowedFormats: [String]) -> String {
        if allowedFormats.contains(preferredFormat) {
            return preferredFormat
        }
        return DownloadFormat.original.rawValue
    }

    /// Bytes per gigabyte (GiB), shared by the storage-cap conversions.
    static let bytesPerGB: Int64 = 1_073_741_824

    private enum Keys {
        static let preferredFormat = "downloads.preferredFormat"
        static let wifiOnly = "downloads.wifiOnly"
        static let defaultDeleteWatched = "downloads.defaultDeleteWatched"
        static let deviceStorageGB = "downloads.deviceStorageGB"
        static let sortOption = "downloads.sortOption"
        static let keepWatchedDownloads = "downloads.keepWatchedDownloads"
    }
}
