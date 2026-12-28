#if os(tvOS)
import SwiftUI

/// Catch Me Up on an Apple TV title page: what its menus offer and the panel
/// they open. The page keeps one of these.
@MainActor
@Observable
final class TVCatchMeUpPage {
    let offers = CatchMeUpOffers()
    fileprivate(set) var model: CatchMeUpModel?
    @ObservationIgnored private var play: (() -> Void)?
    @ObservationIgnored private var playsOnDismiss = false
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// The model being read before the panel shows.
    @ObservationIgnored private var pending: CatchMeUpModel?
    /// The title the page would play now.
    @ObservationIgnored fileprivate var title: CatchMeUpOffers.Title?

    /// `play` is the page's own Play for the title.
    func open(_ subject: CatchMeUpSubject, play: @escaping () -> Void) {
        guard model == nil else { return }
        cancelOpening()
        self.play = play
        playsOnDismiss = false
        let model = CatchMeUpModel(subject: subject)
        // The menu was built before the page learned the file.
        model.playSettled(on: title)
        pending = model
        opening = Task { [weak self] in
            // With stored text at hand, focus opens on it.
            await model.openAndSettle()
            guard !Task.isCancelled, let self else { return model.close() }
            pending = nil
            // It may have been turned off while nothing showed.
            if AICapabilities.shared.watchCompanion?.justSaid == false { model.turnOff() }
            self.model = model
        }
    }

    fileprivate func playSettled(on title: CatchMeUpOffers.Title?) {
        (model ?? pending)?.playSettled(on: title)
    }

    private func cancelOpening() {
        opening?.cancel()
        pending?.close()
        pending = nil
    }

    /// The page left the screen, or the app did. Nothing asks while nobody looks.
    fileprivate func suspend() {
        cancelOpening()
        model?.suspend()
    }

    fileprivate func resume() {
        model?.resume()
    }

    fileprivate func close(playing: Bool) {
        playsOnDismiss = playing
        model?.close()
        model = nil
    }

    fileprivate func dismissed() {
        let play = playsOnDismiss ? play : nil
        self.play = nil
        playsOnDismiss = false
        play?()
    }
}

extension View {
    /// Presents the panel, and reads whether More offers `title`.
    func tvCatchMeUp(_ page: TVCatchMeUpPage, title: CatchMeUpOffers.Title?) -> some View {
        modifier(TVCatchMeUpModifier(page: page, title: title))
    }
}

private struct TVCatchMeUpModifier: ViewModifier {
    let page: TVCatchMeUpPage
    let title: CatchMeUpOffers.Title?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .catchMeUpOffers(page.offers, panel: page.model, title: title)
            .onChange(of: title, initial: true) { _, title in
                page.title = title
                page.playSettled(on: title)
            }
            .tvFocusCover(item: page.model, onDismiss: { page.dismissed() }) { model in
                TVCatchMeUpPanel(
                    model: model, onPlay: { page.close(playing: true) }, onClose: { page.close(playing: false) }
                )
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: page.resume()
                case .background: page.suspend()
                default: break
                }
            }
            .onAppear { page.resume() }
            .onDisappear { page.suspend() }
    }
}

/// The season so far beside the title's Play button, in two focus sections.
/// Left from any stop goes to Play, and Right goes back to the stop the viewer
/// left. Back closes a subtitle line, then an episode, then the panel.
struct TVCatchMeUpPanel: View {
    let model: CatchMeUpModel
    let onPlay: () -> Void
    let onClose: () -> Void

    private enum Target: Hashable {
        case play
        case stop(String)
        /// What a stop's text goes on with, too long for one row.
        case part(String, Int)
        case sentence(Int)
        case retry(RecapModel.Kind)
        case translation
    }

    @FocusState private var focus: Target?
    /// Where Right goes: the last thing read in the column.
    @State private var lastRead: Target?
    /// The sentence whose subtitle line shows.
    @State private var chosen: Int?
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let size = CGSize(width: 1456, height: 680)
    private static let padding: CGFloat = 48
    private static let sideWidth: CGFloat = 350

    private var recap: RecapModel { model.recap }

    var body: some View {
        HStack(alignment: .top, spacing: 48) {
            side
            column
        }
        .foregroundStyle(.white)
        .padding(Self.padding)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.09, green: 0.094, blue: 0.11))
        )
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(.white.opacity(0.14), lineWidth: 1))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.62))
        .ignoresSafeArea()
        .recapWaits(model.waits(locale))
        .defaultFocus($focus, openingTarget)
        .task {
            await Task.yield()
            focus = openingTarget
        }
        .onChange(of: focus) { _, target in focusMoved(to: target) }
        .onExitCommand(perform: back)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.watchCompanionCatchMeUpAction))
    }

    // MARK: Focus

    /// The first episode, or Play while there is nothing to read.
    private var firstTarget: Target {
        guard model.hasText, let first = model.stops.first else { return .play }
        return .stop(first.id)
    }

    /// Focus on text whose translation is on its way would hold it back.
    private var openingTarget: Target {
        RecapModel.Kind.allCases.contains { recap.translationNote($0) == .translating } ? .play : firstTarget
    }

    private func focusMoved(to target: Target?) {
        if let target, target != .play { lastRead = target }
        // New text waits while the viewer is on the text it would replace.
        let stopId: String? = switch target {
        case .stop(let id), .part(let id, _): id
        case .sentence: model.openStopId
        case .play, .retry, .translation, nil: nil
        }
        model.setReading(stopId)
    }

    private func open(_ stop: CatchMeUpStop) {
        chosen = nil
        model.openStop(stop.id)
        // The stop is gone with the timeline. While its text is on the way
        // Play is the only control.
        lastRead = .sentence(0)
        moveFocus(to: stop.sentences.isEmpty ? .play : .sentence(0))
    }

    private func back() {
        if chosen != nil {
            chosen = nil
        } else if let id = model.openStopId {
            model.openStop(nil)
            lastRead = .stop(id)
            moveFocus(to: .stop(id))
        } else {
            onClose()
        }
    }

    /// The control that held focus was replaced. Its successor needs a turn to
    /// mount.
    private func moveFocus(to target: Target) {
        Task {
            await Task.yield()
            focus = target
        }
    }

    // MARK: Side

    private var side: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(.watchCompanionCatchMeUpAction)
                .font(.system(size: 48, weight: .bold))
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
            if let subtitle = CompanionText.subtitle(model, namesTitle: true, locale) {
                Text(subtitle)
                    .font(TVCompanionMetrics.body)
                    .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
                    .lineLimit(4)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(.white.opacity(0.78))
                    .monospacedDigit()
                    .padding(.top, 18)
            }
            Button(action: onPlay) {
                HStack(spacing: 14) {
                    Image(systemName: "play.fill").font(.system(size: 24))
                    Text(CompanionText.playTitle(model))
                        .font(.system(size: 26, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .padding(.horizontal, 14)
            }
            .buttonStyle(TVCompanionPillStyle(isSelected: true, height: 76))
            .focused($focus, equals: .play)
            .padding(.top, 32)
            .accessibilityIdentifier("catch-me-up.play")
            Spacer(minLength: 16)
            Text(.watchCompanionFooterPlain)
                .font(TVCompanionMetrics.footnote)
                .foregroundStyle(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: Self.sideWidth, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .focusSection()
        .defaultFocus($focus, .play, priority: .userInitiated)
    }

    // MARK: Column

    private var column: some View {
        ScrollViewReader { scroller in
            scrollingColumn
                .onChange(of: model.stops.map(\.id)) { _, _ in
                    // Episodes that arrive above push the stop the viewer is on
                    // out of view. Focus stays on it, so nothing else scrolls.
                    guard case .stop(let id) = focus else { return }
                    Task {
                        // The column has grown by then, and glides along.
                        try? await Task.sleep(for: .milliseconds(50))
                        guard focus == .stop(id) else { return }
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.34)) { scroller.scrollTo(id, anchor: .bottom) }
                    }
                }
        }
    }

    private var scrollingColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let stop = model.openStop {
                    read(stop)
                } else {
                    timeline
                }
            }
            .frame(maxWidth: .infinity, minHeight: Self.size.height - Self.padding * 2, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
        .id(model.openStopId)
        .focusSection()
        .defaultFocus($focus, lastRead ?? firstTarget, priority: .userInitiated)
    }

    @ViewBuilder
    private var timeline: some View {
        let stops = model.stops
        let previously = model.previouslyStatus.flatMap { RecapNotice($0, kind: .previously) }
        let lastSeason = stops.first { $0.kind == .lastSeason }
        let rest = stops.filter { $0.kind != .lastSeason }
        if let lastSeason { row(lastSeason, isLast: rest.isEmpty) }
        if let previously {
            notice(previously, .previously, alignment: stops.isEmpty ? .center : .leading)
                .padding(.leading, stops.isEmpty ? 0 : 68)
                .padding(.vertical, 16)
        }
        ForEach(Array(rest.enumerated()), id: \.element.id) { index, stop in
            row(stop, isLast: stop.id == rest.last?.id).arrives(index)
        }
        if stops.isEmpty, previously == nil, let empty = RecapNotice(recap.status(.soFar), kind: .soFar) {
            notice(empty, .soFar, alignment: .center)
        }
        // At most one of them is a button, and only that one takes focus.
        ForEach(recap.translatedKinds, id: \.self) { kind in
            TVTranslationRow(recap: recap, kind: kind)
                .focused($focus, equals: .translation)
                .padding(.leading, 44)
        }
    }

    private func row(_ stop: CatchMeUpStop, isLast: Bool) -> some View {
        let isCurrent = stop.kind == .current
        let canOpen = stop.kind == .lastSeason || !stop.sentences.isEmpty
        // Where the viewer stopped is one row, since opening it shows the same text.
        let parts = isCurrent ? [stop.summary.joined(separator: " ")].filter { !$0.isEmpty } : stop.summaryParts
        return HStack(alignment: .top, spacing: 26) {
            TVTimelineMark(isFilled: isCurrent, isLast: isLast)
            VStack(alignment: .leading, spacing: 12) {
                // Every stop takes focus, since focus is what scrolls to it.
                Button { if canOpen { open(stop) } } label: {
                    HStack(alignment: .top, spacing: 16) {
                        summary(stop, parts.first)
                        if canOpen {
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 20, weight: .semibold))
                                .opacity(0.8)
                                .padding(.top, 5)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                }
                .buttonStyle(TVRecapRowStyle())
                .focused($focus, equals: .stop(stop.id))
                .accessibilityIdentifier("catch-me-up.stop.\(stop.id)")
                ForEach(Array(parts.enumerated().dropFirst()), id: \.offset) { index, part in
                    Button { if canOpen { open(stop) } } label: {
                        text(part)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(TVRecapRowStyle())
                    .focused($focus, equals: .part(stop.id, index))
                    .padding(.top, -12)
                }
                if isCurrent, case .failed(canRetry: true) = recap.status(.soFar) {
                    retry(.soFar).padding(.leading, 24)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, 8)
    }

    private func text(_ part: String) -> some View {
        Text(part)
            .font(TVCompanionMetrics.body)
            .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .fadesToNewText(part)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ stop: CatchMeUpStop, _ part: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(CompanionText.heading(stop, in: model, locale))
                .font(.system(size: 24, weight: .semibold))
                .monospacedDigit()
                .opacity(0.72)
            if stop.kind == .current, let upTo = recap.writesSoFarUpTo {
                Text(.watchCompanionSoFarWritingUpTo(CompanionText.time(upTo, locale)))
                    .font(TVCompanionMetrics.footnote).waitSweep().leavesAsTextArrives()
            } else if stop.kind == .current, recap.newerSoFarFailed {
                Text(.watchCompanionStateFailed).font(TVCompanionMetrics.footnote).arrives()
            }
            if stop.kind == .lastSeason {
                if let meta = CompanionText.lastSeasonMeta(recap.sections[.lastSeason], isOpen: false) { Text(meta) }
            } else if let part {
                text(part).lineLimit(stop.kind == .current ? 6 : nil).arrives()
            } else if stop.kind == .current, let notice = model.notice(.soFar) {
                if notice.isWaiting {
                    RecapWaitRows(notice: notice, rows: 2).padding(.top, 4)
                } else {
                    TVRecapNotice(notice: notice, alignment: .leading).arrives()
                }
            }
        }
        .font(TVCompanionMetrics.body)
        .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The longer read of one stop, a row for each sentence.
    @ViewBuilder
    private func read(_ stop: CatchMeUpStop) -> some View {
        let kind: RecapModel.Kind = switch stop.kind {
        case .lastSeason: .lastSeason
        case .episode: .previously
        case .current: .soFar
        }
        Text(CompanionText.heading(stop, in: model, locale))
            .font(.system(size: 36, weight: .semibold))
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 16)
            .padding(.bottom, 24)
            .accessibilityAddTraits(.isHeader)
        ForEach(Array(stop.sentences.enumerated()), id: \.offset) { index, sentence in
            sentenceRow(sentence, index: index, in: stop).arrives(index)
        }
        if stop.sentences.isEmpty, let notice = RecapNotice(recap.status(kind), kind: kind) {
            self.notice(notice, kind, alignment: .leading).padding(.leading, 16)
        }
        if stop.kind == .episode {
            if let translation = model.translationState(stop) {
                Group {
                    if translation == .failed {
                        Text(.watchCompanionTranslationFailed)
                    } else {
                        Text(.watchCompanionTranslationTranslating).waitSweep()
                    }
                }
                .font(TVCompanionMetrics.footnote)
                .foregroundStyle(.white.opacity(0.68))
                .padding(.leading, 16)
                .padding(.top, 12)
            }
        } else {
            TVTranslationRow(recap: recap, kind: kind).focused($focus, equals: .translation)
        }
    }

    private func sentenceRow(_ sentence: WatchRecapSentence, index: Int, in stop: CatchMeUpStop) -> some View {
        let isOpen = chosen == index
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if sentence.line != nil { chosen = isOpen ? nil : index }
            } label: {
                HStack(alignment: .top, spacing: 20) {
                    Text(sentence.text)
                        .font(TVCompanionMetrics.body)
                        .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .fadesToNewText(sentence.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if sentence.line != nil {
                        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                            .font(.system(size: 20, weight: .semibold))
                            .opacity(0.8)
                            .padding(.top, 5)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
            .buttonStyle(TVRecapRowStyle())
            .focused($focus, equals: .sentence(index))
            .accessibilityIdentifier("catch-me-up.sentence.\(index)")
            if isOpen, let line = sentence.line {
                TVCitedLine(line: line, caption: CompanionText.citedLine(sentence, in: stop, locale))
                    .padding(.leading, 24)
                    .padding(.vertical, 14)
            }
        }
    }

    @ViewBuilder
    private func notice(
        _ notice: RecapNotice, _ kind: RecapModel.Kind, alignment: HorizontalAlignment
    ) -> some View {
        if notice.isWaiting {
            RecapWaitRows(notice: notice, rows: model.stops.isEmpty ? 3 : 2)
        } else {
            VStack(alignment: alignment, spacing: 20) {
                TVRecapNotice(notice: notice, alignment: alignment)
                if notice.canRetry { retry(kind) }
            }
            .arrives()
        }
    }

    private func retry(_ kind: RecapModel.Kind) -> some View {
        Button {
            // The button goes as the recap is asked for again.
            focus = .play
            recap.retry(kind)
        } label: { Text(.shellErrorViewTryAgain) }
            .buttonStyle(TVCompanionPillStyle(isSelected: true))
            .focused($focus, equals: .retry(kind))
            .accessibilityIdentifier("catch-me-up.retry")
    }
}

/// A dot of the timeline and the line down to the next one.
private struct TVTimelineMark: View {
    let isFilled: Bool
    let isLast: Bool

    private static let top: CGFloat = 20
    private static let size: CGFloat = 18

    var body: some View {
        Circle()
            .strokeBorder(.white.opacity(isFilled ? 1 : 0.6), lineWidth: 3)
            .background(Circle().fill(isFilled ? .white : .clear))
            .frame(width: Self.size, height: Self.size)
            .padding(.top, Self.top)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(alignment: .top) {
                if !isLast {
                    Rectangle()
                        .fill(.white.opacity(0.3))
                        .frame(width: 2)
                        .padding(.top, Self.top + Self.size)
                        // Down to the next dot, past the gap between stops.
                        .padding(.bottom, -(Self.top + 8))
                }
            }
            .accessibilityHidden(true)
    }
}
#endif
