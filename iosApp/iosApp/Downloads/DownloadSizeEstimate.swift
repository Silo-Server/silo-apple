#if !os(tvOS)
import Foundation

/// Pre-flight size expectation for a download. A known version is exact;
/// when the server picks the file (episode cards carry no versions) the only
/// honest disclosure is the min–max range across the candidate files. Sizes
/// come from the catalog's original-file metadata, so for transcoded
/// qualities the estimate is an upper bound.
struct DownloadSizeEstimate {
    /// Downloads past this point warrant an explicit confirmation before the
    /// one-tap path proceeds. Decimal bytes so the threshold lines up with
    /// the `ByteCountFormatter` display ("5 GB", not 5 GiB).
    static let largeDownloadThresholdBytes: Int64 = 5_000_000_000

    let minBytes: Int64
    let maxBytes: Int64
    /// True when the estimate spans multiple candidate files (Auto with
    /// differing sizes); false means `maxBytes` is the exact file size.
    let isRange: Bool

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

    struct Warning: Equatable {
        let text: String
        /// False when it would have to wait for free space.
        let hasRoom: Bool
    }

    /// Warning copy shared by the one-tap confirmation dialog and the
    /// options-sheet footer; `nil` when the size needs no caveat. The guard
    /// uses `maxBytes` because Auto commits the user to whichever candidate
    /// the server picks. A download confirmed without room waits in the
    /// queue for it. `space` is nil when the volume could not be read.
    func warning(space: DownloadSpace?) -> Warning? {
        let size = DownloadFormatting.bytes(maxBytes)
        if let space, maxBytes > space.available {
            let free = DownloadFormatting.bytes(space.available)
            return Warning(text: AppLanguage.string(isRange
                ? .downloadsLargeUpToNoSpace(size, free)
                : .downloadsLargeSizeNoSpace(size, free)), hasRoom: false)
        }
        if let space, !space.fits(expected: maxBytes) {
            let reserve = DownloadFormatting.bytes(space.reserve)
            return Warning(text: AppLanguage.string(isRange
                ? .downloadsLargeUpToKeepsFree(size, reserve)
                : .downloadsLargeSizeKeepsFree(size, reserve)), hasRoom: false)
        }
        if exceedsLargeThreshold {
            return Warning(text: AppLanguage.string(isRange
                ? .downloadsLargeUpTo(size)
                : .downloadsLargeSize(size)), hasRoom: true)
        }
        return nil
    }
}
#endif
