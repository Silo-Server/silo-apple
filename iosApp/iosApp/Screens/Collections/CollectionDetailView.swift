import SwiftUI

/// Shows the items within a specific collection.
struct CollectionDetailView: View {
    let collectionId: String
    /// The collection's name, when the page that opened it knows it.
    var title: String? = nil

    @State private var viewModel = CollectionDetailViewModel()
    @State private var shuffleLauncher = ShuffleLauncher()
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            #if os(tvOS)
            if viewModel.items.isEmpty, let error = viewModel.error {
                ErrorView(state: error, onRetry: { Task { await viewModel.refresh(collectionId) } })
                    .siloPageBackground()
            } else {
                tvContent.id(collectionId)
            }
            #else
            if !viewModel.items.isEmpty {
                gridContent
            } else if let error = viewModel.error {
                ErrorView(state: error, onRetry: { Task { await viewModel.refresh(collectionId) } })
            } else if viewModel.isLoading {
                Color.clear
            } else {
                // Pinning and sharing apply to the collection, so keep them
                // reachable when it has no titles (for example, right after
                // its last title was removed).
                VStack(spacing: 0) {
                    actionBar(showsShuffle: false)
                    EmptyStateView(
                        icon: "square.stack",
                        title: AppLanguage.string(.collectionsEmptyItemsTitle, locale: locale),
                        subtitle: AppLanguage.string(.collectionsEmptyItemsHint, locale: locale)
                    )
                    .frame(maxHeight: .infinity)
                }
            }
            #endif
        }
        #if !os(tvOS)
        .siloPageBackground()
        .navigationTitle(title.map { Text($0) } ?? Text(.collectionsCollection))
        .siloNavigationTitleDisplayMode(.large)
        #endif
        .task {
            await viewModel.open(collectionId)
        }
        .refreshable {
            await viewModel.refresh(collectionId)
        }
        .onReceive(NotificationCenter.default.publisher(for: .collectionItemsDidChange)) { note in
            guard (note.object as? String) == collectionId else { return }
            Task { await viewModel.refresh(collectionId) }
        }
        .shuffleFailureAlert(shuffleLauncher)
    }

    #if os(tvOS)
    private var tvContent: some View {
        TVCollectionPage(
            title: title,
            countText: CollectionCount.text(
                loaded: viewModel.items.count, total: viewModel.total, hasMore: viewModel.hasMore, locale: locale
            ),
            items: viewModel.items,
            isEmpty: viewModel.items.isEmpty && !viewModel.isLoading && !viewModel.hasMore,
            emptySubtitle: AppLanguage.string(.collectionsEmptyItemsHint, locale: locale),
            shuffle: ShuffleFeatureStore.shared.supports(.userCollection)
                ? .init(isStarting: shuffleLauncher.isStarting) {
                    shuffleLauncher.start(ShuffleScopeRequest(kind: .userCollection, id: collectionId), router: router)
                }
                : nil,
            placement: CollectionPlacementModel(collectionId: collectionId, title: title, isUserCollection: true)
        ) {
            TVCatalogGrid(
                items: viewModel.items,
                isLoading: false,
                hasMore: viewModel.hasMore,
                onItemTap: { item in
                    router.navigate(to: .itemDetail(browseItem: item))
                },
                onNearEnd: { _ in Task { await viewModel.loadMore() } },
                cardWidth: TVCollectionLayout.cardWidth
            )
            NextPageRow(viewModel: viewModel)
        }
    }
    #else
    private func actionBar(showsShuffle: Bool) -> some View {
        HStack(spacing: 12) {
            if showsShuffle && ShuffleFeatureStore.shared.supports(.userCollection) {
                ShuffleButton(isStarting: shuffleLauncher.isStarting) {
                    shuffleLauncher.start(ShuffleScopeRequest(kind: .userCollection, id: collectionId), router: router)
                }
            }
            CollectionPinActionBar(
                collectionId: collectionId,
                title: title,
                isUserCollection: true
            )
            .id(collectionId)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SiloTheme.padding)
        .padding(.top, SiloTheme.smallPadding)
    }

    private var gridContent: some View {
        ScrollView {
            actionBar(showsShuffle: true)
            VStack(alignment: .leading, spacing: 0) {
                CatalogGrid(
                    items: viewModel.items,
                    isLoading: false,
                    hasMore: viewModel.hasMore,
                    forcesThreeColumnsOnPhone: true,
                    onItemTap: { item in
                        router.navigate(to: .itemDetail(browseItem: item))
                    },
                    onLoadMore: { Task { await viewModel.loadMore() } }
                )
                NextPageRow(viewModel: viewModel)
            }
            .padding(SiloTheme.padding)
        }
    }
    #endif
}

/// The row under the grid: a spinner while its next page loads, Retry once
/// that page failed. On Apple TV the spinner stays and asks again by itself.
/// The grids are passed `isLoading: false` and this row reads the model
/// instead, so loading a page doesn't redraw the cards twice.
private struct NextPageRow: View {
    let viewModel: CollectionDetailViewModel

    var body: some View {
        #if os(tvOS)
        // No Retry here: the arriving page would push the focused button off
        // the screen, and tvOS would move focus to a card further up.
        if viewModel.nextPageFailed || (viewModel.isLoading && viewModel.hasMore) {
            spinner.modifier(TVRetryWhileVisible(viewModel: viewModel))
        }
        #else
        if viewModel.nextPageFailed {
            Button(.commonRetry) {
                guard !viewModel.isLoading else { return }
                Task { await viewModel.loadMore() }
            }
            .siloSecondaryButton()
            .fixedSize()
            .padding()
            .frame(maxWidth: .infinity)
        } else if viewModel.isLoading && viewModel.hasMore {
            spinner
        }
        #endif
    }

    private var spinner: some View {
        ProgressView()
            .tint(.siloOnSurface)
            .padding()
            .frame(maxWidth: .infinity)
    }
}

#if os(tvOS)
/// Asks for a failed page again after 5, 10 and 20 seconds, then every 30,
/// while the view is on screen.
private struct TVRetryWhileVisible: ViewModifier {
    let viewModel: CollectionDetailViewModel

    @State private var isVisible = false
    /// An arriving page removes the row, so the next one starts at 5 again.
    @State private var seconds = 5

    func body(content: Content) -> some View {
        content
            .onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
            // Not keyed on `nextPageFailed`: asking changes it.
            .task(id: isVisible) {
                guard isVisible else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled, viewModel.nextPageFailed else { continue }
                    seconds = min(seconds * 2, 30)
                    // In its own task, so scrolling away doesn't cancel a page on its way.
                    await Task { await viewModel.loadMore() }.value
                }
            }
    }
}
#endif
