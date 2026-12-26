import Foundation

/// How a recording of a book is named beside the others. The narrators tell
/// recordings apart; the length, publisher and year tell those of one
/// narrator apart.
enum BookEditionLabel {
    static func title(_ edition: BookEdition, locale: Locale) -> String {
        let narrators = edition.narrators.map(\.name).filter { !$0.isEmpty }
        return AudiobookDetailFormatting.peopleSummary(narrators, visible: 2)
            ?? [edition.title, edition.publisher].compactMap { $0 }.first { !$0.isEmpty }
            ?? AppLanguage.string(.detailTypeAudiobook, locale: locale)
    }

    /// "10h 24m · Brightwood Audio, 2004 · 6h 1m left". `mark` is a Finished
    /// mark made on the page that `edition` may not show yet. A place means
    /// it resumes, also in a recording finished before.
    static func detail(_ edition: BookEdition, mark: Bool? = nil, locale: Locale) -> String {
        var pieces = [PlayerTimeFormatter.formatRuntime(edition.durationSeconds ?? 0, locale: locale)]
        pieces.append([
            edition.publisher, edition.year.flatMap { $0 > 0 ? LocaleFormat.integer($0, locale: locale) : nil },
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        let wasJustFinished = mark == true && !edition.played
        if !wasJustFinished, let duration = edition.durationSeconds,
           let position = PlaybackResumePoint.position(edition.positionSeconds, duration: duration) {
            let left = PlayerTimeFormatter.formatRuntime(duration - position, locale: locale)
            if !left.isEmpty { pieces.append(AppLanguage.string(.homeTimeLeft(left), locale: locale)) }
        } else if mark ?? edition.played {
            pieces.append(AppLanguage.string(.detailAudiobookFinished, locale: locale))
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
        /// What VoiceOver says for it where only the title is shown: with the
        /// detail when another recording has the same title.
        let spoken: String
        let isSelected: Bool
    }

    let editions: [BookEdition]
    let shownId: String
    /// Finished marks made on this page, by edition.
    let finishedMarks: [String: Bool]
    let onSelect: (String) -> Void

    /// With one recording there is nothing to choose, and the page looks as
    /// it does for any other title with one version.
    var isOffered: Bool { editions.count > 1 }

    func selected(locale: Locale) -> Option? {
        options(locale: locale).first(where: \.isSelected)
    }

    func options(locale: Locale) -> [Option] {
        let details = editions.map {
            BookEditionLabel.detail($0, mark: finishedMarks[$0.contentId], locale: locale)
        }
        var titles = editions.map { BookEditionLabel.title($0, locale: locale) }
        // Recordings that would look the same also say their title, and when
        // that doesn't tell them apart either, their language.
        let furtherNames: [(BookEdition) -> String?] = [
            { $0.title },
            { $0.language.flatMap { LocaleFormat.languageName($0, locale: locale) } },
        ]
        for name in furtherNames {
            let looks = zip(titles, details).map { "\($0)\n\($1)" }
            for index in editions.indices where looks.filter({ $0 == looks[index] }).count > 1 {
                guard let name = name(editions[index]), !name.isEmpty, name != titles[index] else { continue }
                titles[index] += " · \(name)"
            }
        }
        return editions.indices.map { index in
            let title = titles[index]
            let isUnique = titles.filter { $0 == title }.count == 1
            return Option(
                id: editions[index].contentId,
                title: title,
                detail: details[index],
                spoken: isUnique || details[index].isEmpty ? title : "\(title), \(details[index])",
                isSelected: editions[index].contentId == shownId
            )
        }
    }
}
