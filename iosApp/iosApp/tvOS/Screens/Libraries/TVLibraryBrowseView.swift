#if os(tvOS)
import SwiftUI

/// Browse landing of a library tab (Skyline §6.2). Renders this library's
/// server-provided sections through `TVSkylineSectionFeed` — the exact same
/// layout component Home uses — so Movies / Series / Audiobooks are
/// identical to the Home page. The page respects the server's section API:
/// it shows exactly the sections `librarySections` returns, with no
/// client-injected shelves. The server's featured hero section is ignored on
/// TV surfaces (§9); the marquee passively previews whichever card holds
/// focus.
struct TVLibraryBrowseView: View {
    let library: Library
    var mediaScope: LibraryVideoScope? = nil
    /// Focus hand-down token from the shell — claims the first card of row 1
    /// on tab entry.
    var focusRequest: Int = 0
    /// Whether the top menu currently holds focus. Deferred focus claims are
    /// dropped while the user is up in the menu so data loads never yank
    /// focus.
    var isTopMenuFocused: Bool = false
    /// Boundary hand-up — Up from row 1 reaches the top bar.
    let onMoveUp: (() -> Void)?

    // MARK: - State

    @State private var sections: [ResolvedSection] = []
    @State private var isLoadingSections = true
    @State private var sectionsError: ErrorState? = nil
    @State private var scopeIncomplete = false
    @State private var loadGeneration = 0

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    // MARK: - Derived

    private var contentSections: [ResolvedSection] {
        sections.filter { !$0.isFeatured && $0.hasCards }
    }

    // MARK: - Body

    var body: some View {
        Group {
            if isLoadingSections && sections.isEmpty {
                TVFeedLoadingView.library(library.name, usesSquareCovers: library.isAudiobookLibrary)
                    .tvPageFocusOwner(
                        focusRequest: focusRequest,
                        isTopMenuFocused: isTopMenuFocused,
                        accessibilityLabel: AppLanguage.string(.libraryLoadingNamed(library.name), locale: locale),
                        onMoveUp: onMoveUp
                    )
            } else if let error = sectionsError, sections.isEmpty {
                ErrorView(state: error, onRetry: { Task { await loadContent() } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if contentSections.isEmpty {
                emptyHint
            } else {
                TVSkylineSectionFeed(
                    sections: contentSections,
                    libraryId: library.id,
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    onTopMenuFocusRequest: onMoveUp,
                    onItemTap: { destinationContentId, item, _ in
                        router.navigate(
                            to: .itemDetail(
                                destinationContentId: destinationContentId,
                                sectionItem: item,
                                libraryId: library.id
                            )
                        )
                    },
                    onExploreAll: { section in
                        router.navigate(to: .sectionCatalog(SectionCatalogTarget(
                            section, scope: .library(library.id), mediaScope: mediaScope
                        )))
                    }
                )
                .environment(\.browseMediaScope, mediaScope)
                .id(library.id)
            }
        }
        .overlay(alignment: .bottom) {
            if scopeIncomplete {
                Text(.libraryErrorSomeShelvesOpenBrowse)
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloOnSurface)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .siloGlass(in: Capsule())
                    .padding(.bottom, 24)
            }
        }
        .environment(\.browseLibraryId, library.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await loadContent() }
        // Re-read rows after a layout, collection, or watch-state change,
        // unless the notification names a different library.
        .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { note in
            if let targetLibraryId = note.userInfo?[HomeSectionsEditorModel.RefreshNotificationKey.libraryId] as? Int,
               targetLibraryId != library.id {
                return
            }
            Task { await loadContent() }
        }
    }

    private var emptyHint: some View {
        let title = AppLanguage.string(
            scopeIncomplete ? .libraryErrorSomeShelvesTitle
                : mediaScope != nil ? .libraryNoTitlesForTab : .libraryEmptyNamed(library.name),
            locale: locale
        )
        return EmptyStateView(
            icon: library.navigationIcon,
            title: title,
            subtitle: AppLanguage.string(mediaScope != nil ? .libraryNoTitlesForTabBody : .libraryEmptyNamedBody, locale: locale)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tvPageFocusOwner(
            focusRequest: focusRequest,
            isTopMenuFocused: isTopMenuFocused,
            accessibilityLabel: title,
            onMoveUp: onMoveUp
        )
    }

    // MARK: - Data

    private func loadContent() async {
        loadGeneration += 1
        let requestGeneration = loadGeneration
        defer {
            if requestGeneration == loadGeneration { isLoadingSections = false }
        }
        let scopedCacheKey = mediaScope.map { CacheKey.librarySections(library.id) + ".type-\($0.rawValue)" }
        if sections.isEmpty, let scopedCacheKey,
           let cached: (sections: [ResolvedSection], incomplete: Bool) = ResponseCache.shared.get(scopedCacheKey) {
            sections = cached.sections
            scopeIncomplete = cached.incomplete
        }
        if sections.isEmpty,
           let cached: SectionsResponse = ResponseCache.shared.get(CacheKey.librarySections(library.id)) {
            sections = cached.sections.map { row in
                guard let mediaScope else { return row }
                return mediaScope.section(row, items: row.items.filter { mediaScope.contains($0.type) })
            }
        }
        isLoadingSections = true
        sectionsError = nil
        // Captured before the read, so rows read before a watched change
        // cannot refill the cache it cleared.
        let writeToken = ResponseCache.shared.writeToken
        do {
            if let mediaScope {
                let read = try await StartupContentPrefetcher.fetchLibrarySectionsRead(libraryId: library.id)
                let visibleRows = read.response.sections.filter { !$0.isFeatured }
                let scoped = try await mediaScope.refillSections(visibleRows) { [libraryID = library.id] (row: ResolvedSection, cursor: APIv2CatalogContinuation?) in
                    guard await SiloAPI.shared.isCurrentOwner(read.auth) else { throw HTTPError.requestIdentityChanged }
                    let page: CatalogListPage
                    if let cursor { page = try await SiloAPI.shared.nextCatalogPage(cursor) }
                    else {
                        var query = APIv2CatalogQuery()
                        query.source = "section"; query.scope = "library"
                        query.libraryId = String(libraryID); query.sectionId = row.id; query.limit = 100
                        page = try await SiloAPI.shared.catalogPage(query)
                    }
                    guard await SiloAPI.shared.isCurrentOwner(read.auth) else { throw HTTPError.requestIdentityChanged }
                    return LibraryScopedPage(items: page.response.items.map { SectionItem(browseItem: $0) },
                                             next: page.continuation, startsOver: page.startsOver)
                }
                guard await SiloAPI.shared.isCurrentOwner(read.auth) else { throw HTTPError.requestIdentityChanged }
                guard requestGeneration == loadGeneration, !Task.isCancelled else { return }
                sections = scoped.map(\.section)
                scopeIncomplete = scoped.contains { $0.incomplete }
                if let scopedCacheKey {
                    ResponseCache.shared.set((sections: sections, incomplete: scopeIncomplete),
                                             for: scopedCacheKey, fetchedAt: writeToken)
                }
            } else {
                let read = try await StartupContentPrefetcher.fetchLibrarySectionsRead(libraryId: library.id)
                guard await SiloAPI.shared.isCurrentOwner(read.auth) else { throw HTTPError.requestIdentityChanged }
                guard requestGeneration == loadGeneration, !Task.isCancelled else { return }
                sections = read.response.sections
            }
        } catch {
            guard requestGeneration == loadGeneration, !Task.isCancelled else { return }
            if error is CancellationError { return }
            if case HTTPError.requestIdentityChanged = error { sections = [] }
            if case HTTPError.authorityChanged = error { sections = [] }
            sectionsError = ErrorState(error)
            scopeIncomplete = mediaScope != nil && !sections.isEmpty
        }
    }
}

/// First frame of a Skyline feed. The loading label and row match the page
/// that will replace the placeholder, which owns focus until content arrives.
/// An audiobook library's rows hold square covers, and the marquee frames
/// the focused cover in the top-right corner.
enum TVFeedLoadingView: View {
    case library(String, usesSquareCovers: Bool)
    case requests

    private var usesSquareCovers: Bool {
        if case .library(_, usesSquareCovers: true) = self { return true }
        return false
    }

    private var loadingLabel: LocalizedStringResource {
        switch self {
        case .library(let name, _): .libraryLoadingNamed(name)
        case .requests: .requestsLoading
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.siloBackground

            LinearGradient(
                colors: [
                    Color.siloSurfaceElevated.opacity(0.72),
                    Color.siloBackground.opacity(0.88),
                    Color.siloBackground,
                ],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )

            VStack(alignment: .leading, spacing: 0) {
                marqueePlaceholder
                    .padding(.horizontal, SiloTheme.Skyline.safeAreaX)
                Spacer(minLength: 24)
                // The feed's rows start at the safe padding, a little left
                // of the marquee text.
                rowsPlaceholder
                    .padding(.horizontal, SiloTheme.safePadding)
            }
            .padding(.top, 188)
            .padding(.bottom, 34)
            // A row wider than the screen runs off the trailing edge, as the
            // feed's rows do; without the zero minimum it widens the page,
            // which then centers everything off the leading edge.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .topTrailing) {
            if usesSquareCovers { marqueeCoverPlaceholder }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        // No `allowsHitTesting(false)`: the caller makes this skeleton the
        // page's focus owner while sections load, and an empty hit-test
        // region would leave the focus engine with nothing to focus.
        .accessibilityElement(children: .ignore)
    }

    private var marqueePlaceholder: some View {
        VStack(alignment: .leading, spacing: 20) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.14))
                .frame(width: 520, height: 72)

            HStack(spacing: 14) {
                RequestsSkeleton.bar(width: 118, height: 22)
                RequestsSkeleton.bar(width: 82, height: 22)
                RequestsSkeleton.bar(width: 150, height: 22)
            }

            VStack(alignment: .leading, spacing: 13) {
                RequestsSkeleton.bar(width: 720, height: 18)
                RequestsSkeleton.bar(width: 610, height: 18)
            }

            HStack(spacing: 14) {
                ProgressView()
                    .controlSize(.regular)
                    .tint(.white)

                Text(loadingLabel)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.siloOnSurface.opacity(0.72))
            }
            .padding(.top, 4)
        }
    }

    private var rowPlaceholder: some View {
        VStack(alignment: .leading, spacing: 20) {
            RequestsSkeleton.bar(width: 300, height: 28)

            HStack(spacing: 40) {
                ForEach(0..<5, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.11))
                            .frame(width: 330, height: 186)

                        RequestsSkeleton.bar(width: 210, height: 16)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var rowsPlaceholder: some View {
        switch self {
        case .library:
            if usesSquareCovers { coverRowPlaceholder } else { rowPlaceholder }
        case .requests:
            RequestRailSkeleton(cardCount: 8, cardWidth: SiloTheme.Skyline.densePosterCardWidth)
        }
    }

    /// A row of square covers at the size the feed gives audiobook rows.
    private var coverRowPlaceholder: some View {
        let side = MediaCard.artworkSize(
            cardWidthOverride: SiloTheme.Skyline.denseCardWidth(for: .square),
            aspect: .square
        ).width
        return VStack(alignment: .leading, spacing: 20) {
            RequestsSkeleton.bar(width: 300, height: 28)

            HStack(spacing: 40) {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        RequestsSkeleton.block(width: side, height: side, cornerRadius: SiloTheme.cornerRadius, opacity: 0.11)
                        RequestsSkeleton.bar(width: side * 0.76, height: 16)
                        RequestsSkeleton.bar(width: side * 0.45, height: 14, opacity: 0.09)
                    }
                }
            }
        }
    }

    /// Where the marquee frames the focused audiobook's cover.
    private var marqueeCoverPlaceholder: some View {
        let size = TVRootHeroBackdrop.coverSize(for: .square)
        return RequestsSkeleton.block(
            width: size.width,
            height: size.height,
            cornerRadius: TVRootHeroBackdrop.coverCornerRadius,
            opacity: 0.08
        )
        .padding(.top, TVRootHeroBackdrop.coverTopInset)
        .padding(.trailing, TVRootHeroBackdrop.coverTrailingInset)
        .ignoresSafeArea()
    }

}
#endif
