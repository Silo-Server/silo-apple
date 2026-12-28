#if !os(macOS)
import SwiftUI

/// One text a Watch Companion screen shows, while it is on its way and after.
struct RecapWait: Equatable {
    let id: String
    /// The section the text belongs to, as VoiceOver names it.
    let title: String
    /// What is being done for it. Nil when nothing is on its way.
    var line: String?
    /// The first read usually answers at once, so its line holds back a moment.
    var isFirstRead = false
    var texts: [String] = []
    /// Why there is no text, or no newer one.
    var notice: String?
    /// The text came, but the viewer is still on the one it replaces.
    var isHeldBack = false

    /// What came of the wait: the first sentence, or why there is none.
    var outcome: String? { notice ?? texts.first.map { "\(title)\n\($0)" } }
}

/// What VoiceOver was told of the waits on screen. It hears each one begin,
/// and then what came of it.
struct RecapWaitNews {
    private var told: [String: String] = [:]

    mutating func began(_ waits: [RecapWait]) -> [String] {
        waits.compactMap { wait in
            guard let line = wait.line, told.updateValue(line, forKey: wait.id) != line else { return nil }
            return line
        }
    }

    /// A text no longer on screen is forgotten: nobody waits for it. What two
    /// waits came to alike is said once.
    mutating func ended(_ waits: [RecapWait]) -> [String] {
        let over = waits.filter { $0.line == nil && !$0.isHeldBack && told[$0.id] != nil }
        let waiting = Set(waits.filter { $0.line != nil || $0.isHeldBack }.map(\.id))
        told = told.filter { waiting.contains($0.key) }
        return over.compactMap(\.outcome).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    @MainActor
    static func announce(_ text: String) {
        var text = AttributedString(text)
        // A panel that opens takes VoiceOver's focus meanwhile.
        text.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(text).post()
    }

    @MainActor
    static func announce(_ text: LocalizedStringResource) { announce(AppLanguage.string(text)) }
}

extension RecapModel {
    /// `status` stands in for the recap's own where a screen knows more.
    func wait(for kind: Kind, status: Status? = nil, _ locale: Locale) -> RecapWait {
        func string(_ key: LocalizedStringResource) -> String { AppLanguage.string(key, locale: locale) }
        let status = status ?? self.status(kind)
        let title: LocalizedStringResource = switch kind {
        case .soFar: .watchCompanionTabsSoFar
        case .previously: .watchCompanionTabsPreviously
        case .lastSeason: .watchCompanionLastSeasonTitle
        }
        var wait = RecapWait(id: "\(kind)", title: string(title), texts: sentences(kind).map(\.text))
        wait.isHeldBack = holdsBackText(kind)
        if let notice = RecapNotice(status, kind: kind) {
            if notice.isWaiting {
                wait.line = string(notice.title)
                wait.isFirstRead = status == .loading
            } else {
                wait.notice = string(notice.title)
            }
        } else if kind == .soFar, let upTo = writesSoFarUpTo {
            wait.line = string(.watchCompanionSoFarWritingUpTo(CompanionText.time(upTo, locale)))
        } else if translationNote(kind) == .translating {
            wait.line = string(.watchCompanionTranslationTranslating)
        } else if kind == .soFar, newerSoFarFailed {
            wait.notice = string(.watchCompanionStateFailed)
        } else if translationNote(kind) == .failed {
            wait.notice = string(.watchCompanionTranslationFailed)
        }
        return wait
    }
}

extension CatchMeUpModel {
    func waits(_ locale: Locale) -> [RecapWait] {
        var waits: [RecapWait] = []
        if !subject.isMovie { waits.append(recap.wait(for: .previously, status: previouslyStatus ?? .ready, locale)) }
        if recap.wanted.contains(.soFar) { waits.append(recap.wait(for: .soFar, locale)) }
        if recap.wanted.contains(.lastSeason) { waits.append(recap.wait(for: .lastSeason, locale)) }
        if let stop = openStop, stop.kind == .episode {
            var wait = RecapWait(
                id: stop.id, title: CompanionText.heading(stop, in: self, locale), texts: stop.sentences.map(\.text),
                isHeldBack: holdsBackText(stop)
            )
            switch translationState(stop) {
            case nil: break
            case .failed: wait.notice = AppLanguage.string(.watchCompanionTranslationFailed, locale: locale)
            default: wait.line = AppLanguage.string(.watchCompanionTranslationTranslating, locale: locale)
            }
            waits.append(wait)
        }
        return waits
    }
}

extension PlayerCompanionModel {
    func isWaiting(_ locale: Locale) -> Bool { waits(locale).contains { $0.line != nil } }

    func waits(_ locale: Locale) -> [RecapWait] {
        func string(_ key: LocalizedStringResource) -> String { AppLanguage.string(key, locale: locale) }
        switch section {
        case .soFar:
            return recap.map { [$0.wait(for: .soFar, locale)] } ?? []
        case .previously:
            if let earlier {
                var wait = RecapWait(
                    id: "earlier", title: string(.watchCompanionPreviouslyEarlierButton),
                    texts: earlier.episodes.dropFirst(earlier.newest).flatMap(\.sentences).map(\.text)
                )
                if earlier.isLoading {
                    wait.line = string(.watchCompanionPreviouslyEarlierLoading)
                    wait.isFirstRead = true
                } else if earlier.hasFailed {
                    wait.notice = string(.watchCompanionPreviouslyEarlierFailed)
                } else if earlier.newest == earlier.episodes.count {
                    wait.notice = string(.watchCompanionPreviouslyEarlierEmpty)
                }
                return [wait]
            }
            guard let recap else { return [] }
            return [recap.wait(for: .previously, locale)] + (isLastSeasonOpen ? [recap.wait(for: .lastSeason, locale)] : [])
        case .justSaid:
            var wait = RecapWait(id: "just-said", title: string(section.title))
            switch justSaid {
            case .loading:
                wait.line = string(.watchCompanionJustSaidPreparing)
                wait.isFirstRead = true
            case .lines(let lines):
                wait.texts = lines.map(\.text)
                if lines.isEmpty { wait.notice = string(.watchCompanionJustSaidEmpty) }
            case .noSubtitles: wait.notice = string(.watchCompanionJustSaidNoSubtitles)
            case .failed: wait.notice = string(.watchCompanionJustSaidFailed)
            }
            return [wait]
        }
    }
}

// MARK: - Arrival

/// How a text comes on screen. It goes at once: a section the viewer closes
/// doesn't linger over what moves up.
enum RecapArrival {
    /// Nobody saw a wait for it, so it is simply there.
    case none
    /// Reduce Motion: it takes the place of the wait in a cross-fade.
    case fades
    /// Its rows rise in one after another.
    case rises

    func transition(_ index: Int) -> AnyTransition {
        // The wait's line has all but gone when the first row shows in its place.
        let delay = 0.12 + 0.05 * Double(min(index, 5))
        return switch self {
        case .none: .identity
        case .fades:
            .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.3).delay(0.12)), removal: .identity)
        case .rises:
            .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 10)).animation(.smooth(duration: 0.42).delay(delay)),
                removal: .identity
            )
        }
    }

    fileprivate static let leaves = AnyTransition.opacity.animation(.easeOut(duration: 0.18))
}

extension EnvironmentValues {
    /// Anything but `none` means that the wait shows.
    @Entry var recapArrival = RecapArrival.none
}

extension View {
    /// Shows `waits` and lets their texts arrive. Goes around everything that
    /// moves when one comes.
    func recapWaits(_ waits: [RecapWait]) -> some View { modifier(RecapWaits(waits: waits)) }

    /// A row of a text that can arrive, `index` places below the first.
    func arrives(_ index: Int = 0) -> some View { modifier(Arriving(index: index)) }

    /// What says that a text is on its way: it fades out as the text comes.
    /// SwiftUI keeps the transition a view came with, so this one can't depend
    /// on whether the wait shows, which is decided later.
    func leavesAsTextArrives() -> some View {
        transition(.asymmetric(insertion: .identity, removal: RecapArrival.leaves))
    }

    /// Fades to its new text. The row itself stays, and focus with it.
    func fadesToNewText(_ text: String) -> some View {
        contentTransition(.opacity).animation(.easeInOut(duration: 0.25), value: text)
    }

    /// A band crosses a line of status while something is on its way.
    func waitSweep() -> some View { modifier(WaitSweep()) }
}

private struct Arriving: ViewModifier {
    let index: Int
    @Environment(\.recapArrival) private var arrival

    func body(content: Content) -> some View { content.transition(arrival.transition(index)) }
}

private struct RecapWaits: ViewModifier {
    let waits: [RecapWait]

    /// The viewer saw a wait. A moment after the last one ended it no longer
    /// counts, so what they open next is simply there.
    @State private var showsWait = false
    @State private var news = RecapWaitNews()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.recapArrival, showsWait ? (reduceMotion ? .fades : .rises) : .none)
            .animation(showsWait && !reduceMotion ? .snappy(duration: 0.34) : nil, value: waits)
            .onChange(of: waits) { _, waits in news.ended(waits).forEach { RecapWaitNews.announce($0) } }
            .task(id: waits.filter { $0.line != nil }.map { [$0.id, $0.line, $0.isFirstRead ? "" : nil] }) {
                let waiting = waits.filter { $0.line != nil }
                guard !waiting.isEmpty else {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { showsWait = false }
                    return
                }
                if !showsWait, waiting.allSatisfy(\.isFirstRead) {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                }
                showsWait = true
                news.began(waiting).forEach { RecapWaitNews.announce($0) }
            }
    }
}

// MARK: - The wait

/// A text on its way: what is being done for it, over rows that hold its place.
struct RecapWaitRows: View {
    /// Where a row says the time of its line, as the text's own rows do.
    enum Time { case none, above, beside(width: CGFloat) }

    let notice: RecapNotice
    var rows = 3
    var time = Time.none

    @Environment(\.recapArrival) private var arrival

    /// How far the bars of each row reach, uneven as sentences are.
    private static let bars: [[CGFloat]] = [[1, 0.6], [0.92, 0.8], [1, 0.4]]

    #if os(tvOS)
    private static let titleFont = Font.system(size: 26, weight: .semibold)
    private static let helpFont = TVCompanionMetrics.body
    private static let textFont = TVCompanionMetrics.body
    private static let timeFont = TVCompanionMetrics.label
    private static let rowSpacing: CGFloat = 26
    private static let barSpacing: CGFloat = 6
    #else
    private static let titleFont = Font.subheadline.weight(.semibold)
    private static let helpFont = Font.footnote
    private static let textFont = Font.subheadline
    private static let timeFont = Font.caption
    private static let rowSpacing: CGFloat = 16
    private static let barSpacing: CGFloat = 3
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title).font(Self.titleFont).waitSweep()
                // Taken over from another wait that ended, it comes once the rows
                // have made room.
                if let help = notice.help { Text(help).font(Self.helpFont).opacity(0.66).arrives(5) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            ForEach(0..<rows, id: \.self) { index in
                row(Self.bars[index % Self.bars.count]).modifier(WaitPulse(delay: 0.18 * Double(index)))
            }
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(arrival == .none ? 0 : 1)
        .animation(.easeOut(duration: 0.24), value: arrival == .none)
        .leavesAsTextArrives()
    }

    @ViewBuilder
    private func row(_ widths: [CGFloat]) -> some View {
        switch time {
        case .none: bars(widths)
        case .above:
            VStack(alignment: .leading, spacing: Self.barSpacing) {
                WaitBar(font: Self.timeFont, width: 0.2)
                bars(widths)
            }
        case .beside(let width):
            HStack(alignment: .top, spacing: 0) {
                WaitBar(font: Self.timeFont, width: 0.6).frame(width: width)
                bars(widths)
            }
        }
    }

    private func bars(_ widths: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: Self.barSpacing) {
            ForEach(widths, id: \.self) { WaitBar(font: Self.textFont, width: $0) }
        }
    }
}

/// Stands for a line of text, as tall as one at any text size and in the
/// color of the text around it.
private struct WaitBar: View {
    let font: Font
    let width: CGFloat

    var body: some View {
        Text(verbatim: "Ag")
            .font(font)
            .hidden()
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { proxy in
                    Capsule()
                        .opacity(0.18)
                        .frame(width: proxy.size.width * width, height: proxy.size.height * 0.58)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
    }
}

private struct WaitPulse: ViewModifier {
    let delay: Double
    @State private var isDim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever().delay(delay)) {
                $0.opacity(isDim ? 0.4 : 1)
            }
            .onChange(of: reduceMotion, initial: true) { _, reduceMotion in isDim = !reduceMotion }
    }
}

private struct WaitSweep: ViewModifier {
    @State private var isAcross = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .mask {
                if reduceMotion {
                    Rectangle().padding(-8)
                } else {
                    band.padding(-8)
                }
            }
            .onAppear { isAcross = true }
    }

    private var band: some View {
        let isBefore = isAcross == (layoutDirection == .rightToLeft)
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0.36), .init(color: .black.opacity(0.35), location: 0.5),
                .init(color: .black, location: 0.64),
            ],
            startPoint: UnitPoint(x: isBefore ? -2 : 1, y: 0.4), endPoint: UnitPoint(x: isBefore ? 0 : 3, y: 0.6)
        )
        .animation(.linear(duration: 1.8).repeatForever(autoreverses: false), value: isAcross)
    }
}
#endif
