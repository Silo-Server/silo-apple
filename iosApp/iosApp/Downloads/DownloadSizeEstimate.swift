#if !os(tvOS)
import Foundation

/// Pre-flight size expectation for a download. A known version is exact;
/// when the server picks the file (episode cards carry no versions) the only
/// honest disclosure is the min–max range across the candidate files. For a
/// file the server prepares it is the most that quality can take.
struct DownloadSizeEstimate {
    /// Downloads past this point warrant an explicit confirmation before the
    /// one-tap path proceeds. Decimal bytes so the threshold lines up with
    /// the `ByteCountFormatter` display ("5 GB", not 5 GiB).
    static let largeDownloadThresholdBytes: Int64 = 5_000_000_000

    let minBytes: Int64
    let maxBytes: Int64
    /// True when the estimate spans multiple candidate files (Auto with
    /// differing sizes) or is a ceiling; false means `maxBytes` is the exact
    /// file size.
    let isRange: Bool

    /// More than the server gives any audio track of a file it prepares.
    private static let audioTrackCeilingKbps = 640

    /// The estimate for a download in `quality`, one of `options`' presets or
    /// `original`. Nil for a preset whose bitrate the server doesn't name.
    static func estimate(
        versions: [FileVersion], fileId: Int?, quality: String, options: [DownloadQualityOption]
    ) -> DownloadSizeEstimate? {
        guard quality != DownloadFormat.original.rawValue else { return estimate(versions: versions, fileId: fileId) }
        guard let videoKbps = options.first(where: { $0.preset == quality })?.bitrateKbps else { return nil }
        let ceilings = versions.filter { fileId == nil || $0.fileId == fileId }.compactMap { version -> Int64? in
            guard let seconds = version.duration, seconds.isFinite, seconds > 0 else { return nil }
            let kbps = videoKbps + audioTrackCeilingKbps * max(1, version.audioTracks?.count ?? 1)
            let prepared = Int64(Double(kbps) * 125 * seconds)
            // An original that already fits the quality is sent as it is.
            guard let original = version.fileSize, original > 0 else { return prepared }
            return min(prepared, original)
        }
        return ceilings.max().map { DownloadSizeEstimate(minBytes: 0, maxBytes: $0, isRange: true) }
    }

    /// `nil` when the catalog reports no usable sizes — there is nothing
    /// truthful to disclose or guard against.
    static func estimate(versions: [FileVersion], fileId: Int?) -> DownloadSizeEstimate? {
        if let fileId {
            guard let size = versions.first(where: { $0.fileId == fileId })?.fileSize,
                  size > 0 else { return nil }
            return DownloadSizeEstimate(minBytes: size, maxBytes: size, isRange: false)
        }
        return estimate(fileSizes: versions.compactMap(\.fileSize))
    }

    /// Auto-quality disclosure from bare candidate sizes — episode cards only
    /// carry `EpisodeFile` metadata, not full versions, and their one-tap path
    /// never pins a specific file.
    static func estimate(fileSizes: [Int64]) -> DownloadSizeEstimate? {
        let sizes = fileSizes.filter { $0 > 0 }
        guard let smallest = sizes.min(), let largest = sizes.max() else { return nil }
        return DownloadSizeEstimate(
            minBytes: smallest,
            maxBytes: largest,
            isRange: smallest != largest
        )
    }

    /// "2.1–5.4 GB" for a range, "5.4 GB" when exact.
    var sizeLabel: String {
        guard isRange else { return DownloadFormatting.bytes(maxBytes) }
        return "\(DownloadFormatting.bytes(minBytes))–\(DownloadFormatting.bytes(maxBytes))"
    }

    var exceedsLargeThreshold: Bool { maxBytes > Self.largeDownloadThresholdBytes }

    /// Available space of 0 means the volume lookup failed, not a full disk,
    /// so it never triggers the insufficient-space warning.
    func exceedsAvailableSpace(_ availableBytes: Int64) -> Bool {
        availableBytes > 0 && maxBytes > availableBytes
    }

    /// Warning copy shared by the one-tap confirmation dialog and the
    /// options-sheet footer; `nil` when the size needs no caveat. The guard
    /// uses `maxBytes` because Auto commits the user to whichever candidate
    /// the server picks.
    func warningMessage(availableBytes: Int64) -> String? {
        let size = DownloadFormatting.bytes(maxBytes)
        if exceedsAvailableSpace(availableBytes) {
            let free = DownloadFormatting.bytes(availableBytes)
            return AppLanguage.string(isRange
                ? .downloadsLargeUpToNoSpace(size, free)
                : .downloadsLargeSizeNoSpace(size, free))
        }
        if exceedsLargeThreshold {
            return AppLanguage.string(isRange
                ? .downloadsLargeUpTo(size)
                : .downloadsLargeSize(size))
        }
        return nil
    }
}
#endif
