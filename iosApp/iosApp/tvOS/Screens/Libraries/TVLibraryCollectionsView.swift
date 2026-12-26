#if os(tvOS)
import SwiftUI

/// `Collections` pill content of a library tab: a vertical grid of every
/// collection in the scoped library (Skyline §6.3). Pressing a card pushes
/// the existing collection detail screen.
struct TVLibraryCollectionsView: View {
    let library: Library
    var mediaScope: LibraryVideoScope? = nil
    /// Focus hand-down token from the shell — claims the first card on
    /// tab entry when this pill is the restored destination.
    var focusRequest: Int = 0
    /// Whether the top menu currently holds focus; deferred entry claims
    /// are dropped while the user is up in the menu.
    var isTopMenuFocused: Bool = false
    /// Boundary hand-up toward the pill row for the first visual grid row.
    let onMoveUp: (() -> Void)?

    @State private var collectionSections: [LibraryCollectionSection] = []
    @State private var isLoadingCollections = false
    @State private var hasLoadedCollections = false
    @State private var collectionsError: ErrorState?
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var gridWidth: CGFloat = 0

    @State private var hasPendingFocusClaim = false
    @State private var lastShellFocusRequest = 0
    @State private var contentFocusToken = 0

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @Namespace private var collectionsFocusNamespace

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 44, pinnedViews: []) {
                Color.clear
                    .frame(height: SiloTheme.Skyline.libraryContentTopInset)

                gridContent
            }
            .padding(.bottom, SiloTheme.largePadding)
        }
        .modifier(TVMenuEntryScroll(request: focusRequest, isTopMenuFocused: isTopMenuFocused, onReady: noteShellFocusRequest))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard collectionSections.isEmpty else { return }
            await loadCollections()
        }
        .onChange(of: collectionSections.isEmpty) { _, isEmpty in
            if !isEmpty, hasPendingFocusClaim {
                claimContentFocusIfReady()
            }
        }
        .onChange(of: collectionsError != nil) { _, hasError in
            if hasError, hasPendingFocusClaim {
                claimContentFocusIfReady()
            }
        }
        .onChange(of: isTopMenuFocused) { _, menuOwnsFocus in
            if menuOwnsFocus {
                hasPendingFocusClaim = false
                contentFocusToken = 0
            }
        }
        .onDisappear { hasPendingFocusClaim = false }
    }

    @ViewBuilder
    private var gridContent: some View {
        if let collectionsError {
            ErrorView(
                state: collectionsError,
                onRetry: { Task { await loadCollections() } },
                primaryFocusRequest: contentFocusToken,
                onMoveUpFromPrimary: onMoveUp
            )
            .frame(maxWidth: .infinity, minHeight: 400)
            .focusSection()
        } else if collectionSections.isEmpty {
            emptyContent
        } else {
            let firstSectionId = collectionSections.first?.id
            let columnCount = resolvedColumnCount

            VStack(alignment: .leading, spacing: 44) {
                ForEach(collectionSections) { section in
                    VStack(alignment: .leading, spacing: 20) {
                        if !section.name.isEmpty {
                            // §6.3 mono group header — same grammar as the
                            // cascade/dropdown section headers, at grid scale.
                            Text(section.name.uppercased())
                                .font(.system(
                                    size: SiloTheme.Skyline.collectionGridGroupHeaderSize,
                                    design: .monospaced
                                ))
                                .tracking(SiloTheme.Skyline.collectionGridGroupHeaderSize * 0.26)
                                .foregroundColor(.siloOnSurface.opacity(0.38))
                                .lineLimit(1)
                                .padding(.leading, SiloTheme.safePadding)
                        }
                        TVCatalogGridRows(
                            items: section.collections,
                            columnCount: columnCount,
                            columnSpacing: SiloTheme.Skyline.collectionGridColumnSpacing,
                            rowSpacing: SiloTheme.Skyline.collectionGridRowSpacing
                        ) { index, collection in
                            let isFirstSection = section.id == firstSectionId
                            let isFirstOverall = isFirstSection && index == 0
                            TVCollectionCard(
                                collection: collection,
                                prefersDefaultFocus: isFirstOverall,
                                defaultFocusNamespace: collectionsFocusNamespace,
                                focusRequest: isFirstOverall ? contentFocusToken : 0,
                                onMoveUp: isFirstSection && index < columnCount ? onMoveUp : nil,
                                showsItemCount: mediaScope == nil,
                                action: {
                                    router.navigate(to: .libraryCollection(
                                        libraryId: library.id,
                                        collectionId: collection.id,
                                        title: collection.name,
                                        kind: collection.kind,
                                        mediaScope: mediaScope
                                    ))
                                }
                            )
                        }
                        .padding(.horizontal, SiloTheme.safePadding)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) {
                max(0, $0.size.width - 2 * SiloTheme.safePadding)
            } action: { width in
                guard abs(width - gridWidth) >= 0.5 else { return }
                gridWidth = width
            }
            .focusScope(collectionsFocusNamespace)
            .focusSection()
        }
    }

    private var emptyContent: some View {
        ZStack {
            if !hasLoadedCollections {
                Color.clear
            } else {
                EmptyStateView(
                    icon: "square.stack",
                    title: AppLanguage.string(.collectionsEmpty, locale: locale),
                    subtitle: AppLanguage.string(.collectionsEmptyBody, locale: locale)
                )
            }
        }
        .frame(maxWidth: .infinity, minHeight: 400)
        .tvPageFocusOwner(
            focusRequest: focusRequest,
            isTopMenuFocused: isTopMenuFocused,
            accessibilityLabel: AppLanguage.string(hasLoadedCollections ? .collectionsEmpty : .libraryLoadingCollections, locale: locale),
            onMoveUp: onMoveUp
        )
    }

    // MARK: - Focus hand-down

    private func noteShellFocusRequest(_ request: Int) {
        guard request > 0, request != lastShellFocusRequest else { return }
        lastShellFocusRequest = request
        claimContentFocusIfReady()
    }

    private func claimContentFocusIfReady() {
        guard !isTopMenuFocused else {
            hasPendingFocusClaim = false
            return
        }
        guard collectionsError != nil || collectionSections.contains(where: { !$0.collections.isEmpty }) else {
            hasPendingFocusClaim = true
            return
        }
        hasPendingFocusClaim = false
        contentFocusToken = lastShellFocusRequest
    }

    // MARK: - Data

    private func loadCollections() async {
        guard !isLoadingCollections else { return }
        isLoadingCollections = true
        // Keep Retry mounted so a failed retry keeps its focus.
        defer { isLoadingCollections = false }
        do {
            let response = try await SiloAPI.shared.libraryCollections(libraryId: library.id)
            guard !Task.isCancelled else { return }
            collectionSections = response.resolvedSections.filter { !$0.collections.isEmpty }
            hasLoadedCollections = true
            collectionsError = nil
        } catch {
            guard !Task.isCancelled else { return }
            collectionsError = ErrorState(error)
        }
    }

    private var resolvedColumnCount: Int {
        let posterSize = uiCustomization.cardPresentation.posterSize
        let count = AdaptiveColumns.tvPosterCount(
            standardCount: SiloTheme.Skyline.collectionGridColumnCount, posterSize: posterSize
        )
        let minimumWidth = SiloTheme.posterCardWidth * posterSize.scale
        let fit = AdaptiveColumns.widthFittedPosters(
            containerWidth: gridWidth,
            minimumCardWidth: minimumWidth,
            spacing: SiloTheme.Skyline.collectionGridColumnSpacing,
            minimumColumns: 1
        )
        return min(count, fit?.columnCount ?? count)
    }
}

// MARK: - Collection card

/// Grid wrapper around `TVCollectionPosterCard` (§6.3) that carries the
/// Collections pill's focus machinery: the programmatic entry kick, the
/// first-row hand-up to the pill row, and the recycle guard. The visual
/// is the shared poster card; this struct owns only focus plumbing.
private struct TVCollectionCard: View {
    let collection: LibraryCollection
    var prefersDefaultFocus: Bool = false
    var defaultFocusNamespace: Namespace.ID? = nil
    /// Programmatic focus kick: when this becomes non-zero (the Collections
    /// pill was restored on tab entry) focus jumps to this card, since
    /// `prefersDefaultFocus` alone doesn't fire when the scope isn't being
    /// entered by the engine.
    var focusRequest: Int = 0
    /// Supplied to every card in the first visual grid row: Up returns focus
    /// to the pill row. Lower rows omit it so native grid movement still walks
    /// through every intervening collection row.
    var onMoveUp: (() -> Void)? = nil
    var showsItemCount = true
    let action: () -> Void

    /// Drives the programmatic entry kick through the poster card's external
    /// focus binding. A single-card binding keyed on the collection id is
    /// enough — only the first card is ever handed a non-zero token.
    @FocusState private var focusedId: String?
    /// Last hand-down token applied, so each token claims focus exactly once.
    /// The card lives in a lazy grid; without the guard, `onAppear` re-fires
    /// when the first card is recycled back into view on scroll-up and would
    /// yank focus away from the row the user was navigating.
    @State private var lastAppliedFocusRequest = 0

    var body: some View {
        TVCollectionPosterCard(
            collection: collection,
            action: action,
            showsItemCount: showsItemCount,
            prefersDefaultFocus: prefersDefaultFocus,
            defaultFocusNamespace: defaultFocusNamespace,
            focusBinding: $focusedId,
            focusContentId: collection.id
        )
        .onAppear { applyFocusRequest(focusRequest) }
        .onChange(of: focusRequest) { _, request in applyFocusRequest(request) }
        .modifier(TVCatalogFirstRowBoundary(onMoveUp: onMoveUp))
    }

    private func applyFocusRequest(_ request: Int) {
        guard request > 0, request != lastAppliedFocusRequest else { return }
        lastAppliedFocusRequest = request
        focusedId = collection.id
    }
}
#endif
