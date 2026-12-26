import Foundation

/// What a playable item offers a detail page's Version, Edition, Audio and
/// Subtitles selectors. A movie page reads its `ItemDetail`; a series page
/// reads the selected episode's `ItemDetail` (Apple TV) or `WatchDetail`
/// (iPhone, iPad, Mac).
protocol DetailPlaybackSource {
    var contentId: String { get }
    var seriesId: String? { get }
    var selectableVersions: [FileVersion] { get }
    var userData: LeafItemUserData? { get }
    var playbackVariants: [PlaybackVariant]? { get }
    var effectiveSubtitleMode: String? { get }
    var effectiveSubtitleTrackSignature: SubtitleTrackSignature? { get }
    var showsForcedSubtitles: Bool { get }
}

extension ItemDetail: DetailPlaybackSource {
    var selectableVersions: [FileVersion] { versions ?? [] }
}

extension WatchDetail: DetailPlaybackSource {
    var selectableVersions: [FileVersion] { versions }
}

/// The picks behind one item's playback selectors, and the rules that keep
/// them pointing at streams of the file the page shows as that file changes.
/// The iPhone, iPad and Mac page and the Apple TV page both hold one for the
/// title and one for the selected episode, so the platforms can't drift.
///
/// `quality` is the quality Auto ranks files with, normally
/// `PlayerSettings.connectionPreferredQuality`.
struct DetailPlaybackSelection: Equatable {
    /// A Version pick, which pins the file. Nil is Auto.
    var versionFileId: Int?
    /// The cut Auto stays in. A Version pick records its own.
    var editionId: String?
    var audioTrackIndex: Int?
    /// The file the audio pick was made on. Only Apple TV keeps an audio pick
    /// through a reload, which `reconcileTracksAfterReload` checks it against.
    var audioFileId: Int?
    var subtitleTrackIndex: Int?
    /// The viewer picked the subtitle on this visit, rather than the page
    /// seeding it from the saved preference.
    var subtitleWasManuallySelected = false
    /// The file the subtitle pick was made on; a reload keeps the pick only
    /// while it shows that file.
    var subtitleFileId: Int?

    // MARK: - The shown file

    /// The file the selectors describe: the pinned one, else Auto's pick in
    /// the chosen edition.
    func displayVersion(
        in source: DetailPlaybackSource,
        versionFileId: Int?? = nil,
        quality: String
    ) -> FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: source.selectableVersions,
            selectedFileId: versionFileId ?? self.versionFileId,
            lastFileId: source.userData?.lastFileId,
            lastFileInProgress: source.userData?.hasResumePoint ?? false,
            preferredQualityId: quality,
            editionId: editionId,
            lastEditionKey: source.userData?.lastEditionKey,
            variants: source.playbackVariants
        )
    }

    /// `candidate` when the file shown for `versionFileId` has that audio
    /// stream, else Auto.
    func sanitizedAudioTrackIndex(
        _ candidate: Int?,
        in source: DetailPlaybackSource,
        versionFileId: Int?? = nil,
        quality: String
    ) -> Int? {
        guard let candidate else { return nil }
        let version = displayVersion(in: source, versionFileId: versionFileId, quality: quality)
        return Self.validAudioIndex(candidate, on: version)
    }

    private static func validAudioIndex(_ candidate: Int?, on version: FileVersion?) -> Int? {
        guard let candidate, version?.audioTracks?.indices.contains(candidate) == true else { return nil }
        return candidate
    }

    /// `candidate` when the shown file offers that subtitle and the server
    /// can deliver it, else Auto: starting on an unsupported track would be
    /// refused. Negative indexes (Off) always stand.
    func sanitizedSubtitleTrackIndex(
        _ candidate: Int?,
        in source: DetailPlaybackSource,
        versionFileId: Int?? = nil,
        quality: String
    ) -> Int? {
        Self.validSubtitleIndex(candidate, on: displayVersion(in: source, versionFileId: versionFileId, quality: quality))
    }

    private static func validSubtitleIndex(_ candidate: Int?, on version: @autoclosure () -> FileVersion?) -> Int? {
        guard let candidate, candidate >= 0 else { return candidate }
        let available = version()?.subtitleTracks?.contains { !$0.hasUnsupportedFormat && $0.selectionIndex == candidate }
        return available == true ? candidate : nil
    }

    // MARK: - Picks

    /// A Version pick. Nil returns to Auto in the pinned file's cut. When the
    /// pick changes the displayed file, the explicit audio ordinal belonged to
    /// the old file's track list and clears so the saved audio preference can
    /// resolve cleanly against the new file.
    mutating func selectVersion(_ fileId: Int?, in source: DetailPlaybackSource, quality: String) {
        let previous = displayVersion(in: source, quality: quality)
        if let fileId {
            editionId = PlaybackEditions.edition(forFileId: fileId, in: source.selectableVersions)?.id
        }
        versionFileId = fileId
        let next = displayVersion(in: source, quality: quality)
        audioTrackIndex = next?.fileId == previous?.fileId ? Self.validAudioIndex(audioTrackIndex, on: next) : nil
        carrySubtitle(in: source, from: previous, to: next)
    }

    /// An Edition pick: Version returns to Auto in that edition. When that
    /// changes the file, the audio pick named a stream of the old file, so it
    /// goes, and the subtitle moves to the new file's matching track.
    mutating func selectEdition(_ id: String, in source: DetailPlaybackSource, quality: String) {
        let previous = displayVersion(in: source, quality: quality)
        editionId = id
        versionFileId = nil
        let next = displayVersion(in: source, quality: quality)
        guard next?.fileId != previous?.fileId else { return }
        audioTrackIndex = nil
        carrySubtitle(in: source, from: previous, to: next)
    }

    /// After a Version or Edition pick moved the page off `previous`: a
    /// subtitle index names a stream of that file, so it becomes the shown
    /// file's matching track. The moved track no longer belongs to the file
    /// it was picked on, so a reload reseeds it from the saved preference.
    private mutating func carrySubtitle(in source: DetailPlaybackSource, from previous: FileVersion?, to next: FileVersion?) {
        subtitleFileId = DetailPlaybackFormatting.subtitlePickFileAfterVersionPick(
            subtitleFileId,
            index: subtitleTrackIndex,
            movingFrom: previous,
            to: next
        )
        subtitleTrackIndex = Self.validSubtitleIndex(
            DetailPlaybackFormatting.subtitleIndexAfterVersionPick(
                subtitleTrackIndex,
                movingFrom: previous,
                to: next,
                isManualPick: subtitleWasManuallySelected,
                signature: source.effectiveSubtitleTrackSignature,
                mode: source.effectiveSubtitleMode,
                showForced: source.showsForcedSubtitles,
                usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
            ),
            on: next
        )
    }

    // MARK: - Seeding

    /// The subtitle the saved preference picks on the shown file.
    func launchSubtitleIndex(in source: DetailPlaybackSource, quality: String) -> Int? {
        DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: displayVersion(in: source, quality: quality),
            signature: source.effectiveSubtitleTrackSignature,
            mode: source.effectiveSubtitleMode,
            showForced: source.showsForcedSubtitles,
            usesDeviceSettings: PlayerSettings.shared.subtitleMatchesSystemAppearance
        )
    }

    /// Shows a server-remembered subtitle in the selector on entry. The
    /// pick is per-visit state, so without this the selector would reopen
    /// on Auto even though the pick was saved; audio needs no equivalent
    /// because its row falls back to the effective track. With the device's
    /// caption style in charge, the device picks too.
    mutating func seedSubtitleIfNeeded(in source: DetailPlaybackSource?, quality: String) {
        if PlayerSettings.shared.subtitleMatchesSystemAppearance {
            if !subtitleWasManuallySelected { subtitleTrackIndex = nil }
            return
        }
        guard !subtitleWasManuallySelected, subtitleTrackIndex == nil, let source else { return }
        subtitleTrackIndex = launchSubtitleIndex(in: source, quality: quality)
    }

    /// Re-derives the seeded subtitle after a reload, unless the viewer picked
    /// one on this visit and the page still shows it: the same file, which
    /// still offers that track.
    mutating func reseedSubtitle(in source: DetailPlaybackSource, quality: String) {
        let shown = displayVersion(in: source, quality: quality)
        if subtitleWasManuallySelected, DetailPlaybackFormatting.keepsManualSubtitlePick(
            subtitleTrackIndex,
            pickedFileId: subtitleFileId,
            reloadedFileId: shown?.fileId,
            isAvailable: { Self.validSubtitleIndex($0, on: shown) != nil }
        ) { return }
        subtitleTrackIndex = nil
        subtitleWasManuallySelected = false
        subtitleFileId = nil
        seedSubtitleIfNeeded(in: source, quality: quality)
    }

    /// Auto can show another file after a reload: a new visit returns to the
    /// last-played cut, and playback moves a title between its parts. A track
    /// pick names a stream of the file it was made on, so it goes when that
    /// file does.
    mutating func reconcileTracksAfterReload(in source: DetailPlaybackSource, quality: String) {
        guard let shown = displayVersion(in: source, quality: quality) else { return }
        if audioFileId != shown.fileId { audioTrackIndex = nil }
        reseedSubtitle(in: source, quality: quality)
    }

    // MARK: - Play

    /// The file and track picks Play sends: the file the page shows, for
    /// the watch state the resume position came from (`watchState`). Only a
    /// Version pick pins it (`pinsVersion`); otherwise the server may fall
    /// back to another file of the same edition. `pinnedFileId` overrides
    /// the Version pick, as for a version chosen on an episode card.
    func pageStart(
        in source: DetailPlaybackSource,
        pinnedFileId: Int? = nil,
        startFromBeginning: Bool,
        resumePosition: Double?,
        watchState: LeafItemUserData?,
        quality: String
    ) -> DetailVersionSelection.PageStart {
        DetailVersionSelection.pageStart(
            versions: source.selectableVersions,
            pinnedFileId: pinnedFileId ?? versionFileId,
            editionId: editionId,
            shownWith: source.userData,
            startsWith: watchState,
            resumePosition: resumePosition,
            preferredQualityId: quality,
            startFromBeginning: startFromBeginning,
            audioTrackIndex: audioTrackIndex,
            subtitleTrackIndex: subtitleTrackIndex,
            variants: source.playbackVariants
        )
    }

    // MARK: - Remembering picks

    // Selector picks are remembered server-side (web-app parity): episodes
    // key by series id so one choice covers the series, movies by their own
    // content id. Auto (nil) clears the override so the library and profile
    // cascade applies again.

    static func prefKey(for source: DetailPlaybackSource?) -> String? {
        TrackSelectionPersistence.prefKey(seriesId: source?.seriesId, contentId: source?.contentId)
    }

    static func persistAudio(prefKey: String?, version: FileVersion?, requested: Int?, sanitized: Int?) {
        guard let prefKey else { return }
        guard let requested else {
            TrackSelectionPersistence.clearAudio(prefKey: prefKey)
            return
        }
        guard requested == sanitized, let version,
              let request = TrackSelectionPersistence.audioRequest(version: version, ordinal: requested)
        else { return }
        TrackSelectionPersistence.saveAudio(prefKey: prefKey, request: request)
    }

    static func persistSubtitle(prefKey: String?, version: FileVersion?, requested: Int?, sanitized: Int?) {
        guard let prefKey else { return }
        guard let requested else {
            TrackSelectionPersistence.clearSubtitle(prefKey: prefKey)
            return
        }
        guard requested == sanitized, let version,
              let request = TrackSelectionPersistence.subtitleRequest(version: version, ffIndex: requested)
        else { return }
        TrackSelectionPersistence.saveSubtitle(prefKey: prefKey, request: request)
    }
}
