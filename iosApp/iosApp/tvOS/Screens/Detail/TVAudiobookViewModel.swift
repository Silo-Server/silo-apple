#if os(tvOS)
import SwiftUI

/// Shared visual tokens for the tvOS "Lounge" audiobook screens.
enum TVAudiobookStyle {
    /// Warm gold used for the series locator, matching the mockup's
    /// `rgba(233,213,162,.8)`.
    static let gold = Color(red: 0.913, green: 0.835, blue: 0.635).opacity(0.8)
}

/// Derives everything the Lounge screen, chapter picker, and info screen need
/// from an `ItemDetail`, in one place. Progress, the primary action and the
/// book's identity come from `BookDetailPresentation`, the model the iPhone,
/// iPad and Mac page uses, so the platforms can't drift; this adds the
/// chapter timeline (`AudiobookPlaybackContext`) the TV screens draw.
struct TVAudiobookViewModel {
    let detail: ItemDetail
    let isMarkedFinished: Bool
    /// The shared rules for progress, the primary action and the title.
    let book: BookDetailPresentation

    /// Stitched at init: `AudiobookPlaybackContext(detail:)` walks every part
    /// and chapter, so computing it per property access would make nearly the
    /// whole surface O(parts + chapters) on each body evaluation.
    private let context: AudiobookPlaybackContext?

    // MARK: - Timeline

    let parts: [FileVersion]

    @MainActor
    init(detail: ItemDetail, isMarkedFinished: Bool? = nil) {
        self.detail = detail
        let isMarkedFinished = isMarkedFinished ?? (detail.userData?.played ?? false)
        self.isMarkedFinished = isMarkedFinished
        let timeline = Timeline.resolve(for: detail)
        self.book = BookDetailPresentation(
            detail: detail, isMarkedFinished: isMarkedFinished,
            timelineDuration: timeline.context?.totalDurationSeconds
        )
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

    var totalDuration: Double { book.totalDurationSeconds }
    var position: Double { book.positionSeconds }

    /// Nil unless the primary action resumes, including right after Finished
    /// was switched on from this page.
    var resumePosition: Double? {
        if case .resume(let position) = book.primaryAction { return position }
        return nil
    }

    var isFinished: Bool { book.isFinished }

    var currentChapterIndex: Int? {
        AudiobookProgress.currentChapterIndex(chapters: chapters, position: position)
    }

    var percentComplete: Int { Int(fraction * 100 + 0.5) }

    var fraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, position / totalDuration))
    }

    // MARK: - Identity

    var title: String { book.title }

    var eyebrow: String {
        if let genre = detail.genres?.first, !genre.isEmpty {
            return AppLanguage.string(.detailAudiobookLabelWithGenre(genre.uppercased()))
        }
        return AppLanguage.string(.detailAudiobookLabel)
    }

    var seriesLine: String? { book.seriesLine }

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
        guard canPlay else {
            return .notStarted(line1: AppLanguage.string(.detailBookEditionWithoutFile), line2: nil)
        }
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

    /// A recording whose file is gone stays on the page and can't play.
    var canPlay: Bool { !parts.isEmpty }

    var primaryIcon: String { book.primaryIcon }

    /// Without the time left that the iPhone label adds: the TV pill keeps
    /// to one short word.
    var primaryLabel: LocalizedStringResource {
        switch book.primaryAction {
        case .resume: .detailResume
        case .playAgain: .detailPlayAgain
        case .play: .commonPlay
        }
    }

    @MainActor
    func performPrimary(_ store: AudioPlaybackStore, libraryId: Int? = nil) {
        switch book.primaryAction {
        case .playAgain:
            store.play(contentId: detail.contentId, restart: true, libraryId: libraryId)
        case .resume, .play:
            // The player reads the saved position after any close still
            // saving one, which this page's copy may predate. An explicit
            // position is a chapter selection, including chapter one at zero.
            store.play(contentId: detail.contentId, restart: false, libraryId: libraryId)
        }
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}
#endif
