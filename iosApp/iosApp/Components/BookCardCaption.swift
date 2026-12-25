import Foundation

/// A card model that can be a book: Home section rows and catalog rows.
protocol BookCardSource {
    var type: String { get }
    var positionSeconds: Double? { get }
    var durationSeconds: Double? { get }
    var book: BookCard? { get }
    var authors: [String]? { get }
}

extension SectionItem: BookCardSource {}
extension BrowseItem: BookCardSource {}

/// The line under a book's card: "6h 2m left" once it is started, else how
/// long it is. A card can describe an ebook, when that was used last; its
/// pages mean nothing here, so the card names the author instead.
enum BookCardCaption {
    static func line(for item: some BookCardSource, locale: Locale) -> String? {
        guard SiloMediaType.isBookOrAudiobook(item.type) else { return nil }
        if let position = item.positionSeconds, let duration = item.durationSeconds,
           PlaybackResumePoint.position(position, duration: duration) != nil {
            let left = PlayerTimeFormatter.formatRuntime(duration - position, locale: locale)
            if !left.isEmpty { return AppLanguage.string(.homeTimeLeft(left), locale: locale) }
        }
        let length = PlayerTimeFormatter.formatRuntime(item.book?.listening?.durationSeconds ?? 0, locale: locale)
        if !length.isEmpty { return length }
        return item.authors?.first { !$0.isEmpty }
    }
}
