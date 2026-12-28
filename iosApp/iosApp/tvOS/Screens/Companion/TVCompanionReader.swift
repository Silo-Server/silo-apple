#if os(tvOS)
import SwiftUI

/// Watch Companion over the Apple TV player, above the timeline.
///
/// A native focus graph (docs/tvos-focus.md): the section pills are one focus
/// section and the rows below them another. Focus opens on the section that
/// shows and goes on into its text when that comes without a wait. Text that
/// comes later never moves it. Moving along the pills loads nothing. Select
/// does.
struct TVCompanionReader: View {
    let viewModel: PlayerViewModel
    let companion: PlayerCompanionModel

    /// The rows focus can be sent to.
    fileprivate enum Row: Hashable { case text(String), line(Int), lastSeason, earlier, back, more }

    @FocusState private var focusedPill: PlayerCompanionModel.Section?
    @FocusState private var focusedRow: Row?
    @Environment(\.locale) private var locale

    private static let size = CGSize(width: 1040, height: 676)
    private static let rowsHeight: CGFloat = 498

    private var canSeek: Bool { viewModel.canRequestSeek }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: .infinity, minHeight: Self.rowsHeight, alignment: contentAlignment)
            }
            .frame(height: Self.rowsHeight)
            .focusSection()
            .id("\(companion.section)-\(companion.earlier != nil)")
            footer
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        // Reading takes more contrast than a list of tracks does.
        .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.black.opacity(0.5)))
        .tvPlayerGlassPanel(isDialog: false)
        .recapWaits(companion.waits(locale))
        .modifier(HUDPaneEntry { focusedPill = companion.section })
        .task(id: companion.opening) {
            if await companion.textComesAtOnce(), let row = entryRow { focusedRow = row }
        }
        // Only watches: the focus engine does the moving.
        .onMoveCommand { _ in companion.viewerPressedKey() }
        .onChange(of: focusedPill) { _, pill in
            // A swipe moves focus without a move command.
            if pill != companion.section { companion.viewerPressedKey() }
            noteReading()
        }
        .onChange(of: focusedRow) { _, _ in noteReading() }
        .onChange(of: companion.openRowId) { _, _ in noteReading() }
        .onChange(of: companion.earlier != nil) { _, isPaging in
            // The button that turned the page is gone with it.
            Task {
                await Task.yield()
                focusedRow = isPaging ? .back : .earlier
            }
        }
        .onChange(of: companion.earlier?.isLoading) { _, isLoading in
            // The button that asked for the last page goes with it. The page
            // starts where the viewer left off.
            guard isLoading == false, focusedRow == .more, let earlier = companion.earlier,
                  earlier.nextCursor == nil, !earlier.hasFailed else { return }
            let first = earlier.episodes.dropFirst(earlier.newest).first
            Task {
                await Task.yield()
                focusedRow = first.map { .text("\($0.id)-0") } ?? .back
            }
        }
        .onChange(of: companion.isOpen) { _, isOpen in
            if !isOpen { viewModel.closeHUD() }
        }
        .onExitCommand(perform: back)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.watchCompanionTitle))
    }

    /// Text is not swapped under the viewer's focus. Last season's rows are
    /// listed below Previously on's, and their text waits only for themselves.
    private func noteReading() {
        guard let kind = companion.section.recapKind else { return }
        companion.recap?.setReading(kind, focusedPill == nil)
        guard kind == .previously else { return }
        let isOnLastSeason = if case .text(let id) = focusedRow {
            id.hasPrefix(PlayerCompanionModel.lastSeasonRow)
        } else {
            companion.openRowKind == .lastSeason
        }
        companion.recap?.setReading(.lastSeason, isOnLastSeason)
    }

    /// Where the text starts, or the newest line, which is the one the viewer
    /// missed. A guest's lines take no focus.
    private var entryRow: Row? {
        switch companion.section {
        case .justSaid:
            guard canSeek, case .lines(let lines) = companion.justSaid, !lines.isEmpty else { return nil }
            return .line(lines.count - 1)
        case .soFar:
            return .text("so-far-0")
        case .previously:
            if companion.earlier != nil { return .back }
            return companion.recap?.sentences(.previously).isEmpty == false ? .text("previously-0") : .lastSeason
        }
    }

    /// Back closes the subtitle line, then the older page, then the panel.
    private func back() {
        if let row = companion.openRowId {
            companion.toggleRow(row)
        } else if companion.earlier != nil {
            companion.closeEarlier()
        } else {
            viewModel.closeHUD()
        }
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(companion.sections) { section in
                    Button { companion.select(section) } label: { Text(section.title) }
                        .buttonStyle(TVCompanionPillStyle(isSelected: companion.section == section))
                        .focused($focusedPill, equals: section)
                        .accessibilityAddTraits(companion.section == section ? .isSelected : [])
                        .accessibilityIdentifier("companion.tab.\(section.rawValue)")
                }
            }
            // The range wraps before a tab's name is cut.
            .layoutPriority(1)
            .focusSection()
            .defaultFocus($focusedPill, companion.section, priority: .userInitiated)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(.watchCompanionTabsLabel))
            Spacer(minLength: 16)
            if let scope = companion.scope(locale) {
                Text(scope)
                    .font(TVCompanionMetrics.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .padding(.trailing, 8)
                    .contentTransition(.opacity)
            }
        }
        .frame(height: 56)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(.white.opacity(0.14)).frame(height: 1)
            Text(footnote)
                .font(TVCompanionMetrics.footnote)
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .frame(maxHeight: .infinity)
        }
    }

    private var footnote: String {
        func string(_ key: LocalizedStringResource) -> String { AppLanguage.string(key, locale: locale) }
        switch companion.section {
        case .justSaid:
            guard case .lines(let lines) = companion.justSaid, !lines.isEmpty else { return "" }
            return string(canSeek ? .watchCompanionJustSaidHint : .watchCompanionJustSaidGuestNote)
        case .soFar where !canSeek:
            return "\(string(.watchCompanionFooterPlain)) \(string(.watchCompanionJustSaidGuestNote))"
        case .previously, .soFar:
            let kinds: [RecapModel.Kind] = companion.section == .soFar ? [.soFar] : [.previously, .lastSeason]
            let hasText = companion.earlier != nil || kinds.contains { companion.recap?.sentences($0).isEmpty == false }
            return string(hasText ? .watchCompanionFooterCheckLine : .watchCompanionFooterPlain)
        }
    }

    // MARK: Rows

    /// A notice, or a few short lines, sit in the middle of the panel. A text
    /// on its way starts where the text will.
    private var contentAlignment: Alignment {
        if companion.section != .justSaid, companion.isWaiting(locale) { return .topLeading }
        return switch companion.section {
        case .justSaid: .leading
        case .soFar: companion.recap?.status(.soFar) == .ready ? .topLeading : .leading
        case .previously:
            companion.recap?.status(.previously) == .ready || companion.earlier != nil
                || companion.recap?.sections[.lastSeason]?.isOffered == true ? .topLeading : .leading
        }
    }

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
        TVTranslationRow(recap: recap, kind: .soFar)
    }

    @ViewBuilder
    private func previously(_ recap: RecapModel) -> some View {
        let lastSeason = recap.sections[.lastSeason]
        let showsLastSeason = lastSeason?.isOffered == true
        rows(recap.sentences(.previously), prefix: "previously", showsSeason: false)
        if recap.status(.previously) != .empty || !showsLastSeason {
            notice(recap, .previously)
        }
        TVTranslationRow(recap: recap, kind: .previously)
        if showsLastSeason {
            wideRow(id: "companion.last-season") { companion.toggleLastSeason() } label: {
                Text(CompanionText.lastSeasonTitle(lastSeason)).fontWeight(.semibold)
                Spacer(minLength: 16)
                if let meta = CompanionText.lastSeasonMeta(lastSeason, isOpen: companion.isLastSeasonOpen) {
                    Text(meta).font(TVCompanionMetrics.footnote).opacity(0.68)
                }
                Image(systemName: companion.isLastSeasonOpen ? "chevron.up" : "chevron.down")
                    .font(.system(size: 20, weight: .semibold)).opacity(0.68)
            }
            .focused($focusedRow, equals: .lastSeason)
            if companion.isLastSeasonOpen {
                rows(recap.sentences(.lastSeason), prefix: PlayerCompanionModel.lastSeasonRow, showsSeason: true)
                notice(recap, .lastSeason)
                TVTranslationRow(recap: recap, kind: .lastSeason)
            }
        }
        if recap.hasEarlierEpisodes {
            wideRow(id: "companion.earlier") { companion.showEarlier() } label: {
                Text(.watchCompanionPreviouslyEarlierButton).fontWeight(.semibold)
                Spacer(minLength: 16)
                Image(systemName: "chevron.forward").font(.system(size: 20, weight: .semibold)).opacity(0.68)
            }
            .focused($focusedRow, equals: .earlier)
        }
    }

    @ViewBuilder
    private func earlierPages(_ earlier: PlayerCompanionModel.Earlier) -> some View {
        wideRow(id: "companion.back") { companion.closeEarlier() } label: {
            Image(systemName: "chevron.backward").font(.system(size: 20, weight: .semibold))
            Text(.watchCompanionPreviouslyBackToRecap).fontWeight(.semibold)
            Spacer(minLength: 0)
        }
        .focused($focusedRow, equals: .back)
        ForEach(earlier.episodes) { item in
            rows(
                item.sentences.map { WatchRecapSentence(text: $0.text, episode: item.episode, line: $0.line) },
                prefix: item.id, showsSeason: false
            )
        }
        if earlier.episodes.isEmpty {
            if earlier.isLoading {
                waiting(RecapNotice(title: .watchCompanionPreviouslyEarlierLoading, isWaiting: true))
            } else if !earlier.hasFailed {
                Text(.watchCompanionPreviouslyEarlierEmpty).statusLine().arrives()
            }
        }
        if earlier.hasFailed { Text(.watchCompanionPreviouslyEarlierFailed).statusLine().arrives() }
        // Stays while the next page loads: it holds the viewer's focus.
        if earlier.nextCursor != nil || earlier.hasFailed {
            wideRow(id: "companion.more") {
                // Without a page to follow on, the button goes as it is read again.
                if earlier.nextCursor == nil { focusedRow = .back }
                companion.showMoreEarlier()
            } label: {
                if earlier.isLoading {
                    Text(.watchCompanionPreviouslyEarlierLoading).fontWeight(.semibold).waitSweep()
                } else {
                    Text(earlier.hasFailed ? .shellErrorViewTryAgain : .watchCompanionPreviouslyEarlierButton)
                        .fontWeight(.semibold)
                }
                Spacer(minLength: 0)
            }
            .focused($focusedRow, equals: .more)
        }
    }

    @ViewBuilder
    private var lines: some View {
        switch companion.justSaid {
        case .lines(let lines) where !lines.isEmpty:
            VStack(spacing: 8) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    if canSeek {
                        Button { viewModel.playFromCompanion(at: line.startSeconds - 1) } label: { lineLabel(line) }
                            .buttonStyle(TVRecapRowStyle())
                            .focused($focusedRow, equals: .line(index))
                            .accessibilityLabel(Text(.watchCompanionJustSaidReplayAria(
                                CompanionText.time(line.startSeconds, locale), line.text
                            )))
                            .accessibilityIdentifier("companion.line.\(index)")
                            .arrives(index)
                    } else {
                        // A guest only reads, and three lines need no scrolling.
                        lineLabel(line).arrives(index)
                    }
                }
            }
        case .lines: message(.watchCompanionJustSaidEmpty)
        case .loading: waiting(RecapNotice(title: .watchCompanionJustSaidPreparing, isWaiting: true))
        case .noSubtitles: message(.watchCompanionJustSaidNoSubtitles)
        case .failed: message(.watchCompanionJustSaidFailed)
        }
    }

    private func lineLabel(_ line: WatchRecapLine) -> some View {
        HStack(alignment: .center, spacing: 0) {
            Text(CompanionText.time(line.startSeconds, locale))
                .font(TVCompanionMetrics.label)
                .monospacedDigit()
                .opacity(0.68)
                .frame(width: 124, alignment: .leading)
            Text(CompanionText.quote(line.text, locale))
                .font(TVCompanionMetrics.body)
                .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if canSeek {
                Image(systemName: "play.fill").font(.system(size: 20)).padding(.leading, 20)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .frame(minHeight: 96)
    }

    private func rows(
        _ sentences: [WatchRecapSentence], prefix: String, showsSeason: Bool, canJump: Bool = false
    ) -> some View {
        ForEach(Array(sentences.enumerated()), id: \.offset) { index, sentence in
            let id = "\(prefix)-\(index)"
            TVCompanionRow(
                sentence: sentence, showsSeason: showsSeason, isOpen: companion.openRowId == id,
                focusedRow: $focusedRow, row: .text(id),
                onToggle: { companion.toggleRow(id) },
                onJump: canJump ? sentence.line.map { line in { viewModel.playFromCompanion(at: line.startSeconds) } } : nil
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
                VStack(spacing: 20) {
                    TVRecapNotice(notice: notice)
                    if notice.canRetry {
                        Button {
                            // The button goes as the recap is asked for again.
                            focusedPill = companion.section
                            recap.retry(kind)
                        } label: { Text(.shellErrorViewTryAgain) }
                            .buttonStyle(TVCompanionPillStyle(isSelected: true))
                            .accessibilityIdentifier("companion.retry")
                    }
                }
                .padding(.vertical, 24)
                .arrives()
            }
        }
    }

    private func message(_ text: LocalizedStringResource) -> some View {
        TVRecapNotice(notice: RecapNotice(title: text)).arrives()
    }

    private func waiting(_ notice: RecapNotice) -> some View {
        RecapWaitRows(notice: notice, time: .beside(width: 148))
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
    }

    private func wideRow(
        id: String, action: @escaping () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12, content: label)
                .font(TVCompanionMetrics.body)
                .padding(.horizontal, 16)
                .frame(minHeight: 66)
        }
        .buttonStyle(TVRecapRowStyle(fill: .white.opacity(0.06)))
        .padding(.vertical, 6)
        .accessibilityIdentifier(id)
    }
}

/// One sentence of a recap, focused as a whole. Select shows the subtitle line
/// it rests on, inside the row. So far adds the way to that moment below it.
private struct TVCompanionRow: View {
    let sentence: WatchRecapSentence
    let showsSeason: Bool
    let isOpen: Bool
    let focusedRow: FocusState<TVCompanionReader.Row?>.Binding
    let row: TVCompanionReader.Row
    let onToggle: () -> Void
    let onJump: (() -> Void)?

    private enum Part: Hashable { case row, jump }
    @FocusState private var focus: Part?
    @Environment(\.locale) private var locale

    /// "S1 · E10 · 1:05:00" takes more room than "E10 · 1:05:00".
    private var labelWidth: CGFloat { showsSeason ? 196 : 148 }

    var body: some View {
        let isLit = focus == .row
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if sentence.line != nil { onToggle() }
            } label: { label(isLit: isLit) }
                .buttonStyle(TVRecapRowStyle())
                .focused($focus, equals: .row)
                .focused(focusedRow, equals: row)
            if isOpen, let onJump, let line = sentence.line {
                Button(action: onJump) {
                    Label(.watchCompanionSoFarJump(CompanionText.time(line.startSeconds, locale)), systemImage: "play.fill")
                        .monospacedDigit()
                }
                .buttonStyle(TVCompanionPillStyle(isSelected: true))
                .focused($focus, equals: .jump)
                .padding(.leading, labelWidth + 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .accessibilityIdentifier("companion.jump")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isOpen {
                RoundedRectangle(cornerRadius: TVCompanionMetrics.cornerRadius, style: .continuous)
                    .fill(.white.opacity(0.1))
            }
        }
        // Back from the jump goes to its sentence, which is still there.
        .onExitCommand(perform: isOpen ? {
            focus = .row
            onToggle()
        } : nil)
    }

    private func label(isLit: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text(CompanionText.rowLabel(sentence, showsSeason: showsSeason, locale) ?? "")
                .font(TVCompanionMetrics.label)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .opacity(0.68)
                .padding(.top, 3)
                .padding(.trailing, 12)
                .frame(width: labelWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if sentence.line == nil, sentence.episode != nil {
                        Text(.watchCompanionBulletEpisodeDescription).font(.system(size: 20, weight: .medium)).opacity(0.68)
                    }
                    Text(sentence.text)
                        .font(TVCompanionMetrics.body)
                        .lineSpacing(TVCompanionMetrics.bodyLineSpacing)
                        .fadesToNewText(sentence.text)
                }
                if isOpen, let line = sentence.line {
                    TVCitedLine(
                        line: line, caption: CompanionText.citedLine(sentence, showsSeason: showsSeason, locale),
                        isOnWhite: isLit
                    )
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                .font(.system(size: 20, weight: .semibold))
                .opacity(sentence.line == nil ? 0 : 0.68)
                .padding(.leading, 20)
                .padding(.top, 8)
                .accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private extension View {
    func statusLine() -> some View {
        font(.system(size: 22, weight: .medium))
            .foregroundStyle(.white.opacity(0.78))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }
}
#endif
