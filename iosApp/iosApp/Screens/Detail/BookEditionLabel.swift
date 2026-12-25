import Foundation

/// How a recording of a book is named beside the others. The narrators tell
/// recordings apart; the title, publisher and year tell those of one
/// narrator apart.
enum BookEditionLabel {
    static func title(_ edition: BookEdition, locale: Locale) -> String {
        let narrators = edition.narrators.map(\.name).filter { !$0.isEmpty }
        return AudiobookDetailFormatting.peopleSummary(narrators, visible: 2)
            ?? [edition.title, edition.publisher].compactMap { $0 }.first { !$0.isEmpty }
            ?? AppLanguage.string(.detailTypeAudiobook, locale: locale)
    }

    /// "10h 24m · Brightwood Audio, 2004 · 6h 1m left".
    static func detail(_ edition: BookEdition, isFinished: Bool, locale: Locale) -> String {
        var pieces = [PlayerTimeFormatter.formatRuntime(edition.durationSeconds ?? 0, locale: locale)]
        pieces.append([
            edition.publisher, edition.year.flatMap { $0 > 0 ? LocaleFormat.integer($0, locale: locale) : nil },
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        if isFinished {
            pieces.append(AppLanguage.string(.detailAudiobookFinished, locale: locale))
        } else if let duration = edition.durationSeconds,
                  let position = PlaybackResumePoint.position(edition.positionSeconds, duration: duration) {
            let left = PlayerTimeFormatter.formatRuntime(duration - position, locale: locale)
            if !left.isEmpty { pieces.append(AppLanguage.string(.homeTimeLeft(left), locale: locale)) }
        }
        return pieces.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The recordings a book's page offers in its Edition selector.
struct BookEditionPicker {
    struct Option: Identifiable, Equatable {
        /// The edition's ID.
        let id: String
        let title: String
        let detail: String
        let isSelected: Bool
    }

    let editions: [BookEdition]
    let shownId: String
    /// The recordings the profile finished, with marks made on this page.
    let finishedIds: Set<String>
    let onSelect: (String) -> Void

    /// With one recording there is nothing to choose, and the page looks as
    /// it does for any other title with one version.
    var isOffered: Bool { editions.count > 1 }

    func options(locale: Locale) -> [Option] {
        editions.map { edition in
            Option(
                id: edition.contentId,
                title: BookEditionLabel.title(edition, locale: locale),
                detail: BookEditionLabel.detail(edition, isFinished: finishedIds.contains(edition.contentId), locale: locale),
                isSelected: edition.contentId == shownId
            )
        }
    }
}
