#if os(iOS)
import SwiftUI

/// Catch Me Up on iPhone and iPad: the episodes so far as a timeline, each
/// opening in place, and Play at the foot.
struct PhoneCatchMeUpSheet: View {
    let model: CatchMeUpModel
    /// Runs the page's own Play once the sheet is gone.
    let onPlay: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The sentence whose subtitle line shows, by stop.
    @State private var chosen: Chosen?

    struct Chosen: Equatable {
        let stopId: String
        let index: Int
    }

    private var recap: RecapModel { model.recap }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if scrollsAll { heading.padding(.bottom, 20) }
                    timeline
                    if scrollsAll { footnote.padding(.top, 20) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .foregroundStyle(.white)
        .background(Color(white: 0.09).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.page)
        .recapWaits(model.waits(locale))
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: model.openStopId)
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: chosen)
        .onChange(of: chosen) { _, chosen in
            // The text stays while the viewer checks one of its lines.
            recap.setReading(.soFar, chosen?.stopId == CatchMeUpModel.currentId)
            recap.setReading(.previously, chosen != nil && chosen?.stopId != CatchMeUpModel.currentId)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.resume()
            case .background: model.suspend()
            default: break
            }
        }
        .onDisappear { model.close() }
    }

    /// The largest text sizes leave little room to read in, so only the
    /// buttons keep their place.
    private var scrollsAll: Bool { dynamicTypeSize.isAccessibilitySize }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(.watchCompanionCatchMeUpAction)
                .font(.title3.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            if let subtitle = CompanionText.subtitle(model, namesTitle: false, locale) {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
                    .monospacedDigit()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            if !scrollsAll { heading }
            Spacer(minLength: 0)
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(.white.opacity(0.12)))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.rowPageClose))
            .accessibilityIdentifier("catch-me-up.close")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.top, 22)
    }

    // MARK: Timeline

    @ViewBuilder
    private var timeline: some View {
        let stops = model.stops
        // Whatever says why the episodes are missing stands where they would.
        let previously = model.previouslyStatus.flatMap { RecapNotice($0, kind: .previously) }
        let lastSeason = stops.first { $0.kind == .lastSeason }
        let rest = stops.filter { $0.kind != .lastSeason }
        if let lastSeason { stop(lastSeason, isLast: rest.isEmpty && previously == nil) }
        if let previously {
            notice(previously, .previously)
                .padding(.leading, rest.isEmpty ? 0 : 26)
                .padding(.vertical, rest.isEmpty && !previously.isWaiting ? 48 : 12)
        }
        ForEach(Array(zip(rest, rest.dropFirst().map(Optional.some) + [nil]).enumerated()), id: \.element.0.id) { index, item in
            stop(item.0, isLast: item.1 == nil, nextIsOpen: item.1?.id == model.openStopId).arrives(index)
        }
        if stops.isEmpty, previously == nil, let empty = RecapNotice(recap.status(.soFar), kind: .soFar) {
            notice(empty, .soFar).padding(.vertical, empty.isWaiting ? 12 : 48)
        }
        ForEach(recap.translatedKinds, id: \.self) { kind in
            PhoneTranslationRow(recap: recap, kind: kind)
                .padding(.leading, 26)
                .padding(.top, 6)
        }
    }

    @ViewBuilder
    private func notice(_ notice: RecapNotice, _ kind: RecapModel.Kind) -> some View {
        if notice.isWaiting {
            RecapWaitRows(notice: notice, rows: kind == .soFar ? 2 : 3)
        } else {
            PhoneRecapNotice(notice: notice, alignment: model.stops.isEmpty ? .center : .leading) { recap.retry(kind) }
                .arrives()
        }
    }

    private func stop(_ stop: CatchMeUpStop, isLast: Bool, nextIsOpen: Bool = false) -> some View {
        let isOpen = model.openStopId == stop.id
        let isCurrent = stop.kind == .current
        let canOpen = stop.kind == .lastSeason || (stop.kind == .episode && !stop.sentences.isEmpty)
        return HStack(alignment: .top, spacing: 14) {
            TimelineMark(isFilled: isCurrent, isLast: isLast, isOpen: isOpen, nextIsOpen: nextIsOpen)
            VStack(alignment: .leading, spacing: 6) {
                if canOpen {
                    Button {
                        chosen = nil
                        model.openStop(isOpen ? nil : stop.id)
                    } label: {
                        summary(stop, isOpen: isOpen, canOpen: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("catch-me-up.stop.\(stop.id)")
                } else {
                    summary(stop, isOpen: false, canOpen: false)
                }
                if isCurrent || isOpen { read(stop) }
            }
            .padding(isOpen ? 10 : 0)
            .background {
                if isOpen { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.1)) }
            }
            .padding(.leading, isOpen ? -10 : 0)
            .padding(.bottom, 18)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ stop: CatchMeUpStop, isOpen: Bool, canOpen: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(CompanionText.heading(stop, in: model, locale))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                if stop.kind == .lastSeason {
                    if let meta = CompanionText.lastSeasonMeta(recap.sections[.lastSeason], isOpen: isOpen) {
                        Text(meta).font(.footnote).foregroundStyle(.white.opacity(0.65))
                    }
                } else if stop.kind == .episode, !isOpen, !stop.summary.isEmpty {
                    Text(stop.summary.joined(separator: " "))
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if canOpen {
                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// The longer read of a stop, or what it is waiting for.
    @ViewBuilder
    private func read(_ stop: CatchMeUpStop) -> some View {
        if stop.kind == .current, let upTo = recap.writesSoFarUpTo {
            Text(.watchCompanionSoFarWritingUpTo(CompanionText.time(upTo, locale)))
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.65))
                .waitSweep()
                .leavesAsTextArrives()
        } else if stop.kind == .current, recap.newerSoFarFailed {
            Text(.watchCompanionStateFailed)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.65))
                .arrives()
        }
        if !stop.sentences.isEmpty {
            PhoneRecapParagraph(
                sentences: stop.sentences,
                chosen: chosen?.stopId == stop.id ? chosen?.index : nil
            ) { index in
                let choice = Chosen(stopId: stop.id, index: index)
                chosen = chosen == choice ? nil : choice
            }
            .arrives()
            if let chosen, chosen.stopId == stop.id, stop.sentences.indices.contains(chosen.index),
               let line = stop.sentences[chosen.index].line {
                PhoneCitedLine(line: line, caption: CompanionText.citedLine(stop.sentences[chosen.index], in: stop, locale))
                    .padding(.top, 4)
                    .transition(.opacity)
            }
            if let translation = model.translationState(stop) {
                Group {
                    if translation == .failed {
                        Text(.watchCompanionTranslationFailed)
                    } else {
                        Text(.watchCompanionTranslationTranslating).waitSweep()
                    }
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.65))
            }
        } else if stop.kind != .episode {
            let kind: RecapModel.Kind = stop.kind == .current ? .soFar : .lastSeason
            if let notice = model.notice(kind) {
                self.notice(notice, kind)
            }
        }
    }

    // MARK: Footer

    private var footnote: some View {
        Text(.watchCompanionFooterPlain)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.6))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            PhonePrimaryPillButton(
                icon: "play.fill", title: AppLanguage.string(CompanionText.playTitle(model), locale: locale),
                action: onPlay, fullWidth: true
            )
            if !scrollsAll { footnote.multilineTextAlignment(.center) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).padding(.horizontal, 16)
        }
    }
}

/// A dot of the timeline and the line down to the next one.
private struct TimelineMark: View {
    let isFilled: Bool
    let isLast: Bool
    let isOpen: Bool
    let nextIsOpen: Bool

    /// Level with the heading, which an open stop's card moves down.
    private static func top(isOpen: Bool) -> CGFloat { isOpen ? 14 : 4 }

    var body: some View {
        let markTop = Self.top(isOpen: isOpen)
        Circle()
            .strokeBorder(.white.opacity(isFilled ? 1 : 0.6), lineWidth: 1.5)
            .background(Circle().fill(isFilled ? .white : .clear))
            .frame(width: 12, height: 12)
            .padding(.top, markTop)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(alignment: .top) {
                if !isLast {
                    Rectangle()
                        .fill(.white.opacity(0.28))
                        .frame(width: 1.5)
                        .padding(.top, markTop + 12)
                        // Down to the next dot, past this stop's own height.
                        .padding(.bottom, -Self.top(isOpen: nextIsOpen))
                }
            }
            .accessibilityHidden(true)
    }
}

/// A recap as a short read. A tap on a sentence shows its subtitle line.
///
/// The sentences are links inside one paragraph, since a row of buttons would
/// break it into boxes. Assistive input gets them as buttons.
private struct PhoneRecapParagraph: View {
    let sentences: [WatchRecapSentence]
    let chosen: Int?
    let onChoose: (Int) -> Void

    private static let scheme = "silo-recap"

    var body: some View {
        Text(paragraph)
            .font(.body)
            .lineSpacing(3)
            .tint(.white)
            .fadesToNewText(sentences.map(\.text).joined())
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == Self.scheme, let index = Int(url.lastPathComponent) else { return .systemAction }
                onChoose(index)
                return .handled
            })
            .accessibilityRepresentation {
                VStack {
                    ForEach(Array(sentences.enumerated()), id: \.offset) { index, sentence in
                        if sentence.line == nil {
                            Text(sentence.text)
                        } else {
                            Button(sentence.text) { onChoose(index) }
                                .accessibilityAddTraits(chosen == index ? .isSelected : [])
                                .accessibilityIdentifier("catch-me-up.sentence.\(index)")
                        }
                    }
                }
            }
    }

    private var paragraph: AttributedString {
        var text = AttributedString()
        for (index, sentence) in sentences.enumerated() {
            if index > 0 { text += AttributedString(" ") }
            var part = AttributedString(sentence.text)
            part.foregroundColor = .white
            if sentence.line != nil {
                part.link = URL(string: "\(Self.scheme)://sentence/\(index)")
                if chosen == index { part.backgroundColor = .white.opacity(0.22) }
            }
            text += part
        }
        return text
    }
}
#endif
