#if os(tvOS)
import SwiftUI

/// One composite owns the arrange list. Rows and footer pills stay passive
/// so directional presses and swipes reach the same movement handler.
/// Popovers temporarily disable the composite while they own native focus.
struct TVHomeCustomizeOverlay: View {
    @Bindable var editor: HomeSectionsEditorModel
    let sectionLookup: [String: ResolvedSection]
    /// The library's name when editing a library page, shown in the title.
    var pageName: String? = nil
    let onDone: () -> Void

    enum FooterAction: Int, CaseIterable, Hashable {
        case retry
        case addRow
        case hiddenRows
        case options
        case done
    }

    enum Target: Hashable {
        case row(String)
        case hiddenRow(String)
        case footer(FooterAction)
    }

    @FocusState private var isCompositeFocused: Bool
    @State private var highlighted: Target = .footer(.done)
    /// Set once the first row has been highlighted, so a later load finishing
    /// doesn't move the highlight the user already moved.
    @State private var hasSeededHighlight = false
    @State private var grabbedRowId: String?
    @State private var isHiddenExpanded = false
    @State private var rowOptionsRowId: String?
    @State private var isShowingOptions = false
    @State private var isShowingAddRow = false
    @State private var isFinishingDone = false
    @State private var preferences = HomePreferencesModel()
    @State private var focusClaimTask: Task<Void, Never>?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var isOverlayOpen: Bool {
        rowOptionsRowId != nil || isShowingOptions || isShowingAddRow
    }

    private var grabbedRowTitle: String? {
        guard let grabbedRowId,
              let row = editor.rows.first(where: { $0.id == grabbedRowId }) else { return nil }
        return row.previewTitle(resolved: sectionLookup[row.id], locale: locale)
    }

    private var activeFooterActions: [FooterAction] {
        if case .failed = editor.phase {
            return [.retry, .done]
        }
        if editor.hiddenRows.isEmpty {
            return [.addRow, .options, .done]
        }
        return [.addRow, .hiddenRows, .options, .done]
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Opaque page so nothing behind the editor (Settings, Home) shows
            // through the rows; a faint top glow keeps it from reading flat.
            Color.siloBackground
                .ignoresSafeArea()
            LinearGradient(
                colors: [Color.white.opacity(0.06), Color.clear],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()

            compositeContent
                .disabled(isOverlayOpen)

            // Side-anchored Row Options popover
            if let optionsRowId = rowOptionsRowId,
               let row = editor.rows.first(where: { $0.id == optionsRowId }) {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                HStack {
                    Spacer()
                    TVActionPopoverMenu(
                        items: rowOptionsItems(for: row),
                        onSelect: { item in
                            handleRowOptionSelect(item, row: row)
                        },
                        onClose: {
                            closeRowOptions()
                        }
                    )
                    .padding(.trailing, 96)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .transition(.opacity)
            }

            // Home Options popover
            if isShowingOptions {
                Color.black.opacity(0.32)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                HStack {
                    Spacer()
                    TVActionPopoverMenu(
                        items: homeOptionsItems(),
                        onSelect: { item in
                            handleHomeOptionSelect(item)
                        },
                        onClose: {
                            closeHomeOptions()
                        }
                    )
                    .padding(.trailing, 96)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .transition(.opacity)
            }
        }
        .fullScreenCover(isPresented: $isShowingAddRow, onDismiss: {
            reclaimCompositeFocus()
        }) {
            TVAddRowModal(editor: editor) {
                isShowingAddRow = false
            }
        }
        .task {
            await loadPage()
            seedInitialHighlightIfNeeded()
            reclaimCompositeFocus()
        }
        .onChange(of: editor.phase) { _, phase in
            releaseMissingGrab()
            // A page that isn't loaded takes no edit, so its row options would do nothing.
            if phase != .loaded, rowOptionsRowId != nil { closeRowOptions() }
            switch phase {
            case .loaded:
                seedInitialHighlightIfNeeded()
                normalizeHighlight()
                reclaimCompositeFocus()
            case .failed:
                // A failed page has no Options button, and on a library page
                // nothing in the open popover could take focus.
                isShowingOptions = false
                highlighted = .footer(.retry)
                reclaimCompositeFocus()
            case .loading:
                break
            }
        }
        .onChange(of: editor.rows) { _, rows in
            // A row whose options are open can vanish (a rejected save rolls it
            // back); close the popover so the editor isn't left disabled.
            if let optionsRowId = rowOptionsRowId, !rows.contains(where: { $0.id == optionsRowId }) {
                closeRowOptions()
            }
            releaseMissingGrab()
            normalizeHighlight()
        }
        .onDisappear {
            focusClaimTask?.cancel()
            focusClaimTask = nil
        }
    }

    // MARK: - Composite Focus Content

    private var compositeContent: some View {
        VStack(alignment: .leading, spacing: 22) {
            compressedStatusBanner

            let bannerErrors: [String] = {
                var messages: [String] = []
                // A failed page shows its own error below.
                for message in [editor.saveError, preferences.errorMessage].compactMap({ $0 })
                where editor.phase != .failed(message) && !messages.contains(message) {
                    messages.append(message)
                }
                return messages
            }()
            if !bannerErrors.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(bannerErrors, id: \.self) { error in
                        HStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                            Text(verbatim: error)
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
            }

            switch editor.phase {
            case .loading:
                VStack(spacing: 16) {
                    ProgressView()
                    Text(.commonLoading)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .failed(let message):
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.white.opacity(0.6))
                    Text(message)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .loaded:
                rowStackView
            }

            footerBar
        }
        .padding(.horizontal, SiloTheme.Skyline.safeAreaX)
        .padding(.top, 52)
        .padding(.bottom, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .focusable(!isOverlayOpen)
        .focused($isCompositeFocused)
        .focusEffectDisabled()
        .accessibilityLabel(compositeAccessibilityLabel)
        .accessibilityValue(compositeAccessibilityValue)
        .accessibilityHint(compositeAccessibilityHint)
        .accessibilityAction { handleSelect() }
        .accessibilityAction(named: grabbedRowId != nil
            ? AppLanguage.string(.commonCancel, locale: locale)
            : AppLanguage.string(.commonDone, locale: locale)) {
            handleExit()
        }
        .accessibilityAction(named: AppLanguage.string(.homeCustomizeOptions, locale: locale)) {
            handlePlayPause()
        }
        .accessibilityAdjustableAction { direction in
            handleAccessibilityAdjust(direction)
        }
        .onMoveCommand(perform: handleMove)
        .onTapGesture(perform: handleSelect)
        .onPlayPauseCommand(perform: handlePlayPause)
        .onExitCommand(perform: handleExit)
        .background(
            TVWindowMenuPressCatcher(isActive: !isOverlayOpen, onExit: handleExit)
                .frame(width: 0, height: 0)
        )
    }

    // MARK: - Top Compressed Banner

    private var compressedStatusBanner: some View {
        HStack(spacing: 18) {
            Image(systemName: grabbedRowId != nil ? "arrow.up.and.down.circle.fill" : "slider.horizontal.3")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(grabbedRowId != nil ? Color.white : Color.white.opacity(0.85))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    if let title = grabbedRowTitle {
                        Text(.homeCustomizeA11YReorderRow(title))
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Text(pageTitle)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }

                Text(grabbedRowId != nil ? .homeCustomizeTvMovingSubtitle : .homeCustomizeTvSubtitle)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.7))
            }

            Spacer(minLength: 0)

            if editor.isSaving {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(.settingsSaving)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 18)
        .siloGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: Color.white.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    grabbedRowId != nil ? Color.white.opacity(0.55) : Color.white.opacity(0.12),
                    lineWidth: grabbedRowId != nil ? 1.5 : 1
                )
        )
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: grabbedRowId)
    }

    // MARK: - Compact Live Poster-Strip Stack (5-6 rows visible at once)

    private var rowStackView: some View {
        let visible = editor.visibleRows
        let hidden = isHiddenExpanded ? editor.hiddenRows : []
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                        rowCard(row, index: index, totalVisible: visible.count)
                    }

                    if !hidden.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "eye.slash")
                                .font(.system(size: 18, weight: .semibold))
                            Text(verbatim: AppLanguage.string(
                                .homeCustomizeHiddenRows(LocaleFormat.integer(hidden.count, locale: locale)),
                                locale: locale
                            ).uppercased(with: locale))
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .tracking(1.2)
                        }
                        .foregroundStyle(Color.white.opacity(0.5))
                        .padding(.top, 14)
                        .padding(.leading, 10)

                        ForEach(hidden) { row in
                            rowCard(row, index: nil, totalVisible: visible.count)
                        }
                    }
                }
                // Room for the highlighted or grabbed card's scale, border and
                // shadow, so the scroll view doesn't clip them at its edges.
                .padding(.vertical, Self.rowBleed)
                .padding(.horizontal, Self.rowBleed)
            }
            // Fade rows out at the top and bottom instead of cutting them off
            // flush against the banner and footer while scrolling. Applied
            // before the negative padding so the mask covers the extended area.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.rowBleed / 2)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.rowBleed / 2)
                }
            }
            // Extend the scroll view by the same amount, so the rows stay aligned
            // with the banner and footer while their effects draw unclipped.
            .padding(.horizontal, -Self.rowBleed)
            .padding(.vertical, -Self.rowBleed / 2)
            .onChange(of: highlighted) { _, target in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
            .onChange(of: visible.map(\.id)) { _, _ in
                if let grabbedRowId {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)) {
                        proxy.scrollTo(Target.row(grabbedRowId), anchor: .center)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func rowCard(_ row: APIv2ProfileSectionSetting, index: Int?, totalVisible: Int) -> some View {
        let isHidden = index == nil
        let target: Target = isHidden ? .hiddenRow(row.id) : .row(row.id)
        return TVArrangeRowCard(
            row: row,
            index: index,
            totalVisible: totalVisible,
            resolved: sectionLookup[row.id],
            isHighlighted: highlighted == target,
            isGrabbed: !isHidden && grabbedRowId == row.id,
            isHidden: isHidden
        )
        .id(target)
        .accessibilityAction {
            guard !isOverlayOpen, !isFinishingDone, !isHidden || grabbedRowId == nil else { return }
            if grabbedRowId == nil { highlighted = target }
            handleSelect()
        }
        .accessibilityAction(named: AppLanguage.string(.homeCustomizeOptions, locale: locale)) {
            guard !isOverlayOpen, !isFinishingDone, grabbedRowId == nil else { return }
            highlighted = target
            handlePlayPause()
        }
    }

    private static let rowBleed: CGFloat = 32

    private var pageTitle: LocalizedStringResource {
        if editor.scope == .home { return .homeCustomizeTitleHome }
        if let pageName { return .homeCustomizeTitleNamed(pageName) }
        return .homeCustomizeTitleLibrary
    }

    // MARK: - Footer Glass Action Pills

    private var footerBar: some View {
        HStack(spacing: 18) {
            ForEach(activeFooterActions, id: \.self) { action in
                let isSelected = highlighted == .footer(action)
                HStack(spacing: 10) {
                    Image(systemName: footerIcon(for: action))
                        .font(.system(size: 20, weight: .semibold))
                    Text(footerTitle(for: action))
                        .font(.system(size: 22, weight: .semibold))
                }
                .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.9))
                .padding(.horizontal, 26)
                .padding(.vertical, 15)
                .background(
                    Capsule().fill(
                        isSelected
                            ? Color.white
                            : (action == .done ? Color.white.opacity(0.18) : Color.white.opacity(0.10))
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        isSelected ? Color.white : Color.white.opacity(0.16),
                        lineWidth: isSelected ? 2 : 1
                    )
                )
                .scaleEffect(isSelected ? 1.04 : 1.0)
                .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: isSelected)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(footerTitle(for: action))
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction {
                    guard !isOverlayOpen, !isFinishingDone, grabbedRowId == nil else { return }
                    highlighted = .footer(action)
                    handleSelect()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .opacity(grabbedRowId == nil ? 1.0 : 0.35)
    }

    private func footerTitle(for action: FooterAction) -> String {
        switch action {
        case .retry: return AppLanguage.string(.commonRetry, locale: locale)
        case .addRow: return AppLanguage.string(.homeCustomizeAddRow, locale: locale)
        case .hiddenRows:
            return AppLanguage.string(
                .homeCustomizeHiddenRows(LocaleFormat.integer(editor.hiddenRows.count, locale: locale)),
                locale: locale
            )
        case .options:
            // Home's options include display preferences; a library page's are
            // only its layout actions.
            return AppLanguage.string(editor.scope == .home ? .homeCustomizeOptions : .homeCustomizeOptionsTitle, locale: locale)
        case .done: return AppLanguage.string(.commonDone, locale: locale)
        }
    }

    private func footerIcon(for action: FooterAction) -> String {
        switch action {
        case .retry: return "arrow.clockwise"
        case .addRow: return "plus"
        case .hiddenRows: return isHiddenExpanded ? "eye.slash.fill" : "eye.slash"
        case .options: return "ellipsis.circle"
        case .done: return "checkmark"
        }
    }

    // MARK: - Composite Remote Input Handlers

    private var verticalTargets: [Target] {
        guard editor.phase == .loaded else { return [] }
        var targets = editor.visibleRows.map { Target.row($0.id) }
        if isHiddenExpanded {
            targets.append(contentsOf: editor.hiddenRows.map { Target.hiddenRow($0.id) })
        }
        return targets
    }

    private var allAccessibilityTargets: [Target] {
        verticalTargets + activeFooterActions.map { Target.footer($0) }
    }

    private func rowTitle(for id: String) -> String {
        if let resolved = sectionLookup[id] {
            let title = resolved.displayTitle(in: locale).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        return editor.rows.first(where: { $0.id == id })?.displayTitle ?? id
    }

    private var compositeAccessibilityLabel: String {
        if let title = grabbedRowTitle {
            return AppLanguage.string(.homeCustomizeA11YReorderRow(title), locale: locale)
        }
        return AppLanguage.string(pageTitle, locale: locale)
    }

    private var compositeAccessibilityValue: String {
        if let grabbedId = grabbedRowId {
            let title = rowTitle(for: grabbedId)
            let moving = AppLanguage.string(.homeCustomizeA11YReorderRow(title), locale: locale)
            return positionedTitle(moving, id: grabbedId)
        }
        switch highlighted {
        case .row(let id):
            return positionedTitle(rowTitle(for: id), id: id)
        case .hiddenRow(let id):
            return AppLanguage.string(.homeCustomizeA11YShowRow(rowTitle(for: id)), locale: locale)
        case .footer(let action):
            return footerTitle(for: action)
        }
    }

    private func positionedTitle(_ title: String, id: String) -> String {
        let rows = editor.visibleRows
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return title }
        return "\(title), \(LocaleFormat.integer(index + 1, locale: locale))/\(LocaleFormat.integer(rows.count, locale: locale))"
    }

    private var compositeAccessibilityHint: String {
        if let title = grabbedRowTitle {
            return AppLanguage.string(.homeCustomizeA11YReorderRow(title), locale: locale)
        }
        switch highlighted {
        case .row(let id):
            return AppLanguage.string(.homeCustomizeA11YReorderRow(rowTitle(for: id)), locale: locale)
        case .hiddenRow(let id):
            return AppLanguage.string(.homeCustomizeA11YShowRow(rowTitle(for: id)), locale: locale)
        case .footer:
            return AppLanguage.string(.homeCustomizeTvSubtitle, locale: locale)
        }
    }

    private func handleAccessibilityAdjust(_ direction: AccessibilityAdjustmentDirection) {
        guard !isOverlayOpen, !isFinishingDone else { return }
        if grabbedRowId != nil {
            switch direction {
            case .increment:
                handleMove(.down)
            case .decrement:
                handleMove(.up)
            @unknown default:
                break
            }
            return
        }
        let targets = allAccessibilityTargets
        guard !targets.isEmpty else { return }
        let currentIndex = targets.firstIndex(of: highlighted) ?? 0
        switch direction {
        case .increment:
            let next = min(targets.count - 1, currentIndex + 1)
            highlighted = targets[next]
        case .decrement:
            let prev = max(0, currentIndex - 1)
            highlighted = targets[prev]
        @unknown default:
            break
        }
    }

    private func handleMove(_ direction: MoveCommandDirection) {
        guard !isOverlayOpen, !isFinishingDone else { return }

        // Grabbed state: Up / Down slides the grabbed row in the draft without saving per step.
        if let grabbedId = grabbedRowId {
            guard !editor.isResetting else { return }
            switch direction {
            case .up:
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                    _ = editor.swapVisibleDuringDrag(id: grabbedId, by: -1)
                }
            case .down:
                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                    _ = editor.swapVisibleDuringDrag(id: grabbedId, by: 1)
                }
            case .left, .right:
                break
            @unknown default:
                break
            }
            return
        }

        let list = verticalTargets

        switch direction {
        case .up:
            switch highlighted {
            case .footer:
                if let last = list.last {
                    highlighted = last
                }
            case .row, .hiddenRow:
                if let idx = list.firstIndex(of: highlighted), idx > 0 {
                    highlighted = list[idx - 1]
                }
            }

        case .down:
            switch highlighted {
            case .footer:
                break
            case .row, .hiddenRow:
                if let idx = list.firstIndex(of: highlighted), idx + 1 < list.count {
                    highlighted = list[idx + 1]
                } else {
                    highlighted = .footer(activeFooterActions.first ?? .done)
                }
            }

        case .left:
            if case .footer(let current) = highlighted,
               let idx = activeFooterActions.firstIndex(of: current),
               idx > 0 {
                highlighted = .footer(activeFooterActions[idx - 1])
            }

        case .right:
            switch highlighted {
            case .footer(let current):
                if let idx = activeFooterActions.firstIndex(of: current),
                   idx + 1 < activeFooterActions.count {
                    highlighted = .footer(activeFooterActions[idx + 1])
                }
            case .row(let id), .hiddenRow(let id):
                openRowOptions(for: id)
            }

        @unknown default:
            break
        }
    }

    private func handleSelect() {
        guard !isOverlayOpen, !isFinishingDone else { return }

        if let grabbedId = grabbedRowId {
            // The editor takes no edit during a reload; keep the row picked up.
            guard editor.canEditLayout else { return }
            // Drop row in place and persist the final reordered draft once.
            editor.commitDraggedOrder()
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.84)) {
                grabbedRowId = nil
                highlighted = .row(grabbedId)
            }
            return
        }

        switch highlighted {
        case .row(let id):
            guard editor.phase == .loaded, !editor.isResetting else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)) {
                grabbedRowId = id
            }
        case .hiddenRow(let id):
            guard editor.phase == .loaded, !editor.isResetting else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.84)) {
                editor.setHidden(false, id: id)
                highlighted = .row(id)
            }
        case .footer(let action):
            switch action {
            case .retry:
                guard !editor.isRefreshing else { return }
                Task { await loadPage() }
            case .addRow:
                guard editor.phase == .loaded, !editor.isResetting else { return }
                isShowingAddRow = true
            case .hiddenRows:
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    isHiddenExpanded.toggle()
                }
                if isHiddenExpanded, let firstHidden = editor.hiddenRows.first {
                    highlighted = .hiddenRow(firstHidden.id)
                }
            case .options:
                guard !editor.isResetting else { return }
                if editor.scope == .home,
                   !preferences.isLoading,
                   (!preferences.isAuthorized || preferences.hasReconcilingKeys || preferences.errorMessage != nil) {
                    Task { await preferences.load() }
                }
                isShowingOptions = true
            case .done:
                finishAndClose()
            }
        }
    }

    /// Home's options are preferences of their own; a library page has none.
    private func loadPage() async {
        async let layoutLoad = editor.load()
        if editor.scope == .home {
            async let prefsLoad: Void = preferences.load()
            _ = await (layoutLoad, prefsLoad)
        } else {
            _ = await layoutLoad
        }
    }

    private func finishAndClose() {
        guard !editor.isResetting, !isFinishingDone else { return }
        isFinishingDone = true
        Task {
            let rowsSettled = await editor.waitForPendingSaves()
            let prefsSettled = editor.scope == .home ? await preferences.waitForPendingWrites() : true
            isFinishingDone = false
            if rowsSettled && prefsSettled {
                editor.triggerFeedRefresh()
                onDone()
            }
        }
    }

    private func handlePlayPause() {
        guard !isOverlayOpen, !isFinishingDone, grabbedRowId == nil, editor.phase == .loaded, !editor.isResetting else { return }
        switch highlighted {
        case .row(let id), .hiddenRow(let id):
            openRowOptions(for: id)
        case .footer:
            break
        }
    }

    private func handleExit() {
        guard !isOverlayOpen, !isFinishingDone else { return }
        if grabbedRowId != nil {
            withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84)) {
                editor.cancelDraggedOrder()
                grabbedRowId = nil
            }
            return
        }
        finishAndClose()
    }

    // MARK: - Row Options Popover

    /// The popover is drawn only for a row that exists, but the page is
    /// disabled as soon as an ID is set.
    private func openRowOptions(for rowId: String) {
        guard editor.canEditLayout, editor.rows.contains(where: { $0.id == rowId }) else { return }
        rowOptionsRowId = rowId
    }

    private func closeRowOptions() {
        rowOptionsRowId = nil
        reclaimCompositeFocus()
    }

    private func rowOptionsItems(for row: APIv2ProfileSectionSetting) -> [TVActionPopoverItem] {
        var items: [TVActionPopoverItem] = [
            TVActionPopoverItem(
                id: "toggle-visibility",
                title: AppLanguage.string(row.hidden ? .homeCustomizeShowRow : .homeCustomizeHideRow, locale: locale),
                systemImage: row.hidden ? "eye" : "eye.slash"
            ),
        ]
        if !row.hidden {
            items.append(TVActionPopoverItem(
                id: "move-top",
                title: AppLanguage.string(.homeCustomizeMoveToTop, locale: locale),
                systemImage: "arrow.up.to.line",
                isEnabled: editor.visibleRows.first?.id != row.id
            ))
            items.append(TVActionPopoverItem(
                id: "move-bottom",
                title: AppLanguage.string(.homeCustomizeMoveToBottom, locale: locale),
                systemImage: "arrow.down.to.line",
                isEnabled: editor.visibleRows.last?.id != row.id
            ))
        }
        if row.isCustom {
            items.append(TVActionPopoverItem(
                id: "remove",
                title: AppLanguage.string(.homeCustomizeDeleteRow, locale: locale),
                systemImage: "trash",
                startsSection: true
            ))
        }
        return items
    }

    private func handleRowOptionSelect(_ item: TVActionPopoverItem, row: APIv2ProfileSectionSetting) {
        switch item.id {
        case "toggle-visibility":
            let nextHidden = !row.hidden
            editor.setHidden(nextHidden, id: row.id)
            if nextHidden {
                if let nextRow = editor.visibleRows.first(where: { $0.id != row.id }) {
                    highlighted = .row(nextRow.id)
                } else {
                    highlighted = .footer(.done)
                }
            } else {
                highlighted = .row(row.id)
            }
        case "move-top":
            editor.moveToTop(id: row.id)
            highlighted = .row(row.id)
        case "move-bottom":
            editor.moveToBottom(id: row.id)
            highlighted = .row(row.id)
        case "remove":
            editor.removeCustomRow(id: row.id)
            if let first = editor.visibleRows.first(where: { $0.id != row.id }) {
                highlighted = .row(first.id)
            } else {
                highlighted = .footer(.done)
            }
        default:
            break
        }
        closeRowOptions()
    }

    // MARK: - Home Options Popover

    private func closeHomeOptions() {
        isShowingOptions = false
        reclaimCompositeFocus()
    }

    private func homeOptionsItems() -> [TVActionPopoverItem] {
        var items: [TVActionPopoverItem] = []
        if editor.scope == .home {
            if !preferences.isLoading
                && (!preferences.isAuthorized || preferences.hasReconcilingKeys || preferences.errorMessage != nil) {
                items.append(TVActionPopoverItem(
                    id: "retry-preferences",
                    title: AppLanguage.string(.commonRetry, locale: locale),
                    detail: preferences.errorMessage,
                    systemImage: "arrow.clockwise"
                ))
            }
            items.append(TVActionPopoverItem(
                id: "next-up-mode",
                title: AppLanguage.string(.homeCustomizeNextUpMode, locale: locale),
                detail: AppLanguage.string(preferences.nextUpMode.titleResource, locale: locale),
                systemImage: "forward.end.fill",
                isEnabled: preferences.canEdit(.uiNextUpMode),
                children: HomePreferencesModel.NextUpMode.allCases.map { mode in
                    TVActionPopoverItem(
                        id: "nextup:\(mode.rawValue)",
                        title: AppLanguage.string(mode.titleResource, locale: locale),
                        detail: AppLanguage.string(mode.subtitleResource, locale: locale),
                        isSelected: preferences.nextUpMode == mode,
                        isEnabled: preferences.canEdit(.uiNextUpMode)
                    )
                }
            ))
            items.append(TVActionPopoverItem(
                id: "new-releases-first",
                title: AppLanguage.string(.homeCustomizeNewReleasesFirst, locale: locale),
                detail: AppLanguage.string(preferences.newReleasesFirst ? .settingsOn : .settingsOff, locale: locale),
                systemImage: "sparkles",
                isSelected: preferences.newReleasesFirst,
                isEnabled: preferences.canEdit(.uiNextUpNewReleasesFirst)
            ))
            items.append(TVActionPopoverItem(
                id: "rewatch-next-up",
                title: AppLanguage.string(.NextUpRewatch.settingsManifestUiNextUpRewatchLabel, locale: locale),
                detail: AppLanguage.string(preferences.rewatchNextUp ? .settingsOn : .settingsOff, locale: locale),
                systemImage: "repeat",
                isSelected: preferences.rewatchNextUp,
                isEnabled: preferences.canEdit(.uiNextUpRewatch)
            ))
            items.append(TVActionPopoverItem(
                id: "hide-watched",
                title: AppLanguage.string(.homeCustomizeHideWatchedItems, locale: locale),
                detail: AppLanguage.string(preferences.hideWatchedItems ? .settingsOn : .settingsOff, locale: locale),
                systemImage: "eye.slash",
                isSelected: preferences.hideWatchedItems,
                isEnabled: preferences.canEdit(.homeHideWatchedItems)
            ))
        }
        let canReset = editor.canResetToServerDefault
        items.append(TVActionPopoverItem(
            id: "reset-submenu",
            title: AppLanguage.string(.homeCustomizeResetToDefault, locale: locale),
            detail: AppLanguage.string(.homeCustomizeResetFooter, locale: locale),
            systemImage: "arrow.counterclockwise",
            isEnabled: canReset,
            startsSection: !items.isEmpty,
            children: [
                TVActionPopoverItem(
                    id: "confirm-reset",
                    title: AppLanguage.string(.homeCustomizeResetConfirmAction, locale: locale),
                    detail: AppLanguage.string(.homeCustomizeResetConfirmBody, locale: locale),
                    systemImage: "trash",
                    isEnabled: canReset
                ),
            ]
        ))
        return items
    }

    private func handleHomeOptionSelect(_ item: TVActionPopoverItem) {
        if item.id == "retry-preferences" {
            Task { await preferences.load() }
        } else if item.id.hasPrefix("nextup:"),
           let mode = HomePreferencesModel.NextUpMode(rawValue: String(item.id.dropFirst(7))) {
            preferences.setNextUpMode(mode)
            closeHomeOptions()
        } else if item.id == "new-releases-first" {
            preferences.setNewReleasesFirst(!preferences.newReleasesFirst)
        } else if item.id == "rewatch-next-up" {
            preferences.setRewatchNextUp(!preferences.rewatchNextUp)
        } else if item.id == "hide-watched" {
            preferences.setHideWatchedItems(!preferences.hideWatchedItems)
        } else if item.id == "confirm-reset" {
            guard editor.canResetToServerDefault else { return }
            closeHomeOptions()
            Task { await editor.resetToServerDefault() }
        }
    }

    // MARK: - Focus Helpers

    private func seedInitialHighlightIfNeeded() {
        guard !hasSeededHighlight, let first = editor.visibleRows.first else { return }
        hasSeededHighlight = true
        if case .footer = highlighted {
            highlighted = .row(first.id)
        }
    }

    /// A rejected save can take away or hide the row being moved, and a failed
    /// load replaces the whole list with Retry. Moves and Select would then go
    /// to a row that isn't on screen. During a reload every row is gone for a
    /// moment, so that doesn't count.
    private func releaseMissingGrab() {
        guard let id = grabbedRowId else { return }
        switch editor.phase {
        case .loading: return
        case .loaded: if editor.visibleRows.contains(where: { $0.id == id }) { return }
        case .failed: break
        }
        editor.cancelDraggedOrder()
        grabbedRowId = nil
    }

    private func normalizeHighlight() {
        switch highlighted {
        case .row(let id):
            if !editor.visibleRows.contains(where: { $0.id == id }) {
                if let first = editor.visibleRows.first {
                    highlighted = .row(first.id)
                } else {
                    highlighted = .footer(.done)
                }
            }
        case .hiddenRow(let id):
            if !editor.hiddenRows.contains(where: { $0.id == id }) {
                if let firstHidden = editor.hiddenRows.first, isHiddenExpanded {
                    highlighted = .hiddenRow(firstHidden.id)
                } else if let first = editor.visibleRows.first {
                    highlighted = .row(first.id)
                } else {
                    highlighted = .footer(.done)
                }
            }
        case .footer(let action):
            if !activeFooterActions.contains(action) {
                highlighted = .footer(.done)
            }
        }
    }

    private func reclaimCompositeFocus() {
        focusClaimTask?.cancel()
        focusClaimTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, !isOverlayOpen else { return }
            isCompositeFocused = true
        }
    }
}

// MARK: - Passive tvOS Arrange Row Card

private struct TVArrangeRowCard: View {
    let row: APIv2ProfileSectionSetting
    let index: Int?
    let totalVisible: Int
    let resolved: ResolvedSection?
    let isHighlighted: Bool
    let isGrabbed: Bool
    let isHidden: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var effectiveTitle: String {
        row.previewTitle(resolved: resolved, locale: locale)
    }

    private var itemCountText: String? {
        resolved?.previewItemCountText(locale: locale)
    }

    var body: some View {
        HStack(spacing: 22) {
            // Grab / position indicator
            Group {
                if isGrabbed {
                    VStack(spacing: 2) {
                        Image(systemName: "chevron.up")
                            .opacity((index ?? 0) > 0 ? 1 : 0.25)
                        Image(systemName: "chevron.down")
                            .opacity((index ?? 0) + 1 < totalVisible ? 1 : 0.25)
                    }
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.black)
                } else {
                    Image(systemName: isHidden ? "eye.slash" : "line.3.horizontal")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isHighlighted ? Color.black.opacity(0.8) : Color.white.opacity(0.45))
                }
            }
            .frame(width: 34)

            // Live 3-4 mini-poster filmstrip
            filmstrip

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text(effectiveTitle)
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(primaryTextColor)
                        .lineLimit(1)

                    Text(row.isCustom ? .homeCustomizeBadgeYours : .accountServer)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(badgeTextColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(badgeFillColor))

                    if let count = itemCountText {
                        Text(verbatim: count)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(secondaryTextColor)
                            .monospacedDigit()
                    }
                }

            }

            Spacer(minLength: 16)

            // Visibility + affordance cue
            HStack(spacing: 12) {
                if isGrabbed {
                    Image(systemName: "arrow.up.and.down")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 34)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                } else if isHighlighted && isHidden {
                    Text(.homeCustomizeShowRow)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.black.opacity(0.65))
                }

                Image(systemName: isHidden ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isHighlighted ? Color.black.opacity(0.8) : Color.white.opacity(isHidden ? 0.35 : 0.75))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isGrabbed ? 3.5 : (isHighlighted ? 2 : 1))
        )
        .shadow(
            color: isGrabbed ? Color.white.opacity(0.28) : (isHighlighted ? Color.black.opacity(0.4) : .clear),
            radius: isGrabbed ? 24 : 14,
            y: isGrabbed ? 10 : 6
        )
        .scaleEffect(isGrabbed ? 1.022 : (isHighlighted ? 1.008 : 1.0))
        .opacity(isHidden && !isHighlighted ? 0.55 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84), value: isHighlighted)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.84), value: isGrabbed)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel)
        .accessibilityValue(
            isGrabbed
                ? AppLanguage.string(.homeCustomizeA11YReorderRow(effectiveTitle), locale: locale)
                : (isHidden ? AppLanguage.string(.homeCustomizeShowRow, locale: locale) : "")
        )
        .accessibilityAddTraits(isHighlighted || isGrabbed ? [.isButton, .isSelected] : .isButton)
    }

    private var rowAccessibilityLabel: String {
        var parts = [effectiveTitle]
        if let index {
            parts.append("\(LocaleFormat.integer(index + 1, locale: locale))/\(LocaleFormat.integer(totalVisible, locale: locale))")
        } else if isHidden {
            parts.append(AppLanguage.string(.homeCustomizeShowRow, locale: locale))
        }
        parts.append(AppLanguage.string(row.isCustom ? .homeCustomizeBadgeYours : .accountServer, locale: locale))
        if let count = itemCountText {
            parts.append(count)
        }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var filmstrip: some View {
        let art = resolved?.previewArtworks(limit: 4) ?? []
        if art.isEmpty {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHighlighted ? Color.black.opacity(0.10) : Color.white.opacity(0.10))
                Image(systemName: SectionRecipePresentation.symbol(for: row.sectionType))
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(isHighlighted ? Color.black.opacity(0.8) : Color.white.opacity(0.8))
            }
            .frame(width: 194, height: 68)
        } else {
            HStack(spacing: 6) {
                ForEach(Array(art.enumerated()), id: \.offset) { _, entry in
                    AsyncImageView(
                        url: entry.url,
                        thumbhash: entry.thumbhash,
                        targetSize: CGSize(width: 44, height: 66),
                        contentMode: .fill,
                        placeholderStyle: .artwork
                    )
                    .episodeSpoilerBlur(entry.hidesSpoiler)
                    .frame(width: 44, height: 66)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    )
                }
            }
            .frame(width: 194, height: 68, alignment: .leading)
            .clipped()
        }
    }

    private var cardBackgroundColor: Color {
        if isGrabbed { return Color.white }
        if isHighlighted { return Color.white.opacity(0.95) }
        return Color.white.opacity(isHidden ? 0.04 : 0.09)
    }

    private var borderColor: Color {
        if isGrabbed { return Color.white }
        if isHighlighted { return Color.white }
        return Color.white.opacity(0.14)
    }

    private var primaryTextColor: Color {
        (isHighlighted || isGrabbed) ? Color.black : Color.white
    }

    private var secondaryTextColor: Color {
        (isHighlighted || isGrabbed) ? Color.black.opacity(0.62) : Color.white.opacity(0.58)
    }

    private var badgeTextColor: Color {
        if isHighlighted || isGrabbed {
            return row.isCustom ? .white : Color.black.opacity(0.75)
        }
        return row.isCustom ? .white : Color.white.opacity(0.7)
    }

    private var badgeFillColor: Color {
        if isHighlighted || isGrabbed {
            return row.isCustom ? Color.accentColor : Color.black.opacity(0.10)
        }
        return row.isCustom ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.12)
    }
}

// MARK: - tvOS Skyline-Native Visual Add Row Picker

struct TVAddRowModal: View {
    @Bindable var editor: HomeSectionsEditorModel
    let onClose: () -> Void

    enum SourceTab: String, CaseIterable, Identifiable {
        case recipes
        case myCollections
        case serverCollections
        var id: String { rawValue }

        var titleResource: LocalizedStringResource {
            switch self {
            case .recipes: .homeAddRowSectionRows
            case .myCollections: .homeAddRowSectionYourCollections
            case .serverCollections: .homeAddRowSectionServerCollections
            }
        }
    }

    @State private var selectedTab: SourceTab = .recipes
    @State private var addedKeys = Set<String>()
    @FocusState private var focusedTab: SourceTab?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack {
                Text(.homeCustomizeAddRow)
                    .font(.system(size: 38, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button(.commonDone, action: onClose)
                    .buttonStyle(.borderedProminent)
            }

            if let error = editor.saveError {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(verbatim: error)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
            }

            // Source selector pills (native focus section)
            HStack(spacing: 16) {
                ForEach(SourceTab.allCases) { tab in
                    Button {
                        selectedTab = tab
                    } label: {
                        Text(tab.titleResource)
                            .font(.system(size: 22, weight: .semibold))
                            .padding(.horizontal, 26)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.bordered)
                    .focused($focusedTab, equals: tab)
                }
            }
            .focusSection()

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 24) {
                    switch selectedTab {
                    case .recipes:
                        recipesGrid
                    case .myCollections:
                        collectionsGrid(
                            isEmpty: editor.personalCollections.isEmpty,
                            error: editor.personalCollectionsError,
                            isLoading: editor.isLoadingPickerCatalog
                        ) {
                            ForEach(editor.personalCollections) { collection in
                                collectionCard(
                                    id: collection.id,
                                    isUserCollection: true,
                                    title: collection.name,
                                    subtitle: collection.itemCount.map { countLabel($0) },
                                    posterUrl: collection.posterUrl,
                                    posterThumbhash: collection.posterThumbhash
                                )
                            }
                        }
                    case .serverCollections:
                        collectionsGrid(
                            isEmpty: editor.serverCollections.isEmpty,
                            error: editor.serverCollectionsError,
                            isLoading: editor.isLoadingPickerCatalog
                        ) {
                            ForEach(editor.serverCollections) { collection in
                                collectionCard(
                                    id: collection.collectionId,
                                    isUserCollection: collection.isUserCollection,
                                    title: collection.title,
                                    subtitle: collection.itemCount > 0
                                        ? "\(collection.libraryName) · \(countLabel(collection.itemCount))"
                                        : collection.libraryName,
                                    posterUrl: collection.posterUrl,
                                    posterThumbhash: collection.posterThumbhash
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
            }
            .focusSection()
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 54)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.siloBackground.ignoresSafeArea())
        .onExitCommand(perform: onClose)
        .task {
            if focusedTab == nil {
                focusedTab = selectedTab
            }
            await editor.loadPickerCatalogIfNeeded(force: true)
        }
    }

    @ViewBuilder
    private var recipesGrid: some View {
        let groupedOrder = [
            AppLanguage.string(.homeAddRowGroupKeepWatching, locale: locale),
            AppLanguage.string(.homeAddRowGroupWhatsNew, locale: locale),
            AppLanguage.string(.homeAddRowGroupPopular, locale: locale),
            AppLanguage.string(.homeAddRowGroupForYou, locale: locale),
            AppLanguage.string(.homeAddRowGroupMoodsDiscovery, locale: locale),
        ]
        let mergedByTitle: [String: [(APIv2RecipeDefinition, APIv2RecipePreset)]] = {
            var buckets: [String: [(APIv2RecipeDefinition, APIv2RecipePreset)]] = [:]
            var seenPresets = Set<String>()
            for cat in editor.recipeCatalog.categories {
                let title = SectionRecipePresentation.categoryTitle(for: cat.category, locale: locale)
                for def in cat.recipes where !def.adminOnly && def.type != "collection" && def.type != "collection_posters" && def.type != "custom_filter" && def.type != "next_up" {
                    for preset in def.presets where seenPresets.insert(preset.key).inserted {
                        buckets[title, default: []].append((def, preset))
                    }
                }
            }
            return buckets
        }()
        let orderedTitles = groupedOrder.filter { mergedByTitle[$0]?.isEmpty == false }
            + mergedByTitle.keys.filter { !groupedOrder.contains($0) }.sorted()
        let groups: [(String, [(APIv2RecipeDefinition, APIv2RecipePreset)])] = orderedTitles.compactMap { title in
            guard let entries = mergedByTitle[title], !entries.isEmpty else { return nil }
            return (title, entries)
        }
        let columns = [GridItem(.adaptive(minimum: 420), spacing: 24)]

        ForEach(groups, id: \.0) { categoryTitle, entries in
            VStack(alignment: .leading, spacing: 14) {
                Text(categoryTitle)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white.opacity(0.65))

                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(entries, id: \.1.key) { def, preset in
                        let isAdded = editor.isRecipePresent(sectionType: def.type, params: preset.defaultParams)
                            || addedKeys.contains(preset.key)
                        Button {
                            guard !isAdded, editor.canEditLayout else { return }
                            let key = preset.key
                            addedKeys.insert(key)
                            let task = editor.addRecipeRow(
                                sectionType: def.type,
                                title: preset.displayName,
                                config: preset.defaultParams
                            )
                            Task {
                                await task.value
                                if !editor.isRecipePresent(sectionType: def.type, params: preset.defaultParams) {
                                    addedKeys.remove(key)
                                }
                            }
                        } label: {
                            HStack(spacing: 18) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color.white.opacity(0.12))
                                    Image(systemName: SectionRecipePresentation.symbol(for: def.type))
                                        .font(.system(size: 24, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .frame(width: 60, height: 60)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(preset.displayName)
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    if !preset.descriptionShort.isEmpty {
                                        Text(preset.descriptionShort)
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white.opacity(0.65))
                                            .lineLimit(2)
                                    }
                                }

                                Spacer(minLength: 8)

                                Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle.fill")
                                    .font(.system(size: 26))
                                    .foregroundStyle(isAdded ? Color.green : Color.white)
                            }
                            .padding(20)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                            )
                        }
                        .buttonStyle(.card)
                    }
                }
            }
        }
    }

    private func countLabel(_ count: Int) -> String {
        AppLanguage.string(
            .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
            locale: locale
        )
    }

    @ViewBuilder
    private func collectionsGrid(
        isEmpty: Bool,
        error: String?,
        isLoading: Bool = false,
        @ViewBuilder cards: () -> some View
    ) -> some View {
        let columns = [GridItem(.adaptive(minimum: 420), spacing: 24)]
        if let error, isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: error)
                    .font(.system(size: 22))
                    .foregroundStyle(.white.opacity(0.75))
                Button(.commonRetry) {
                    Task { await editor.loadPickerCatalogIfNeeded(force: true) }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 40)
        } else if isEmpty {
            Text(isLoading ? .commonLoading : .homeAddRowNoCollectionsTitle)
                .font(.system(size: 24))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.top, 40)
        } else {
            VStack(alignment: .leading, spacing: 20) {
                if let error {
                    HStack(spacing: 16) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        Button(.commonRetry) {
                            Task { await editor.loadPickerCatalogIfNeeded(force: true) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    cards()
                }
            }
        }
    }

    private func collectionCard(
        id: String,
        isUserCollection: Bool,
        title: String,
        subtitle: String?,
        posterUrl: String?,
        posterThumbhash: String?
    ) -> some View {
        let key = "\(isUserCollection ? "user" : "lib"):\(id)"
        let isAdded = editor.isCollectionPresent(collectionId: id, isUserCollection: isUserCollection)
            || addedKeys.contains(key)
        return Button {
            guard !isAdded, editor.canEditLayout else { return }
            addedKeys.insert(key)
            let task = editor.addCollectionRow(collectionId: id, title: title, isUserCollection: isUserCollection)
            Task {
                await task.value
                if !editor.isCollectionPresent(collectionId: id, isUserCollection: isUserCollection) {
                    addedKeys.remove(key)
                }
            }
        } label: {
            HStack(spacing: 18) {
                if let posterUrl, !posterUrl.isEmpty {
                    AsyncImageView(
                        url: posterUrl,
                        thumbhash: posterThumbhash,
                        targetSize: CGSize(width: 48, height: 72),
                        contentMode: .fill,
                        placeholderStyle: .artwork
                    )
                    .frame(width: 48, height: 72)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.12))
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .frame(width: 48, height: 72)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(isAdded ? Color.green : Color.white)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
        }
        .buttonStyle(.card)
    }
}

// MARK: - Standalone tvOS Settings Sheet Wrapper

struct TVHomeSectionsSettingsSheet: View {
    @State private var editor: HomeSectionsEditorModel
    let pageName: String?
    let onDismiss: () -> Void

    init(scope: ProfileSectionsScope = .home, pageName: String? = nil, onDismiss: @escaping () -> Void) {
        _editor = State(initialValue: HomeSectionsEditorModel(scope: scope))
        self.pageName = pageName
        self.onDismiss = onDismiss
    }

    /// The page's rows as last loaded, so row cards show artwork right away.
    private var cachedSections: [String: ResolvedSection] {
        let key: String
        switch editor.scope {
        case .home: key = CacheKey.homeSections
        case .library(let libraryId): key = CacheKey.librarySections(libraryId)
        }
        let sections = (ResponseCache.shared.get(key) as SectionsResponse?)?.sections ?? []
        return Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        TVHomeCustomizeOverlay(
            editor: editor,
            sectionLookup: cachedSections,
            pageName: pageName,
            onDone: onDismiss
        )
    }
}
#endif
