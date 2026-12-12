#if os(tvOS)
import SwiftUI

/// Shared visual tokens for the tvOS "Lounge" audiobook screens.
enum TVAudiobookStyle {
    /// Warm gold used for the series locator, matching the mockup's
    /// `rgba(233,213,162,.8)`.
    static let gold = Color(red: 0.913, green: 0.835, blue: 0.635).opacity(0.8)
}

/// Derives everything the Lounge screen, chapter picker, and info screen need
/// from an `ItemDetail`, in one place. It reuses `AudiobookPlaybackContext`
/// for the stitched timeline and `AudiobookProgress` for the pure decisions,
/// so the three views stay consistent and carry no timeline math of their own.
struct TVAudiobookViewModel {
    let detail: ItemDetail
    let isMarkedFinished: Bool

    /// Stitched at init: `AudiobookPlaybackContext(detail:)` walks every part
    /// and chapter, so computing it per property access would make nearly the
    /// whole surface O(parts + chapters) on each body evaluation.
    private let context: AudiobookPlaybackContext?

    // MARK: - Timeline

    let parts: [FileVersion]

    @MainActor
    init(detail: ItemDetail, isMarkedFinished: Bool? = nil) {
        self.detail = detail
        self.isMarkedFinished = isMarkedFinished ?? (detail.userData?.played ?? false)
        let timeline = Timeline.resolve(for: detail)
        self.context = timeline.context
        self.parts = timeline.parts
    }

    /// The stitched timeline depends only on the book's files and its total
    /// duration. Views build this model in their initializers, which re-run on
    /// every parent body pass, so the last timeline is reused while those
    /// inputs are unchanged (the array compare short-circuits on shared
    /// storage).
    private struct Timeline {
        let contentId: String
        let versions: [FileVersion]?
        let totalDurationSeconds: Int?
        let context: AudiobookPlaybackContext?
        let parts: [FileVersion]

        @MainActor private static var last: Timeline?

        @MainActor
        static func resolve(for detail: ItemDetail) -> Timeline {
            if let last,
               last.contentId == detail.contentId,
               last.totalDurationSeconds == detail.audiobook?.totalDurationSeconds,
               last.versions == detail.versions {
                return last
            }
            let timeline = Timeline(
                contentId: detail.contentId,
                versions: detail.versions,
                totalDurationSeconds: detail.audiobook?.totalDurationSeconds,
                context: AudiobookPlaybackContext(detail: detail),
                parts: AudiobookPlaybackContext.audioParts(of: detail)
            )
            last = timeline
            return timeline
        }
    }

    var chapters: [AudioPlaybackChapter] { context?.chapters ?? [] }
    var tracks: [AudioPlaybackTrack] { context?.tracks ?? [] }

    var totalDuration: Double {
        let partTotal = parts.reduce(0) { $0 + AudiobookPlaybackContext.partDuration($1) }
        if let context, context.totalDurationSeconds > 0 { return max(context.totalDurationSeconds, partTotal) }
        if let total = detail.audiobook?.totalDurationSeconds, total > 0 { return max(Double(total), partTotal) }
        if let duration = detail.userData?.durationSeconds, duration > 0 { return max(duration, partTotal) }
        return partTotal
    }

    var position: Double { max(0, detail.userData?.positionSeconds ?? 0) }

    /// Finished was switched on from this page before the payload caught up;
    /// that choice beats any saved resume position.
    private var wasJustMarkedFinished: Bool {
        isMarkedFinished && detail.userData?.played != true
    }

    var resumePosition: Double? {
        guard !wasJustMarkedFinished else { return nil }
        return AudiobookProgress.resumePosition(
            position: detail.userData?.positionSeconds,
            totalDuration: totalDuration
        )
    }

    var isFinished: Bool {
        AudiobookProgress.isFinished(
            played: isMarkedFinished,
            position: position,
            totalDuration: totalDuration
        )
    }

    var currentChapterIndex: Int? {
        AudiobookProgress.currentChapterIndex(chapters: chapters, position: position)
    }

    var percentComplete: Int { Int(fraction * 100 + 0.5) }

    var fraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, position / totalDuration))
    }

    // MARK: - Identity

    var title: String {
        AudiobookDetailFormatting.cleanTitle(detail.title, seriesName: detail.audiobook?.series?.name)
    }

    var eyebrow: String {
        if let genre = detail.genres?.first, !genre.isEmpty {
            return AppLanguage.string(.detailAudiobookLabelWithGenre(genre.uppercased()))
        }
        return AppLanguage.string(.detailAudiobookLabel)
    }

    var seriesLine: String? {
        let volume = AudiobookDetailFormatting.volume(in: detail.title)
        let index = detail.audiobook?.series?.entries
            .first(where: { $0.contentId == detail.contentId })?
            .seriesIndex ?? volume.index
        return AudiobookDetailFormatting.seriesLine(
            name: detail.audiobook?.series?.name,
            index: index,
            total: volume.total
        )
    }

    struct Credits { let author: String?; let narrator: String? }

    var credits: Credits? {
        let author = AudiobookDetailFormatting.peopleSummary(
            detail.audiobook?.authors.map(\.name) ?? [], visible: 2
        )
        let narrator = AudiobookDetailFormatting.peopleSummary(
            detail.audiobook?.narrators.map(\.name) ?? [], visible: 2
        )
        if author == nil && narrator == nil { return nil }
        return Credits(author: author, narrator: narrator)
    }

    // MARK: - State cluster

    enum State {
        case inProgress(fraction: Double, percent: Int, line1: String, line2: String?)
        case notStarted(line1: String, line2: String?)
        case finished(line1: String, line2: String?)
    }

    var state: State {
        if resumePosition != nil {
            return .inProgress(
                fraction: fraction,
                percent: percentComplete,
                line1: inProgressLine1,
                line2: inProgressLine2
            )
        }
        if isFinished {
            return .finished(line1: AppLanguage.string(.detailAudiobookFinished), line2: runtimeLabel.nonEmptyOrNil)
        }
        return .notStarted(line1: AppLanguage.string(.detailAudiobookNotStarted), line2: notStartedLine2)
    }

    /// "Chapter 24 · What the Tide Owes", or a listened-time line when the
    /// book carries no chapters.
    private var inProgressLine1: String {
        guard let index = currentChapterIndex, chapters.indices.contains(index) else {
            let listened = PlayerTimeFormatter.formatRuntime(position)
            return AppLanguage.string(
                listened.isEmpty ? .detailAudiobookInProgress : .detailAudiobookListened(listened)
            )
        }
        return AppLanguage.string(.detailAudiobookCurrentChapter(LocaleFormat.integer(index + 1), chapterTitle(index)))
    }

    /// "8:12 into the chapter · 5h 28m left in the book".
    private var inProgressLine2: String? {
        var pieces: [String] = []
        if let index = currentChapterIndex, chapters.indices.contains(index) {
            let intoChapter = max(0, position - chapters[index].startSeconds)
            pieces.append(AppLanguage.string(.detailAudiobookIntoChapter(PlayerTimeFormatter.formatHMS(intoChapter))))
        }
        let left = max(0, totalDuration - position)
        let leftLabel = PlayerTimeFormatter.formatRuntime(left)
        if !leftLabel.isEmpty {
            pieces.append(AppLanguage.string(.detailAudiobookLeftInBook(leftLabel)))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }

    /// "14h 22m · 38 chapters" (chapter count omitted when none).
    private var notStartedLine2: String? {
        var pieces: [String] = []
        let runtime = runtimeLabel
        if !runtime.isEmpty { pieces.append(runtime) }
        if !chapters.isEmpty {
            pieces.append(AppLanguage.string(.detailAudiobookChapterCount(count: chapters.count, LocaleFormat.integer(chapters.count))))
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }

    var runtimeLabel: String { PlayerTimeFormatter.formatRuntime(totalDuration) }

    func chapterTitle(_ index: Int) -> String {
        guard chapters.indices.contains(index) else { return AppLanguage.string(.detailAudiobookChapter(LocaleFormat.integer(index + 1))) }
        if let title = chapters[index].title, !title.isEmpty { return title }
        return AppLanguage.string(.detailAudiobookChapter(LocaleFormat.integer(index + 1)))
    }

    // MARK: - Actions

    /// Chapters is only worth a button when there's something to pick — real
    /// chapters, or more than one part to jump between.
    var showsChapters: Bool { !chapters.isEmpty || parts.count > 1 }

    var primaryIcon: String {
        resumePosition == nil && isFinished ? "arrow.counterclockwise" : "play.fill"
    }

    var primaryLabel: LocalizedStringResource {
        if resumePosition != nil { return .detailResume }
        if isFinished { return .detailPlayAgain }
        return .commonPlay
    }

    @MainActor
    func performPrimary(_ store: AudioPlaybackStore, libraryId: Int? = nil) {
        if let resumePosition {
            store.play(contentId: detail.contentId, restart: false, startPosition: resumePosition, libraryId: libraryId)
        } else if isFinished {
            store.play(contentId: detail.contentId, restart: true, libraryId: libraryId)
        } else {
            store.play(contentId: detail.contentId, restart: false, libraryId: libraryId)
        }
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}
#endif
