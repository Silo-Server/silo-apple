#if os(iOS)
import SwiftUI

/// Watch Companion beside the picture: the player's drawer, or a sheet in
/// portrait. The film keeps playing.
struct PhoneCompanionPanel: View {
    let companion: PlayerCompanionModel
    /// A Watch Party guest reads, and can't move the film.
    let canSeek: Bool
    let onPlay: (_ seconds: Double) -> Void
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar
            if !scrollsAll { scopeLine.padding(.horizontal, 18).padding(.top, 8) }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if scrollsAll { scopeLine.padding(.horizontal, 8).padding(.vertical, 6) }
                    content
                    if scrollsAll { footer.padding(.horizontal, -10) }
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(scrollIdentity)
            if !scrollsAll { footer }
        }
        .foregroundStyle(.white)
        // Reading takes more contrast than a list of tracks does.
        .background(Color.black.opacity(0.3).ignoresSafeArea())
        .recapWaits(companion.waits(locale))
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: companion.openRowId)
        .onChange(of: companion.openRowId) { _, row in
            // Text is not swapped while the viewer checks one of its lines.
            guard let kind = companion.section.recapKind else { return }
            companion.recap?.setReading(kind, row != nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.watchCompanionTitle))
    }

    /// The largest text sizes leave little room to read in, so only the tabs
    /// keep their place.
    private var scrollsAll: Bool { dynamicTypeSize.isAccessibilitySize }

    /// Which episodes, or up to where. The line keeps its place while what it
    /// names is on its way.
    @ViewBuilder
    private var scopeLine: some View {
        if let scope = companion.scope(locale) ?? (companion.isWaiting(locale) ? " " : nil) {
            Text(scope)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.62))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .accessibilityHidden(scope == " ")
                .accessibilityIdentifier("companion.scope")
        }
    }

    /// Another section or page starts at its top.
    private var scrollIdentity: String { "\(companion.section)-\(companion.earlier != nil)" }

    // MARK: Tabs

    private var topBar: some View {
        HStack(spacing: 8) {
            if companion.sections.count > 1 {
                tabs
            } else {
                Text(.watchCompanionTabsJustSaid)
                    .font(.headline)
                    .padding(.leading, 8)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(.white.opacity(0.12)))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.rowPageClose))
            .accessibilityIdentifier("companion.close")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.top, 8)
    }

    /// Long names and large text scroll, with the open section in view.
    private var tabs: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(companion.sections) { tab($0).id($0) }
                }
                .padding(3)
                .background(Capsule().fill(.white.opacity(0.1)))
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .clipShape(Capsule())
            .onAppear { scroller.scrollTo(companion.section, anchor: .center) }
            .onChange(of: companion.section) { _, section in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    scroller.scrollTo(section, anchor: .center)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.watchCompanionTabsLabel))
    }

    private func tab(_ section: PlayerCompanionModel.Section) -> some View {
        let isSelected = companion.section == section
        return Button { companion.select(section) } label: {
            Text(section.title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(isSelected ? .black : .white.opacity(0.85))
                .padding(.horizontal, 11)
                .frame(minHeight: 32)
                .background { if isSelected { Capsule().fill(.white) } }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("companion.tab.\(section.rawValue)")
    }

    // MARK: Sections

    @ViewBuilder
    private var content: some View {
        switch companion.section {
        case .justSaid:
            lines
        case .soFar:
            if let recap = companion.recap { soFar(recap) }
        case .previously:
            if let earlier = companion.earlier {
                earlierPages(earlier)
            } else if let recap = companion.recap {
                previously(recap)
            }
        }
    }

    @ViewBuilder
    private func soFar(_ recap: RecapModel) -> some View {
        if let upTo = recap.writesSoFarUpTo {
            Text(.watchCompanionSoFarWritingUpTo(CompanionText.time(upTo, locale))).waitSweep().statusLine().leavesAsTextArrives()
        } else if recap.newerSoFarFailed {
            Text(.watchCompanionStateFailed).statusLine().arrives()
        }
        rows(recap.sentences(.soFar), prefix: "so-far", showsSeason: false, canJump: canSeek)
        notice(recap, .soFar)
        PhoneTranslationRow(recap: recap, kind: .soFar).padding(.horizontal, 8)
    }

    @ViewBuilder
    private func previously(_ recap: RecapModel) -> some View {
        let lastSeason = recap.sections[.lastSeason]
        let showsLastSeason = lastSeason?.isOffered == true
        rows(recap.sentences(.previously), prefix: "previously", showsSeason: false)
        if recap.status(.previously) != .empty || !showsLastSeason {
            notice(recap, .previously)
        }
        PhoneTranslationRow(recap: recap, kind: .previously).padding(.horizontal, 8)
        if showsLastSeason {
            lastSeasonGroup(recap, lastSeason)
        }
        if recap.hasEarlierEpisodes {
            wideButton(.watchCompanionPreviouslyEarlierButton, symbol: "chevron.forward", id: "companion.earlier") {
                companion.showEarlier()
            }
        }
    }

    @ViewBuilder
    private func lastSeasonGroup(_ recap: RecapModel, _ section: WatchRecapSection?) -> some View {
        let isOpen = companion.isLastSeasonOpen
        Button { companion.toggleLastSeason() } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(CompanionText.lastSeasonTitle(section)).font(.subheadline.weight(.semibold))
                    if let meta = CompanionText.lastSeasonMeta(section, isOpen: isOpen) {
                        Text(meta).font(.caption).foregroundStyle(.white.opacity(0.62))
                    }
                }
                Spacer(minLength: 8)
                RowChevron(isOpen: isOpen)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        .accessibilityIdentifier("companion.last-season")
        if isOpen {
            rows(recap.sentences(.lastSeason), prefix: "last-season", showsSeason: true)
            notice(recap, .lastSeason)
            PhoneTranslationRow(recap: recap, kind: .lastSeason).padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private func earlierPages(_ earlier: PlayerCompanionModel.Earlier) -> some View {
        wideButton(.watchCompanionPreviouslyBackToRecap, symbol: "chevron.backward", leads: true, id: "companion.back") {
            companion.closeEarlier()
        }
        ForEach(earlier.episodes) { item in
            rows(
                item.sentences.map { WatchRecapSentence(text: $0.text, episode: item.episode, line: $0.line) },
                prefix: item.id, showsSeason: false
            )
        }
        if earlier.isLoading {
            // The next page follows on what is there.
            waiting(
                RecapNotice(title: .watchCompanionPreviouslyEarlierLoading, isWaiting: true),
                rows: earlier.episodes.isEmpty ? 3 : 0
            )
        } else if earlier.hasFailed {
            Text(.watchCompanionPreviouslyEarlierFailed).statusLine().arrives()
        } else if earlier.episodes.isEmpty {
            Text(.watchCompanionPreviouslyEarlierEmpty).statusLine().arrives()
        }
        if !earlier.isLoading, earlier.hasFailed || earlier.nextCursor != nil {
            wideButton(
                earlier.hasFailed ? .shellErrorViewTryAgain : .watchCompanionPreviouslyEarlierButton,
                symbol: "chevron.down", id: "companion.more"
            ) { companion.showMoreEarlier() }
        }
    }

    @ViewBuilder
    private var lines: some View {
        switch companion.justSaid {
        case .lines(let lines) where !lines.isEmpty:
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                if index > 0 { RowDivider().arrives(index) }
                if canSeek {
                    Button { onPlay(line.startSeconds - 1) } label: { lineLabel(line) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(.watchCompanionJustSaidReplayAria(
                            CompanionText.time(line.startSeconds, locale), line.text
                        )))
                        .accessibilityIdentifier("companion.line.\(index)")
                        .arrives(index)
                } else {
                    lineLabel(line).arrives(index)
                }
            }
        case .lines: message(.watchCompanionJustSaidEmpty)
        case .loading: waiting(RecapNotice(title: .watchCompanionJustSaidPreparing, isWaiting: true))
        case .noSubtitles: message(.watchCompanionJustSaidNoSubtitles)
        case .failed: message(.watchCompanionJustSaidFailed)
        }
    }

    private func lineLabel(_ line: WatchRecapLine) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(CompanionText.time(line.startSeconds, locale))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .monospacedDigit()
                Text(CompanionText.quote(line.text, locale))
                    .font(.subheadline)
            }
            Spacer(minLength: 0)
            if canSeek {
                Image(systemName: "play.fill")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
                    .accessibilityHidden(true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: Rows

    private func rows(
        _ sentences: [WatchRecapSentence], prefix: String, showsSeason: Bool, canJump: Bool = false
    ) -> some View {
        ForEach(Array(sentences.enumerated()), id: \.offset) { index, sentence in
            let id = "\(prefix)-\(index)"
            if index > 0, companion.openRowId != id, companion.openRowId != "\(prefix)-\(index - 1)" {
                RowDivider().arrives(index)
            }
            PhoneRecapRow(
                sentence: sentence, showsSeason: showsSeason, isOpen: companion.openRowId == id,
                onToggle: { companion.toggleRow(id) },
                onJump: canJump ? sentence.line.map { line in { onPlay(line.startSeconds) } } : nil
            )
            .accessibilityIdentifier("companion.row.\(id)")
            .arrives(index)
        }
    }

    @ViewBuilder
    private func notice(_ recap: RecapModel, _ kind: RecapModel.Kind) -> some View {
        if let notice = RecapNotice(recap.status(kind), kind: kind) {
            if notice.isWaiting {
                waiting(notice)
            } else {
                stated(notice) { recap.retry(kind) }
            }
        }
    }

    private func message(_ text: LocalizedStringResource) -> some View { stated(RecapNotice(title: text)) }

    private func stated(_ notice: RecapNotice, onRetry: @escaping () -> Void = {}) -> some View {
        PhoneRecapNotice(notice: notice, onRetry: onRetry)
            .padding(.horizontal, 14)
            .padding(.vertical, 28)
            .arrives()
    }

    private func waiting(_ notice: RecapNotice, rows: Int = 3) -> some View {
        RecapWaitRows(notice: notice, rows: rows, time: .above)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
    }

    private func wideButton(
        _ title: LocalizedStringResource, symbol: String, leads: Bool = false, id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if leads { Image(systemName: symbol).font(.footnote.weight(.semibold)) }
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if !leads { Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.6)) }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        let notes = footerNotes
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(notes, id: \.key) { Text($0) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.62))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
            .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5) }
            .padding(.horizontal, 18)
            .padding(.bottom, 14)
        }
    }

    private var footerNotes: [LocalizedStringResource] {
        switch companion.section {
        case .justSaid:
            guard case .lines(let lines) = companion.justSaid, !lines.isEmpty else { return [] }
            return [canSeek ? .watchCompanionJustSaidHint : .watchCompanionJustSaidGuestNote]
        case .soFar:
            return canSeek ? [.watchCompanionFooterPlain] : [.watchCompanionFooterPlain, .watchCompanionJustSaidGuestNote]
        case .previously:
            return [.watchCompanionFooterPlain]
        }
    }
}

/// One sentence of a recap. A tap shows the subtitle line it rests on.
private struct PhoneRecapRow: View {
    let sentence: WatchRecapSentence
    let showsSeason: Bool
    let isOpen: Bool
    let onToggle: () -> Void
    let onJump: (() -> Void)?

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if sentence.line != nil {
                Button(action: onToggle) { label }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
            } else {
                label.accessibilityElement(children: .combine)
            }
            if isOpen, let line = sentence.line {
                PhoneCitedLine(
                    line: line,
                    caption: CompanionText.citedLine(sentence, showsSeason: showsSeason, locale),
                    onJump: onJump
                )
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background {
            if isOpen { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.1)) }
        }
    }

    private var label: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let caption = CompanionText.rowLabel(sentence, showsSeason: showsSeason, locale) {
                        Text(caption).monospacedDigit()
                    }
                    if sentence.line == nil, sentence.episode != nil {
                        Text(verbatim: "·")
                        Text(.watchCompanionBulletEpisodeDescription)
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.62))
                Text(sentence.text)
                    .font(.subheadline)
                    .fadesToNewText(sentence.text)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if sentence.line != nil { RowChevron(isOpen: isOpen) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct RowChevron: View {
    let isOpen: Bool

    var body: some View {
        Image(systemName: isOpen ? "chevron.up" : "chevron.down")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white.opacity(0.6))
            .accessibilityHidden(true)
    }
}

private struct RowDivider: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.1)).frame(height: 0.5).padding(.horizontal, 8)
    }
}

private extension View {
    func statusLine() -> some View {
        font(.footnote.weight(.medium))
            .foregroundStyle(.white.opacity(0.72))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
    }
}
#endif
