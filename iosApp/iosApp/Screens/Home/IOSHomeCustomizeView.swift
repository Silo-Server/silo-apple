#if !os(tvOS)
import SwiftUI

/// Variant 1 ("In-Place Direct"): Zoom-Out Shelf Mode rendered directly inside
/// `HomeView` (or `LibraryRecommendedView`, or pushed from Settings).
///
/// Each visible row collapses into a compact glass/surface card with a live
/// 3-4 thumbnail mini-poster filmstrip pulled from the already-loaded
/// `ResolvedSection`s, row title, `Server`/`Yours` capsule pill, item count,
/// eye toggle, and native drag reorder handle.
struct IOSHomeCustomizeView: View {
    @Bindable var editor: HomeSectionsEditorModel
    let loadedSections: [ResolvedSection]
    /// Clearance for a floating host header (e.g. `HomeView`'s top bar).
    var topInset: CGFloat = 0
    /// True when presented as a standalone screen from Settings rather than
    /// embedded in-place inside Home/Library.
    var isStandaloneScreen = false
    /// Optional page title (e.g. library name) shown in the header banner.
    var pageTitle: String? = nil
    /// Optional hook awaited after this editor settles (e.g. to drain pending
    /// saves on sibling library editors in Settings before dismissing).
    /// Receives the exact scope whose saves were already awaited.
    var beforeDone: ((ProfileSectionsScope) async -> Bool)? = nil
    /// Optional callback notified while Done is settling so a parent wrapper
    /// (such as Settings' page switcher) can lock scope switches during Done.
    var onFinishingChange: ((Bool) -> Void)? = nil
    let onDone: () -> Void

    @State private var isHiddenExpanded = false
    @State private var isShowingAddRow = false
    @State private var isShowingOptions = false
    @State private var isFinishingDone = false
    @State private var hapticCount = 0
    @State private var preferences = HomePreferencesModel()

    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(TabBarExpansionHost.self) private var dockHost: TabBarExpansionHost?
    #endif

    private let cardSpacing: CGFloat = 10

    private var sectionLookup: [String: ResolvedSection] {
        Dictionary(loadedSections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            contentBody

            floatingGlassBar
        }
        .onAppear {
            editor.seedPreviewRowsIfEmpty(from: loadedSections, locale: locale)
            #if os(iOS)
            // The editor's bar floats over the page; a tab bar minimising
            // under it left the two out of step.
            dockHost?.holdTabBarExpanded()
            #endif
        }
        .onDisappear {
            #if os(iOS)
            dockHost?.releaseTabBarExpanded()
            #endif
        }
        .task(id: ObjectIdentifier(editor)) {
            isHiddenExpanded = false
            editor.seedPreviewRowsIfEmpty(from: loadedSections, locale: locale)
            async let layoutLoad = editor.load()
            async let catalogPrewarm: Void = editor.loadPickerCatalogIfNeeded(force: true)
            _ = await (layoutLoad, catalogPrewarm)
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: hapticCount)
        #endif
        .sheet(isPresented: $isShowingAddRow) {
            IOSAddRowSheet(editor: editor, pageTitle: pageTitle)
                #if os(iOS)
                .statusColumnSheetWidth()
                #endif
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingOptions) {
            IOSHomeOptionsSheet(editor: editor, preferences: preferences)
                #if os(iOS)
                .statusColumnSheetWidth()
                #endif
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if !editor.rows.isEmpty || editor.phase == .loaded {
            shelfScrollView
        } else if case .failed(let message) = editor.phase {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(Color.siloSecondaryText)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .multilineTextAlignment(.center)
                Button(.commonRetry) {
                    Task { await editor.load() }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, topInset)
        } else {
            loadingSkeletonView
        }
    }

    private var loadingSkeletonView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: cardSpacing) {
                customizeHeaderBanner
                    .padding(.top, topInset + 4)
                    .padding(.bottom, 4)

                ForEach(0..<6, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                        .frame(height: 68)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, isStandaloneScreen ? 110 : 172)
        }
        .scrollDisabled(true)
    }

    private var canEditRows: Bool {
        editor.phase == .loaded && !editor.isResetting && !isFinishingDone
    }

    #if os(iOS)
    @State private var editMode: EditMode = .active
    #endif

    private var shelfScrollView: some View {
        List {
            customizeHeaderBanner
                .padding(.top, topInset + 4)
                .modifier(ShelfListRow())

            if let error = editor.saveError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(verbatim: error)
                        .font(.footnote)
                        .foregroundStyle(Color.siloOnSurface)
                    Spacer(minLength: 8)
                    if editor.phase != .loaded {
                        Button(.commonRetry) {
                            Task { await editor.load() }
                        }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(Color.siloSurfaceVariant.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
                .modifier(ShelfListRow())
            }

            if editor.visibleRows.isEmpty {
                emptyVisibleCard
                    .modifier(ShelfListRow())
            } else {
                ForEach(editor.visibleRows) { row in
                    shelfRow(row, isHidden: false)
                        .moveDisabled(!canEditRows || editor.visibleRows.count < 2)
                }
                .onMove { source, destination in
                    guard canEditRows else { return }
                    hapticCount += 1
                    editor.moveVisible(fromOffsets: source, toOffset: destination)
                }
            }

            if !editor.hiddenRows.isEmpty {
                hiddenRowsButton
                    .padding(.top, 8)
                    .modifier(ShelfListRow())

                if isHiddenExpanded {
                    ForEach(editor.hiddenRows) { row in
                        shelfRow(row, isHidden: true)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, isStandaloneScreen ? 110 : 172, for: .scrollContent)
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
    }

    private var hiddenRowsButton: some View {
        Button {
            hapticCount += 1
            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                isHiddenExpanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "eye.slash")
                    .font(.footnote.weight(.semibold))
                Text(.homeCustomizeHiddenRows(LocaleFormat.integer(editor.hiddenRows.count, locale: locale)))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Image(systemName: isHiddenExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(Color.siloSecondaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func shelfRow(_ row: APIv2ProfileSectionSetting, isHidden: Bool) -> some View {
        let toggleVisibility = {
            guard canEditRows else { return }
            hapticCount += 1
            withAnimation {
                editor.setHidden(!isHidden, id: row.id)
            }
        }
        return ShelfStripCard(
            row: row,
            resolved: sectionLookup[row.id],
            isHidden: isHidden,
            isInteractive: canEditRows,
            onToggleVisibility: toggleVisibility
        )
        .onTapGesture {
            if isHidden { toggleVisibility() }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if canEditRows, row.isCustom {
                Button(role: .destructive) {
                    hapticCount += 1
                    withAnimation { editor.removeCustomRow(id: row.id) }
                } label: {
                    Label(.homeCustomizeDeleteRow, systemImage: "trash")
                }
            }
        }
        .accessibilityAction(named: Text(.homeCustomizeDeleteRow)) {
            guard canEditRows, row.isCustom else { return }
            hapticCount += 1
            withAnimation { editor.removeCustomRow(id: row.id) }
        }
        .contextMenu {
            if canEditRows {
                if !isHidden {
                    Button {
                        hapticCount += 1
                        withAnimation { editor.moveToTop(id: row.id) }
                    } label: {
                        Label(.homeCustomizeMoveToTop, systemImage: "arrow.up.to.line")
                    }
                    Button {
                        hapticCount += 1
                        withAnimation { editor.moveToBottom(id: row.id) }
                    } label: {
                        Label(.homeCustomizeMoveToBottom, systemImage: "arrow.down.to.line")
                    }
                }

                Button(action: toggleVisibility) {
                    Label(
                        isHidden ? .homeCustomizeShowRow : .homeCustomizeHideRow,
                        systemImage: isHidden ? "eye" : "eye.slash"
                    )
                }

                if row.isCustom {
                    Divider()
                    Button(role: .destructive) {
                        hapticCount += 1
                        withAnimation { editor.removeCustomRow(id: row.id) }
                    } label: {
                        Label(.homeCustomizeDeleteRow, systemImage: "trash")
                    }
                }
            }
        }
        .modifier(ShelfListRow())
    }

    private var customizeHeaderBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Color.siloOnSurface)
                Text(.homeCustomizeSubtitle)
                    .font(.caption)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            Spacer(minLength: 8)
            if editor.isSaving || editor.isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            }
        }
        .padding(.vertical, 4)
    }

    private var headerTitle: String {
        if let pageTitle, !pageTitle.isEmpty {
            return AppLanguage.string(.homeCustomizeTitleNamed(pageTitle), locale: locale)
        }
        return AppLanguage.string(editor.scope == .home ? .homeCustomizeTitleHome : .homeCustomizeTitleLibrary, locale: locale)
    }

    private var emptyVisibleCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.title2)
                .foregroundStyle(Color.siloSecondaryText)
            Text(editor.hiddenRows.isEmpty ? .homeCustomizeEmptyNoRowsTitle : .homeCustomizeEmptyAllHiddenTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
            Text(editor.hiddenRows.isEmpty ? .homeCustomizeEmptyNoRowsBody : .homeCustomizeEmptyAllHiddenBody)
                .font(.caption)
                .foregroundStyle(Color.siloSecondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                )
        )
    }

    /// Floating bottom glass pill bar matching iPhone's `LibraryDock` aesthetic.
    private var floatingGlassBar: some View {
        HStack(spacing: 10) {
            Button {
                hapticCount += 1
                isShowingAddRow = true
            } label: {
                Label(.homeCustomizeAddRow, systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(editor.phase != .loaded || editor.isResetting || isFinishingDone)
            .opacity(editor.phase == .loaded && !editor.isResetting && !isFinishingDone ? 1 : 0.45)

            Button {
                hapticCount += 1
                isShowingOptions = true
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.10)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isFinishingDone)
            .opacity(isFinishingDone ? 0.45 : 1)
            .accessibilityLabel(.homeCustomizeOptions)

            Button {
                guard !isFinishingDone else { return }
                hapticCount += 1
                isFinishingDone = true
                onFinishingChange?(true)
                let initialScope = editor.scope
                Task {
                    let settled = await editor.waitForPendingSaves()
                    let othersSettled = settled ? (await beforeDone?(initialScope) ?? true) : true
                    isFinishingDone = false
                    onFinishingChange?(false)
                    if settled && othersSettled {
                        editor.triggerFeedRefresh()
                        onDone()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isFinishingDone {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.black)
                    }
                    Text(.commonDone)
                        .font(.subheadline.weight(.bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color.white))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isFinishingDone)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .siloGlass(in: Capsule(), tint: Color.black.opacity(0.45), interactive: true)
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.45), radius: 20, y: 10)
        .padding(.bottom, isStandaloneScreen ? 20 : 28)
    }
}

private struct ShelfListRow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

// MARK: - Live Mini-Poster Filmstrip Card

private struct ShelfStripCard: View {
    private struct PreviewArtwork {
        let url: String
        let thumbhash: String?
        let hidesSpoiler: Bool
    }

    let row: APIv2ProfileSectionSetting
    let resolved: ResolvedSection?
    let isHidden: Bool
    var isInteractive: Bool = true
    let onToggleVisibility: () -> Void

    @Environment(\.locale) private var locale

    private var effectiveTitle: String {
        if let resolved {
            let resolvedTitle = resolved.displayTitle(in: locale).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolvedTitle.isEmpty {
                return resolvedTitle
            }
        }
        return row.displayTitle
    }

    private var previewArtworks: [PreviewArtwork] {
        guard let resolved else { return [] }
        if resolved.holdsCollections {
            return Array(resolved.collections.prefix(3)).compactMap { col in
                guard let url = col.posterUrl, !url.isEmpty else { return nil }
                return PreviewArtwork(url: url, thumbhash: col.posterThumbhash, hidesSpoiler: false)
            }
        }
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        return Array(resolved.items.prefix(3)).compactMap { item in
            let watchState = EpisodeWatchState(sectionItem: item)
            if let poster = item.posterUrl, !poster.isEmpty {
                let hides = item.isEpisodeItem && spoilers.hidesImage(for: watchState, isEpisodeStill: item.posterIsEpisodeStill)
                return PreviewArtwork(
                    url: poster,
                    thumbhash: hides ? nil : item.posterThumbhash,
                    hidesSpoiler: hides
                )
            }
            if let backdrop = item.backdropUrl, !backdrop.isEmpty {
                let hides = item.isEpisodeItem && spoilers.hidesImage(for: watchState, isEpisodeStill: item.backdropIsEpisodeStill)
                return PreviewArtwork(
                    url: backdrop,
                    thumbhash: hides ? nil : item.backdropThumbhash,
                    hidesSpoiler: hides
                )
            }
            return nil
        }
    }

    private var itemCountText: String? {
        guard let resolved else { return nil }
        let count = resolved.holdsCollections
            ? resolved.collections.count
            : (resolved.totalCount ?? resolved.items.count)
        guard count > 0 else { return nil }
        return AppLanguage.string(
            .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
            locale: locale
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            filmstripPreview

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: effectiveTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(row.isCustom ? .homeCustomizeBadgeYours : .accountServer)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(row.isCustom ? Color.white : Color.siloSecondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(
                                row.isCustom
                                    ? Color.accentColor.opacity(0.32)
                                    : Color.white.opacity(0.09)
                            )
                        )

                    if let count = itemCountText {
                        Text(verbatim: count)
                            .font(.caption2)
                            .foregroundStyle(Color.siloSecondaryText)
                            .monospacedDigit()
                    }
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            Button(action: onToggleVisibility) {
                Image(systemName: isHidden ? "eye.slash" : "eye.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isHidden ? Color.siloSecondaryText : Color.white.opacity(0.88))
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(Color.white.opacity(isHidden ? 0.06 : 0.12))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!isInteractive)
            .accessibilityLabel(isHidden ? .homeCustomizeA11YShowRow(effectiveTitle) : .homeCustomizeA11YHideRow(effectiveTitle))

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white.opacity(isHidden ? 0.035 : 0.075))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.white.opacity(isHidden ? 0.06 : 0.12), lineWidth: 0.75)
                }
        }
        .opacity(isHidden ? 0.62 : 1.0)
    }

    @ViewBuilder
    private var filmstripPreview: some View {
        let art = previewArtworks
        if art.isEmpty {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                Image(systemName: SectionRecipePresentation.symbol(for: row.sectionType))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.75))
            }
            .frame(width: 76, height: 46)
        } else {
            // 3 posters × 30pt with -8pt overlap = 74pt total inside a clipped 76pt slot,
            // keeping clear separation from the row title at every screen width.
            HStack(spacing: -8) {
                ForEach(Array(art.prefix(3).enumerated()), id: \.offset) { index, entry in
                    AsyncImageView(
                        url: entry.url,
                        thumbhash: entry.thumbhash,
                        targetSize: CGSize(width: 30, height: 44),
                        contentMode: .fill,
                        placeholderStyle: .artwork
                    )
                    .episodeSpoilerBlur(entry.hidesSpoiler)
                    .frame(width: 30, height: 44)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.65), lineWidth: 1)
                    )
                    .zIndex(Double(3 - index))
                }
            }
            .frame(width: 76, height: 46, alignment: .leading)
            .clipped()
        }
    }
}

// MARK: - Home Options Sheet

struct IOSHomeOptionsSheet: View {
    @Bindable var editor: HomeSectionsEditorModel
    @Bindable var preferences: HomePreferencesModel
    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingReset = false
    @State private var isFinishingDone = false

    var body: some View {
        NavigationStack {
            List {
                if editor.scope == .home {
                    Section {
                        Picker(.homeCustomizeNextUpMode, selection: Binding(
                            get: { preferences.nextUpMode },
                            set: { preferences.setNextUpMode($0) }
                        )) {
                            ForEach(HomePreferencesModel.NextUpMode.allCases) { mode in
                                Text(mode.titleResource).tag(mode)
                            }
                        }
                        .disabled(isFinishingDone || !preferences.canEdit(.uiNextUpMode))

                        Toggle(isOn: Binding(
                            get: { preferences.newReleasesFirst },
                            set: { preferences.setNewReleasesFirst($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(.homeCustomizeNewReleasesFirst)
                                Text(.homeCustomizeNewReleasesFirstBody)
                                    .font(.caption)
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                        }
                        .disabled(isFinishingDone || !preferences.canEdit(.uiNextUpNewReleasesFirst))

                        Toggle(isOn: Binding(
                            get: { preferences.hideWatchedItems },
                            set: { preferences.setHideWatchedItems($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(.homeCustomizeHideWatchedItems)
                                Text(.homeCustomizeHideWatchedItemsBody)
                                    .font(.caption)
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                        }
                        .disabled(isFinishingDone || !preferences.canEdit(.homeHideWatchedItems))
                    } header: {
                        Text(.homeCustomizeSectionDisplay)
                    }

                    if let error = preferences.errorMessage {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(error, systemImage: "exclamationmark.triangle")
                                    .font(.footnote)
                                    .foregroundStyle(Color.siloSecondaryText)
                                if !preferences.isAuthorized || preferences.hasReconcilingKeys {
                                    Button(.commonRetry) {
                                        Task { await preferences.load() }
                                    }
                                    .font(.subheadline.weight(.semibold))
                                }
                            }
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        isConfirmingReset = true
                    } label: {
                        HStack {
                            Label(.homeCustomizeResetToDefault, systemImage: "arrow.counterclockwise")
                            Spacer()
                            if editor.isResetting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isFinishingDone || editor.isResetting || editor.isRefreshing || editor.phase != .loaded)
                } footer: {
                    Text(.homeCustomizeResetFooter)
                }
            }
            #if os(macOS)
            .settingsListChrome()
            #else
            .siloGroupedListStyle()
            #endif
            .navigationTitle(Text(.homeCustomizeOptionsTitle))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard !isFinishingDone, !editor.isResetting else { return }
                        if editor.scope != .home {
                            dismiss()
                            return
                        }
                        isFinishingDone = true
                        Task {
                            let settled = await preferences.waitForPendingWrites()
                            isFinishingDone = false
                            if settled {
                                dismiss()
                            }
                        }
                    } label: {
                        if isFinishingDone {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(.commonDone)
                        }
                    }
                    .disabled(editor.isResetting || isFinishingDone)
                }
            }
            .interactiveDismissDisabled(editor.isResetting || isFinishingDone || (editor.scope == .home && preferences.hasPendingWrites))
            .confirmationDialog(
                Text(.homeCustomizeResetConfirmTitle),
                isPresented: $isConfirmingReset,
                titleVisibility: .visible
            ) {
                Button(.homeCustomizeResetConfirmAction, role: .destructive) {
                    guard !isFinishingDone else { return }
                    isFinishingDone = true
                    Task {
                        await editor.resetToServerDefault()
                        let prefsSettled = editor.scope == .home
                            ? await preferences.waitForPendingWrites()
                            : true
                        isFinishingDone = false
                        if prefsSettled {
                            dismiss()
                        }
                    }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: {
                Text(.homeCustomizeResetConfirmBody)
            }
        }
        .task {
            if editor.scope == .home {
                await preferences.load()
            }
        }
    }
}

// MARK: - Standalone Settings Wrapper

/// Pushed from `InterfaceCustomizationView` ("Home Screen") to open the
/// same Zoom-Out Shelf Mode experience with a Home + Library page switcher
/// so every page can be curated cleanly from Settings without leaving it.
struct IOSHomeSectionsSettingsView: View {
    @State private var selectedScope: ProfileSectionsScope = .home
    @State private var scopeSelectionGeneration = 0
    @State private var isFinishingDone = false
    @State private var editors: [ProfileSectionsScope: HomeSectionsEditorModel] = [
        .home: HomeSectionsEditorModel(scope: .home),
    ]
    @State private var libraries: [Library] = []
    @State private var librariesError: String?
    @State private var loadedSectionsByScope: [ProfileSectionsScope: [ResolvedSection]] = [:]
    @State private var librariesLoadGeneration = 0
    @State private var artworkLoadGeneration: [ProfileSectionsScope: Int] = [:]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    private var activeEditor: HomeSectionsEditorModel? {
        editors[selectedScope]
    }

    private var activePageTitle: String? {
        guard case .library(let id) = selectedScope else { return nil }
        return libraries.first(where: { $0.id == id })?.name
    }

    private var activeLoadedSections: [ResolvedSection] {
        if let sections = loadedSectionsByScope[selectedScope] {
            return sections
        }
        if case .home = selectedScope {
            return (ResponseCache.shared.get(CacheKey.homeSections) as SectionsResponse?)?.sections ?? []
        }
        return []
    }

    var body: some View {
        VStack(spacing: 0) {
            if !libraries.isEmpty {
                pageSwitcherBar
            } else if let librariesError {
                HStack(spacing: 10) {
                    Label(librariesError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button(.commonRetry) {
                        Task { await loadLibrariesAndCurrentArtwork() }
                    }
                    .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            if let editor = activeEditor {
                IOSHomeCustomizeView(
                    editor: editor,
                    loadedSections: activeLoadedSections,
                    topInset: 0,
                    isStandaloneScreen: true,
                    pageTitle: activePageTitle,
                    beforeDone: { settledScope in
                        await settleOtherEditors(excluding: settledScope)
                    },
                    onFinishingChange: { isFinishingDone = $0 },
                    onDone: { dismiss() }
                )
            }
        }
        .siloPageBackground()
        .navigationTitle(Text(.homeCustomizeHomeScreen))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await loadLibrariesAndCurrentArtwork()
        }
    }

    private func selectScope(_ scope: ProfileSectionsScope) {
        guard !isFinishingDone else { return }
        if editors[scope] == nil {
            editors[scope] = HomeSectionsEditorModel(scope: scope)
        }
        scopeSelectionGeneration += 1
        selectedScope = scope
        Task { await loadArtwork(for: scope) }
    }

    private func settleOtherEditors(excluding currentScope: ProfileSectionsScope) async -> Bool {
        let startScopeGen = scopeSelectionGeneration
        for (scope, otherEditor) in editors where scope != currentScope {
            let settled = await otherEditor.waitForPendingSaves(
                acknowledgeFailureIf: { scopeSelectionGeneration == startScopeGen }
            )
            if !settled {
                if scopeSelectionGeneration == startScopeGen {
                    selectedScope = scope
                }
                return false
            }
        }
        return scopeSelectionGeneration == startScopeGen
    }

    private var pageSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                pagePill(
                    title: AppLanguage.string(.tabHome, locale: locale),
                    systemImage: "house.fill",
                    isSelected: selectedScope == .home
                ) {
                    selectScope(.home)
                }

                ForEach(libraries) { library in
                    let scope = ProfileSectionsScope.library(library.id)
                    pagePill(
                        title: library.name,
                        systemImage: librarySymbol(for: library),
                        isSelected: selectedScope == scope
                    ) {
                        selectScope(scope)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .disabled(isFinishingDone)
    }

    private func pagePill(
        title: String,
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSelected ? Color.black : Color.siloOnSurface)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule().fill(isSelected ? Color.white : Color.white.opacity(0.10))
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func librarySymbol(for library: Library) -> String {
        if library.isAudiobookLibrary { return "book.closed.fill" }
        if library.isSeriesLibrary { return "tv.fill" }
        return "film.stack.fill"
    }

    private func loadLibrariesAndCurrentArtwork() async {
        librariesLoadGeneration += 1
        let myGen = librariesLoadGeneration
        let startIdentity = SeekIntervalPreferences.activeRequestIdentity()
        librariesError = nil
        async let homeArtwork: Void = loadArtwork(for: .home)
        for attempt in 0..<3 {
            let startToken = ResponseCache.shared.writeToken
            do {
                let response = try await StartupContentPrefetcher.fetchUserLibraries(reusingRecent: false)
                guard !Task.isCancelled,
                      librariesLoadGeneration == myGen,
                      SeekIntervalPreferences.activeRequestIdentity() == startIdentity else { break }
                if ResponseCache.shared.wasInvalidated(CacheKey.userLibraries, after: startToken) {
                    if attempt < 2 { continue }
                    if libraries.isEmpty {
                        librariesError = AppLanguage.string(.statusErrorGeneric, locale: locale)
                    }
                    break
                }
                libraries = response.libraries
                librariesError = nil
                break
            } catch {
                guard !(error is CancellationError),
                      !Task.isCancelled,
                      librariesLoadGeneration == myGen,
                      SeekIntervalPreferences.activeRequestIdentity() == startIdentity else { break }
                if ResponseCache.shared.wasInvalidated(CacheKey.userLibraries, after: startToken) {
                    if attempt < 2 { continue }
                    if libraries.isEmpty {
                        librariesError = AppLanguage.string(.statusErrorGeneric, locale: locale)
                    }
                    break
                }
                librariesError = ErrorState(error).message
                break
            }
        }
        await homeArtwork
    }

    private func loadArtwork(for scope: ProfileSectionsScope) async {
        if loadedSectionsByScope[scope] != nil { return }
        let myGen = (artworkLoadGeneration[scope] ?? 0) + 1
        artworkLoadGeneration[scope] = myGen
        let startIdentity = SeekIntervalPreferences.activeRequestIdentity()
        let cacheKey: String = switch scope {
        case .home: CacheKey.homeSections
        case .library(let libraryId): CacheKey.librarySections(libraryId)
        }
        for _ in 0..<2 {
            let startToken = ResponseCache.shared.writeToken
            let sections: [ResolvedSection]?
            switch scope {
            case .home:
                if let cached: SectionsResponse = ResponseCache.shared.get(CacheKey.homeSections) {
                    sections = cached.sections
                } else {
                    sections = (try? await SiloAPI.shared.homeSections())?.response.sections
                }
            case .library(let libraryId):
                if let cached: SectionsResponse = ResponseCache.shared.get(CacheKey.librarySections(libraryId)) {
                    sections = cached.sections
                } else {
                    sections = (try? await SiloAPI.shared.librarySections(libraryId: libraryId))?.response.sections
                }
            }
            guard !Task.isCancelled,
                  artworkLoadGeneration[scope] == myGen,
                  SeekIntervalPreferences.activeRequestIdentity() == startIdentity else { return }
            guard let sections else { return }
            if !ResponseCache.shared.wasInvalidated(cacheKey, after: startToken) {
                loadedSectionsByScope[scope] = sections
                return
            }
        }
    }
}
#endif
