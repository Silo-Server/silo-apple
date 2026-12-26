import Foundation

/// The file a detail page shows, and so the file Play and Download use.
/// Edition is the cut; Version is which of its files plays. Auto never
/// changes the cut. Web, Android and Roku resolve the same file for the
/// same inputs, so a rule change here needs the same change there.
enum DetailVersionSelection {
    /// The pinned file when the viewer picked one in Version. Otherwise Auto
    /// within the current edition: the one picked on the page (`editionId`),
    /// else the one last played (`lastEditionKey`, else the edition of
    /// `lastFileId`), else the server's recommended edition (`playback_variants[0]`,
    /// or the first edition in `versions`).
    ///
    /// While the item has a resume point (`lastFileInProgress`, from
    /// `LeafItemUserData.hasResumePoint`) and `lastFileId` is a later part of
    /// a multi-part presentation in the current edition, Auto stays on that
    /// part so Resume continues it. Otherwise a rewatch starts at part 1.
    static func displayVersion(
        versions: [FileVersion],
        selectedFileId: Int?,
        lastFileId: Int?,
        lastFileInProgress: Bool,
        preferredQualityId: String? = nil,
        editionId: String? = nil,
        lastEditionKey: String? = nil,
        variants: [PlaybackVariant]? = nil
    ) -> FileVersion? {
        if let selectedFileId,
           let selected = versions.first(where: { $0.fileId == selectedFileId }) {
            return selected
        }

        let cap = qualityCap(preferredQualityId)
        let editions = PlaybackEditions.editions(from: versions, variants: variants)
        let current = editionId.flatMap { key in editions.first { $0.id == key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } }
            ?? lastEditionKey.flatMap { key in editions.first { $0.id == key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } }
            ?? lastFileId.flatMap { id in editions.first { $0.versions.contains { $0.fileId == id } } }
            ?? editions.first
        guard let current else { return nil }
        if lastFileInProgress,
           let lastFileId,
           let last = current.versions.first(where: { $0.fileId == lastFileId }),
           (last.presentationPartIndex ?? 0) > 1 {
            return last
        }
        return autoFile(in: current.versions, cap: cap)
    }

    /// What a page's Play sends.
    struct PageStart: Equatable {
        let fileId: Int?
        let audioTrackIndex: Int?
        let subtitleTrackIndex: Int?
        /// The position to start from. 0, not nil, when the position was
        /// saved on another edition or another part: nil lets the player
        /// fall back to the server's stored position, which belongs there
        /// too.
        let resumePosition: Double?

        /// No file to send, as before the page's files load.
        static func unresolved(resumePosition: Double?) -> PageStart {
            PageStart(fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, resumePosition: resumePosition)
        }
    }

    /// The start for a page's Play. The page shows Auto for its snapshot
    /// (`shownWith`), and the track picks name streams of that file. Play
    /// keeps the edition shown and resolves Auto within it again for the
    /// watch state its resume position came from (`startsWith`), so a
    /// multipart position is applied to its own part. A last file in another
    /// edition holds no part here, and its position doesn't apply, so Play
    /// starts that cut's Auto at 0; so does a position on another part, as
    /// when Resume would not offer it and Auto falls back to part 1. Start
    /// Over moves a later part to part 1.
    /// When the start file is not the one shown, the track picks are dropped
    /// (Off stays) and the file's tracks resolve as on any fresh start.
    static func pageStart(
        versions: [FileVersion],
        pinnedFileId: Int?,
        editionId: String?,
        shownWith snapshot: LeafItemUserData?,
        startsWith watchState: LeafItemUserData?,
        resumePosition: Double?,
        preferredQualityId: String?,
        startFromBeginning: Bool,
        audioTrackIndex: Int?,
        subtitleTrackIndex: Int?,
        variants: [PlaybackVariant]? = nil
    ) -> PageStart {
        func auto(_ userData: LeafItemUserData?, in editionId: String?) -> FileVersion? {
            displayVersion(
                versions: versions,
                selectedFileId: pinnedFileId,
                lastFileId: userData?.lastFileId,
                lastFileInProgress: userData?.hasResumePoint ?? false,
                preferredQualityId: preferredQualityId,
                editionId: editionId,
                lastEditionKey: userData?.lastEditionKey,
                variants: variants
            )
        }
        let shown = auto(snapshot, in: editionId)
        let shownEdition = shown.flatMap { PlaybackEditions.edition(forFileId: $0.fileId, in: versions)?.id }
        guard let start = startFile(
            auto(watchState, in: shownEdition ?? editionId),
            startFromBeginning: startFromBeginning,
            pinned: pinnedFileId != nil,
            in: versions
        ) else {
            return .unresolved(resumePosition: resumePosition)
        }
        let lastFile = versions.first { $0.fileId == watchState?.lastFileId }
        let applies = savedPositionIsInEdition(of: start, in: versions, userData: watchState)
            && positionCarries(from: lastFile, to: start)
        let position = !startFromBeginning && !applies ? 0 : resumePosition
        guard start.fileId != shown?.fileId else {
            return PageStart(
                fileId: start.fileId,
                audioTrackIndex: audioTrackIndex,
                subtitleTrackIndex: subtitleTrackIndex,
                resumePosition: position
            )
        }
        return PageStart(
            fileId: start.fileId,
            audioTrackIndex: nil,
            subtitleTrackIndex: DetailPlaybackFormatting.subtitleIndexAfterFileChange(subtitleTrackIndex) { nil },
            resumePosition: position
        )
    }

    /// Whether the position in `userData` was saved in the edition of
    /// `file`, the file the page shows or Play starts. When it wasn't, Play
    /// starts at 0 (`pageStart`), so the page offers Play, not Resume. True
    /// when either side is unknown. An edition the listed versions don't
    /// hold, as when the page lists one library's files and the title was
    /// played from another library's copy of another cut, is not `file`'s.
    static func savedPositionIsInEdition(
        of file: FileVersion?,
        in versions: [FileVersion],
        userData: LeafItemUserData?
    ) -> Bool {
        guard let file else { return true }
        let played = PlaybackEditions.edition(forFileId: userData?.lastFileId, in: versions)
            ?? PlaybackEditions.edition(forKey: userData?.lastEditionKey, in: versions)
        guard let played else { return userData?.lastEditionKey == nil }
        return played.id == PlaybackEditions.edition(forFileId: file.fileId, in: versions)?.id
    }

    /// Whether a position saved on `last` means anything on `start`. A
    /// multipart part's position belongs to that part alone; versions of
    /// one single-file cut share a timeline.
    static func positionCarries(from last: FileVersion?, to start: FileVersion) -> Bool {
        guard let last, last.fileId != start.fileId else { return true }
        return (last.presentationPartIndex ?? 1) <= 1 && (start.presentationPartIndex ?? 1) <= 1
    }

    /// The file Play starts: `resolved`, except that Start Over on a later
    /// part Auto resumed starts that presentation's first part.
    private static func startFile(
        _ shown: FileVersion?,
        startFromBeginning: Bool,
        pinned: Bool,
        in versions: [FileVersion]
    ) -> FileVersion? {
        guard startFromBeginning, !pinned, let shown else { return shown }
        return PlayerMultipartPolicy.firstPart(for: shown, in: versions) ?? shown
    }

    /// How far apart two versions' lengths can be for either to fill the same
    /// slot of a channel. The server allows the same difference.
    private static let slotLengthToleranceSeconds: Double = 5

    /// The file a channel starts for the program on air: Auto within the
    /// scheduled file's edition, among the versions as long as that file. The
    /// slot was laid out for its length, so a longer or shorter one is left
    /// for the server to fall back to. A version that is over at `position`,
    /// where the channel is, has nothing to show. Nil when the item doesn't
    /// list the scheduled file.
    static func channelVersion(
        scheduledFileId: Int,
        in versions: [FileVersion],
        variants: [PlaybackVariant]? = nil,
        preferredQualityId: String?,
        position: Double
    ) -> FileVersion? {
        guard let scheduled = versions.first(where: { $0.fileId == scheduledFileId }) else { return nil }
        let edition = PlaybackEditions.editions(from: versions, variants: variants)
            .first { $0.versions.contains { $0.fileId == scheduledFileId } }
        guard let edition, let slotLength = scheduled.duration, slotLength > 0 else { return scheduled }
        let sameLength = edition.versions.filter { version in
            guard let length = version.duration, (version.presentationPartTotal ?? 0) <= 1 else { return false }
            return length > position && abs(length - slotLength) <= slotLengthToleranceSeconds
        }
        return autoFile(in: sameLength, cap: qualityCap(preferredQualityId)) ?? scheduled
    }

    /// Whether every version is 4K or larger.
    static func isOnly4K(_ versions: [FileVersion]) -> Bool {
        !versions.isEmpty && versions.allSatisfy { resolutionRank($0.resolution) >= resolutionRank("2160p") }
    }

    /// Auto within one edition: the first known-resolution first-part file
    /// in server order that fits the cap, else the closest one above it. The
    /// server owns version preference order; the client applies only its local
    /// resolution cap. A file of unknown resolution plays only when nothing
    /// else can.
    private static func autoFile(in files: [FileVersion], cap: Int?) -> FileVersion? {
        let firstParts = files.filter { ($0.presentationPartIndex ?? 1) <= 1 }
        let candidates = firstParts.isEmpty ? files : firstParts
        let known = candidates.filter { resolutionRank($0.resolution) > 0 }
        guard !known.isEmpty else { return candidates.first }
        guard let cap else { return known.first }
        if let fits = known.first(where: { resolutionRank($0.resolution) <= cap }) {
            return fits
        }
        let lowest = known.map { resolutionRank($0.resolution) }.min()
        return known.first { resolutionRank($0.resolution) == lowest }
    }

    /// The quality as a resolution rank, or nil when it caps nothing: Auto,
    /// 4K, and anything whose resolution is unknown. An id outside the
    /// Settings list, such as a rung picked in the player (`1080p-low`),
    /// caps by the resolution it names.
    private static func qualityCap(_ quality: String?) -> Int? {
        let id = ApplePlaybackQuality.normalizeStoredId(quality)
        guard id != ApplePlaybackQuality.ultraHDId else { return nil }
        let resolution: String
        if id != ApplePlaybackQuality.autoId {
            resolution = AppleQualityAxes.split(id).resolution
        } else {
            let rung = ApplePlaybackQuality.protocolV3QualityId(quality)
            resolution = rung.split(separator: "-").first.map(String.init) ?? rung
        }
        let rank = resolutionRank(resolution)
        return rank > 0 ? rank : nil
    }

    /// The server's resolution rank (`internal/access/quality.go`), plus the
    /// 4k and 8k spellings. Anything else is unknown (0).
    private static func resolutionRank(_ value: String?) -> Int {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "480p": return 1
        case "720p": return 2
        case "1080p": return 3
        case "2160p", "4k": return 4
        case "4320p", "8k": return 5
        default: return 0
        }
    }
}
