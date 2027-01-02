import SwiftUI

/// What the details of a program say besides its title, its times and its
/// description. Whatever the guide and the library leave out is not here.
struct LiveTVProgramInfo: Equatable {
    /// Everyone credited in one role, in the server's order.
    struct People: Equatable, Identifiable {
        let role: LiveTVCreditRole
        var members: [LiveTVCredit]
        var id: LiveTVCreditRole { role }
        var namesCharacters: Bool { members.contains { $0.character?.liveTVNonblank != nil } }
    }

    let kind: LiveTVProgramKind?
    /// All of them, each once.
    let genres: [String]
    /// Nil where a full date says it.
    let year: Int?
    let contentRating: String?
    let starRating: String?
    let runtimeMinutes: Int?
    let isRepeat: Bool
    /// Calendar days as the server sends them, never both.
    let airDate: String?
    let releaseDate: String?
    let people: [People]

    /// `isLive` tells a guide's listing from the library's own title: a guide's
    /// date is a release date only for a movie.
    init(program: LiveTVProgram, details: LiveTVProgramDetails?, summary: LiveTVProgramSummary?, isLive: Bool) {
        let program = details?.program ?? program
        kind = program.programKind
        // A summary stops at four, in the viewer's language. The program has the rest.
        let named = summary?.genres ?? [], all = program.categories ?? []
        var seen = Set<String>()
        genres = (named.isEmpty ? all : named.count < 4 ? named : named + all.dropFirst(named.count))
            .compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).liveTVNonblank }
            .filter { seen.insert($0.lowercased()).inserted }
        contentRating = summary?.contentRating?.liveTVNonblank ?? program.rating?.liveTVNonblank
        starRating = details?.starRating?.liveTVNonblank
        runtimeMinutes = summary?.runtime.flatMap { $0 > 0 ? $0 : nil }
        isRepeat = details?.isRepeat == true

        func day(_ raw: String?) -> String? {
            raw.flatMap { DetailDateFormatting.calendarDate($0, in: .gmt) == nil ? nil : $0 }
        }
        airDate = day(details?.airDate)
        releaseDate = airDate == nil && (!isLive || kind == .movie) ? day(details?.releaseDate) : nil
        year = airDate == nil && releaseDate == nil ? summary?.year ?? program.year : nil

        var people: [People] = []
        for credit in details?.credits ?? [] where credit.name.liveTVNonblank != nil {
            guard let role = LiveTVCreditRole(rawValue: credit.role) else { continue }
            if let index = people.firstIndex(where: { $0.role == role }) {
                people[index].members.append(credit)
            } else {
                people.append(People(role: role, members: [credit]))
            }
        }
        self.people = people
    }
}

extension LiveTVFormat {
    /// The short facts in one line, without the kind and the star rating, which
    /// are drawn beside it. A genre that is the kind's own name is not said twice.
    func facts(_ info: LiveTVProgramInfo) -> String? {
        let kind = info.kind.map { [$0.rawValue, AppLanguage.string($0.name, locale: locale)] } ?? []
        var parts = info.genres.filter { genre in
            !kind.contains { $0.caseInsensitiveCompare(genre) == .orderedSame }
        }
        if let year = info.year { parts.append(String(year)) }
        if let rating = info.contentRating { parts.append(rating) }
        if let minutes = info.runtimeMinutes { parts.append(duration(minutes: minutes)) }
        if info.isRepeat { parts.append(AppLanguage.string(.tvDetailRepeat, locale: locale)) }
        return parts.isEmpty ? nil : parts.joined(separator: "\u{00A0}· ") // i18n-ignore: a line may break after a dot, not before it
    }
}

/// A description in parts that each fit the screen of an Apple TV. The remote
/// moves from one part to the next, so nothing in between can be left out.
enum LiveTVReadingParts {
    static let longest = 500

    /// One part, unless the text is much longer than that.
    static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var rest = text[...]
        while rest.count > longest * 3 / 2 {
            let end = cut(rest)
            parts.append(String(rest[..<end]))
            rest = rest[end...].drop(while: \.isWhitespace)
        }
        parts.append(String(rest))
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// After the last line, sentence or word that ends in the second half.
    private static func cut(_ text: Substring) -> Substring.Index {
        let limit = text.index(text.startIndex, offsetBy: longest)
        let half = text[text.index(text.startIndex, offsetBy: longest / 2)..<limit]
        let sentence = half.indices.last { index in
            if "。！？".contains(half[index]) { return true }
            return ".!?…".contains(half[index]) && text[text.index(after: index)].isWhitespace
        }
        guard let last = half.lastIndex(where: \.isNewline) ?? sentence ?? half.lastIndex(where: \.isWhitespace) else { return limit }
        return text.index(after: last)
    }
}

extension LiveTVCreditRole {
    var name: LocalizedStringResource {
        switch self {
        case .director: .webTvCreditDirector
        case .actor: .webTvCreditActor
        case .writer: .webTvCreditWriter
        case .adapter: .webTvCreditAdapter
        case .producer: .webTvCreditProducer
        case .composer: .webTvCreditComposer
        case .editor: .webTvCreditEditor
        case .presenter: .webTvCreditPresenter
        case .commentator: .webTvCreditCommentator
        case .guest: .webTvCreditGuest
        }
    }
}

/// The program's kind, its short facts and its star rating.
struct LiveTVProgramFacts: View {
    let info: LiveTVProgramInfo
    let format: LiveTVFormat

    static func hasContent(_ info: LiveTVProgramInfo, format: LiveTVFormat) -> Bool {
        info.kind != nil || info.starRating != nil || format.facts(info) != nil
    }

    var body: some View {
        if let kind = info.kind { LiveTVKindLabel(kind: kind) }
        if let facts = format.facts(info) { Text(verbatim: facts) }
        if let rating = info.starRating {
            HStack(spacing: 5) {
                Image(systemName: "star.fill").imageScale(.small)
                Text(verbatim: rating).monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(.webTvDetailStarRating(rating)))
        }
    }
}

/// The full date and the people of a program, each beside its label.
struct LiveTVProgramCredits: View {
    let info: LiveTVProgramInfo
    let locale: Locale
    @Environment(\.dynamicTypeSize) private var typeSize

    static func hasContent(_ info: LiveTVProgramInfo) -> Bool {
        info.airDate != nil || info.releaseDate != nil || !info.people.isEmpty
    }

    var body: some View {
        // Beside each other, a label and its names would leave large text a
        // word per line.
        let isStacked = typeSize.isAccessibilitySize
        let rows = isStacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(GridLayout(alignment: .leadingFirstTextBaseline, horizontalSpacing: Self.gap, verticalSpacing: Self.gap / 2))
        rows {
            if let day = info.airDate { row(.detailAired, isStacked) { date(day) } }
            if let day = info.releaseDate { row(.detailReleased, isStacked) { date(day) } }
            ForEach(info.people) { group in
                row(group.role.name, isStacked) { names(group) }
            }
        }
    }

    @ViewBuilder
    private func row(_ label: LocalizedStringResource, _ isStacked: Bool, @ViewBuilder value: () -> some View) -> some View {
        let label = Text(label).foregroundStyle(Color.siloSecondaryText)
        if isStacked {
            VStack(alignment: .leading, spacing: 2) { label; value() }
                .accessibilityElement(children: .combine)
        } else {
            GridRow { label; value() }
                .accessibilityElement(children: .combine)
        }
    }

    private func date(_ day: String) -> some View {
        Text(verbatim: DetailDateFormatting.longDate(day, locale: locale) ?? day)
            .foregroundStyle(Color.siloOnSurface)
    }

    /// A character stands beside its actor, so those take a line each.
    @ViewBuilder
    private func names(_ group: LiveTVProgramInfo.People) -> some View {
        if group.namesCharacters {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(group.members.enumerated()), id: \.offset) { _, person in
                    let name = Text(verbatim: person.name).foregroundStyle(Color.siloOnSurface)
                    if let character = person.character?.liveTVNonblank {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) { name; part(character) }.lineLimit(1)
                            VStack(alignment: .leading, spacing: 0) { name; part(character) }
                        }
                    } else {
                        name
                    }
                }
            }
        } else {
            Text(verbatim: group.members.map(\.name).formatted(.list(type: .and, width: .narrow).locale(locale)))
                .foregroundStyle(Color.siloOnSurface)
        }
    }

    private func part(_ character: String) -> some View {
        Text(verbatim: character).foregroundStyle(Color.siloSecondaryText)
    }

    #if os(tvOS)
    private static let gap: CGFloat = 24
    #else
    private static let gap: CGFloat = 14
    #endif
}
