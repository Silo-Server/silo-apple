import os
import SwiftUI

/// How the guide writes times, days and program names: in the guide's zone
/// and the app's language.
struct LiveTVFormat: Equatable {
    let zone: TimeZone
    let locale: Locale

    /// A clock time, "8:30 PM" or "20:30" as the device prefers.
    func time(_ date: Date) -> String {
        LiveTVTimeZone.clock(date, in: zone, locale: locale)
    }

    private func clockLabels(_ start: Date, _ end: Date, showZone: Bool) -> (String, String) {
        // A local program can appear to end before it starts when clocks go back.
        if zone.secondsFromGMT(for: start) != zone.secondsFromGMT(for: end) {
            return (timeWithZone(start), timeWithZone(end))
        }
        return (time(start), showZone ? zonedTime(end) : time(end))
    }

    func timeRange(_ start: Date, _ end: Date) -> String {
        let (from, to) = clockLabels(start, end, showZone: false)
        return directed(AppLanguage.string(.tvTimeRange(from, to), locale: locale))
    }

    /// Each time is isolated, so nothing in the line says which way it runs.
    /// Without a mark it falls back to left to right and an Arabic range
    /// reads from its end.
    private func directed(_ range: String) -> String {
        locale.language.characterDirection == .rightToLeft ? "\u{200F}\(range)" : range
    }

    /// "Up next · 9:00 PM · Title", with the day when `now` is given and it is
    /// not today. A line may break after a dot, not before it.
    func upNext(_ next: LiveTVOnNowCard.UpNext, now: Date? = nil) -> String {
        let time = now.map { start(of: next, now: $0) } ?? zonedTime(next.start)
        return AppLanguage.string(.tvOnNowNext(time, AppLanguage.isolated(next.title)), locale: locale)
            .replacingOccurrences(of: " ·", with: "\u{00A0}·")
    }

    /// The program a search found, with the day when it is not today.
    func upcoming(_ found: LiveTVOnNowCard.UpNext, now: Date) -> String {
        AppLanguage.string(.tvSearchUpcoming(AppLanguage.isolated(found.title), start(of: found, now: now)), locale: locale)
    }

    func start(of found: LiveTVOnNowCard.UpNext, now: Date) -> String {
        let time = zonedTime(found.start)
        return LiveTVTimeZone.isSameDay(found.start, now, in: zone) ? time : "\(shortDay(found.start)) \(time)"
    }

    private func timeWithZone(_ date: Date) -> String {
        "\(time(date)) \(LiveTVTimeZone.abbreviation(for: zone, at: date))"
    }

    func zoneLabel(at date: Date) -> String? {
        LiveTVTimeZone.label(for: zone, at: date)
    }

    func zonedTime(_ date: Date) -> String {
        guard let label = zoneLabel(at: date) else { return time(date) }
        return "\(time(date)) \(label)"
    }

    /// Repeated hours need their own zone even when the device uses the guide’s zone.
    func rulerTime(_ date: Date, in guide: LiveTVGuideWindow) -> String {
        guard zone.secondsFromGMT(for: guide.start) != zone.secondsFromGMT(for: guide.end) else {
            return time(date)
        }
        return timeWithZone(date)
    }

    /// A tick's time on the ruler, with the day in front where a new day starts.
    func rulerLabel(_ tick: Date, in guide: LiveTVGuideWindow) -> String {
        let clock = rulerTime(tick, in: guide)
        return LiveTVTimeZone.isSameDay(tick, tick.addingTimeInterval(-LiveTVGuideLoader.step), in: zone)
            ? clock : "\(shortDay(tick)) \(clock)"
    }

    func zonedTimeRange(_ start: Date, _ end: Date) -> String {
        let (from, to) = clockLabels(start, end, showZone: true)
        return directed(AppLanguage.string(.tvTimeRange(from, to), locale: locale))
    }

    /// "Thursday, December 3", for a window that is not today.
    func day(_ date: Date) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: zone)
        style = style.weekday(.wide).month(.wide).day()
        return date.formatted(style)
    }

    /// "Thu, Dec 3", where the wide form does not fit.
    func shortDay(_ date: Date) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: zone)
        style = style.weekday(.abbreviated).month(.abbreviated).day()
        return date.formatted(style)
    }

    /// The season and episode of an episode's slot, "S2 · E5"; nil for a movie.
    func episode(_ program: LiveTVProgram) -> String? {
        guard let season = program.seasonNumber, let episode = program.episodeNumber else { return nil }
        let key = EpisodeKey(season: season, episode: episode, locale: locale)
        if let code = Self.episodeCodes.withLock({ $0[key] }) { return code }
        let code = EpisodeLabel.code(season: season, episode: episode, style: .caption, locale: locale)
        Self.episodeCodes.withLock { codes in
            if codes.count >= 1000 { codes.removeAll() }
            codes[key] = code
        }
        return code
    }

    private struct EpisodeKey: Hashable {
        let season: Int
        let episode: Int
        let locale: Locale
    }

    /// A guide shows more episodes than the app's cache of strings keeps, and
    /// asks for their codes again with every cell that scrolls in.
    private static let episodeCodes = OSAllocatedUnfairLock(initialState: [EpisodeKey: String]())

    /// The line under a program's title: the episode's code and own title.
    func episodeLine(_ program: LiveTVProgram) -> String? { episodeLine(program, summary: nil) }

    /// The library's `summary` has the episode's title in the viewer's language.
    func episodeLine(_ program: LiveTVProgram, summary: LiveTVProgramSummary?) -> String? {
        let title = (summary?.seriesTitle != nil ? summary?.title?.liveTVNonblank : nil) ?? program.subtitle?.liveTVNonblank
        let parts = [episode(program), title].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") // i18n-ignore: punctuation between an episode code and its title
    }

    /// What a screen reader says for one block of the grid: the channel, the
    /// title, and its time.
    func accessibilityLabel(for block: LiveTVGuideBlock, channel: LiveTVChannel, isOnNow: Bool) -> String {
        let name = AppLanguage.isolated(channel.displayName)
        if block.shortProgramCount > 0 {
            let (start, end) = clockLabels(block.start, block.end, showZone: true)
            return AppLanguage.string(
                .tvGuideSpokenCellShortPrograms(
                    name, AppLanguage.string(.tvGuideShortPrograms(block.shortProgramCount), locale: locale),
                    start, end
                ),
                locale: locale
            )
        }
        let (start, end) = clockLabels(block.shownStart, block.shownEnd, showZone: true)
        guard let program = block.program else {
            return AppLanguage.string(.tvGuideSpokenCellNothingScheduled(name, start, end), locale: locale)
        }
        let title = block.isUnlisted
            ? AppLanguage.string(.tvGuideNoListings, locale: locale)
            : AppLanguage.isolated([
                program.title,
                program.programKind.map { AppLanguage.string($0.name, locale: locale) },
                program.mark(onNow: isOnNow).map { AppLanguage.string($0.name, locale: locale) },
                episodeLine(program),
            ].compactMap { $0 }.joined(separator: ", "))
        if isOnNow {
            return AppLanguage.string(.tvGuideSpokenCellOnNow(name, title, start, end), locale: locale)
        }
        return AppLanguage.string(.tvGuideSpokenCell(name, title, start, end), locale: locale)
    }
}

extension LiveTVGuideBlock {
    /// A program shorter than this is drawn with its short neighbours.
    static let shortProgram: TimeInterval = 5 * 60

    /// A local group retains its first program for playback. Its artwork,
    /// rating and library link do not describe the whole group.
    var detailProgram: LiveTVProgram? { shortProgramCount == 0 && hasListing ? program : nil }

    /// What a grid cell shows as its title; nil for time with no program.
    func gridTitle(locale: Locale) -> String? {
        if isUnlisted { return AppLanguage.string(.tvGuideNoListings, locale: locale) }
        if shortProgramCount > 0 {
            return AppLanguage.string(.tvGuideShortPrograms(shortProgramCount), locale: locale)
        }
        return program?.title
    }

    /// When the block runs, for a viewer: a program's own times, or the span
    /// of a run of short programs.
    var shownRange: (start: Date, end: Date) {
        shortProgramCount > 0 ? (start, end) : (shownStart, shownEnd)
    }
}

extension LiveTVProgramKind {
    var name: LocalizedStringResource {
        switch self {
        case .movie: .webTvKindMovie
        case .series: .webTvKindSeries
        case .sports: .webTvKindSports
        case .news: .webTvKindNews
        case .kids: .webTvKindKids
        case .music: .webTvKindMusic
        case .documentary: .webTvKindDocumentary
        case .shopping: .webTvKindShopping
        }
    }
}

extension LiveTVGuideColor {
    var name: LocalizedStringResource {
        switch self {
        case .type: .webTvGuideColorByType
        case .channel: .webTvGuideColorByChannel
        case .none: .webTvGuideColorByNone
        }
    }
}

/// A kind's color beside its name.
struct LiveTVKindLabel: View {
    let kind: LiveTVProgramKind

    #if os(tvOS)
    private let swatch: CGFloat = 18
    #else
    private let swatch: CGFloat = 10
    #endif

    var body: some View {
        HStack(spacing: swatch * 0.6) {
            RoundedRectangle(cornerRadius: swatch * 0.3, style: .continuous)
                .fill(kind.color.accent)
                .frame(width: swatch, height: swatch)
                .accessibilityHidden(true)
            Text(kind.name)
        }
    }
}

extension LiveTVMark {
    var name: LocalizedStringResource {
        switch self {
        case .live: .tvProgramLive
        case .premiere: .tvProgramPremiere
        case .new: .tvOnNowNew
        }
    }
}

/// Where a mark goes when it and the whole title do not fit on one line.
/// "Premiere" is two long words in some languages.
enum LiveTVMarkPlace {
    case below, shortensTitle, nowhere
}

extension View {
    /// Puts a program's mark after its title. Comes before the title's color,
    /// which the mark takes over.
    @ViewBuilder
    func marked(_ mark: LiveTVMark?, orElse place: LiveTVMarkPlace = .below) -> some View {
        if let mark {
            let badge = LiveTVMarkBadge(mark: mark)
            let line = HStack(alignment: .firstTextBaseline, spacing: 8) { self; badge }
            switch place {
            case .below:
                ViewThatFits(in: .horizontal) {
                    line
                    VStack(alignment: .leading, spacing: 4) { self; badge }
                }
            case .shortensTitle: line
            case .nowhere: ViewThatFits(in: .horizontal) { line; self }
            }
        } else {
            self
        }
    }
}

private struct LiveTVMarkBadge: View {
    let mark: LiveTVMark

    #if os(tvOS)
    private let font = Font.system(size: 18, weight: .bold)
    private let inset: CGFloat = 8
    #else
    private let font = Font.caption2.bold()
    private let inset: CGFloat = 5
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: inset, style: .continuous)
        Group {
            if mark == .live {
                word.foregroundStyle(.white).background(.red, in: shape)
            } else {
                // In the title's own color, which a focused card turns to black.
                word.overlay { shape.strokeBorder(.foreground.opacity(0.5)) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityLabel(Text(mark.name))
    }

    private var word: some View {
        Text(mark.name)
            .font(font)
            .textCase(.uppercase)
            .padding(.horizontal, inset)
            .padding(.vertical, 1)
            .fixedSize()
    }
}

extension LiveTVStore {
    /// The guide's format for the language on screen.
    func format(locale: Locale) -> LiveTVFormat {
        LiveTVFormat(zone: displayTimeZone, locale: locale)
    }

    /// What a channel without a picture waits for: nil when `phase` waits for
    /// no program, or the schedule here doesn't name the next one.
    func awaited(on channelId: String, in phase: LiveChannelSession.Phase, locale: Locale) -> LiveTVOnNowCard.UpNext? {
        guard phase.waitsForNextProgram, let next = nowAndNext(for: channelId).next,
              let title = next.gridTitle(locale: locale) else { return nil }
        return .init(start: next.shownRange.start, title: title)
    }
}

/// How far through its slot a program is at `now`, 0 to 1.
func liveTVProgress(start: Date, end: Date, now: Date) -> Double {
    let length = end.timeIntervalSince(start)
    guard length > 0 else { return 0 }
    return min(1, max(0, now.timeIntervalSince(start) / length))
}

/// Whole minutes left of a program, rounded up.
func liveTVMinutesLeft(until end: Date, at now: Date) -> Int {
    max(1, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
}

extension LiveTVStore.Filter {
    /// What a list says when the filter shows no channel.
    var emptyText: (icon: String, title: LocalizedStringResource, body: LocalizedStringResource) {
        switch self {
        case .all: ("tv", .tvGuideEmptyTitle, .tvGuideEmptyBody)
        case .favorites: ("star", .tvGuideEmptyFavoritesTitle, .tvGuideEmptyFavoritesHint)
        case .collection: ("square.stack.3d.up", .tvGuideEmptyCollectionTitle, .tvGuideEmptyCollectionBody)
        }
    }
}

extension LiveTVStore.ActionFailure {
    func message(locale: Locale) -> String {
        switch self {
        case .watch: AppLanguage.string(.tvPlayerUnreachableTitle, locale: locale)
        case .favorite: AppLanguage.string(.tvFavoriteSaveFailed, locale: locale)
        case .collection: AppLanguage.string(.tvCollectionsSaveFailed, locale: locale)
        case .undoHide(let name): AppLanguage.string(.tvCollectionsUndoFailed(name), locale: locale)
        }
    }
}

/// A clock for views that draw the now-line or a progress bar: the server's
/// time, refreshed twice a minute.
struct LiveTVNow<Content: View>: View {
    let store: LiveTVStore
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            content(store.serverNow)
        }
    }
}

/// A channel's number and name, as rows and banners show them.
struct LiveTVChannelLabel: View {
    let channel: LiveTVChannel
    var numberFont: Font = .caption.weight(.semibold)
    var nameFont: Font = .subheadline.weight(.semibold)
    var highlighted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let number = channel.number, !number.isEmpty {
                Text(verbatim: number)
                    .font(numberFont)
                    .foregroundStyle(highlighted ? Color.black.opacity(0.7) : Color.siloSecondaryText)
                    .lineLimit(1)
            }
            Text(verbatim: channel.name)
                .font(nameFont)
                .foregroundStyle(highlighted ? Color.black : Color.siloOnSurface)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: channel.displayName))
    }
}

/// A program picked in the guide, for its details.
struct LiveTVProgramSelection: Identifiable, Equatable {
    let channel: LiveTVChannel
    let block: LiveTVGuideBlock
    var id: String { block.id }
}

#if os(macOS)
/// AppKit's placeholder follows the system language. Align the prompt with
/// the search icon even when the selected app language runs the other way.
struct LiveTVSearchField: View {
    @Binding var text: String

    var body: some View {
        TextField(text: $text, prompt: Text(verbatim: "")) { Text(.searchTitle) }
            .textFieldStyle(.plain)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(.searchTitle)
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
#endif

#if !os(macOS)
/// What the program is, under its title in the player. The guide on a phone
/// has no room for New and Live.
struct LiveTVPlayerFacts: View {
    let program: LiveTVProgram
    let now: Date

    /// "Live" alone is the player's word for being at the live point.
    private var mark: LocalizedStringResource? {
        guard let mark = program.mark(at: now) else { return nil }
        return mark == .live ? .tvProgramLiveBroadcast : mark.name
    }

    var body: some View {
        if program.programKind != nil || mark != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { facts }
                VStack(alignment: .leading, spacing: 4) { facts }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.84))
        }
    }

    @ViewBuilder private var facts: some View {
        if let kind = program.programKind { LiveTVKindLabel(kind: kind) }
        if let mark {
            Text(mark)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }
}
#endif
