import Foundation

/// A card model that can be a book: Home section rows and catalog rows.
protocol BookCardSource {
    var contentId: String { get }
    var type: String { get }
    var title: String { get }
    var runtime: Int? { get }
    var posterUrl: String? { get }
    var identity: TitleIdentity { get }
    var positionSeconds: Double? { get }
    var durationSeconds: Double? { get }
    var book: BookCard? { get }
    var authors: [String]? { get }
}

extension SectionItem: BookCardSource {}
extension BrowseItem: BookCardSource {}

extension BookCardSource {
    /// Where Play resumes the title and how long that is. A book read last as
    /// an ebook has both for the audiobook beside it, the place as a share.
    var resumePlace: (position: Double?, duration: Double?) {
        let isAudiobook = book?.format == .audiobook
        let duration = durationSeconds ?? (isAudiobook ? book?.durationSeconds : book?.audiobook?.durationSeconds)
        let share = isAudiobook ? nil : book?.audiobook?.progressRatio
        return (positionSeconds ?? duration.flatMap { duration in share.map { $0 * duration } }, duration)
    }
}

/// The line under a book's card: "6h 2m left" once it is started, else how
/// long it is, else its author.
enum BookCardCaption {
    static func line(for item: some BookCardSource, locale: Locale) -> String? {
        guard SiloMediaType.isBookOrAudiobook(item.type) else { return nil }
        let place = item.resumePlace
        if let position = place.position, let duration = place.duration,
           PlaybackResumePoint.position(position, duration: duration) != nil {
            let left = PlayerTimeFormatter.formatRuntime(duration - position, locale: locale)
            if !left.isEmpty { return AppLanguage.string(.homeTimeLeft(left), locale: locale) }
        }
        let length = PlayerTimeFormatter.formatRuntime(place.duration ?? 0, locale: locale)
        if !length.isEmpty { return length }
        return item.authors?.first { !$0.isEmpty }
    }
}
