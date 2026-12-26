import SwiftUI

/// List of recently watched items from the user's history.
struct HistoryView: View {
    @State private var viewModel = HistoryViewModel()
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            if !viewModel.items.isEmpty {
                gridContent
            } else if let error = viewModel.error {
                ErrorView(state: error, onRetry: { Task { await viewModel.load(reset: true) } })
            } else if viewModel.isLoading {
                // tvOS: this is a pushed destination, so the top menu bar
                // isn't there to hold focus — without a focusable element
                // the remote goes dead until the grid renders.
                Color.clear
                #if os(tvOS)
                    .focusable()
                #endif
            } else {
                EmptyStateView(
                    icon: "clock",
                    title: AppLanguage.string(.personalHistoryEmpty, locale: locale),
                    subtitle: AppLanguage.string(.personalHistoryEmptyBody, locale: locale)
                )
            }
        }
        .siloPageBackground()
        .navigationTitle(Text(.personalHistoryTitle))
        .siloNavigationTitleDisplayMode(.large)
        .task {
            await viewModel.load(reset: true, keepsPlace: true)
        }
        .refreshable {
            await viewModel.load(reset: true)
        }
    }

    private var gridContent: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: SiloTheme.padding) {
                Text(viewModel.countLabel)
                    .font(.siloCaption)
                    .foregroundColor(.siloSecondaryText)

                #if os(tvOS)
                TVCatalogGrid(
                    items: viewModel.items,
                    isLoading: viewModel.isLoading,
                    hasMore: viewModel.hasMore,
                    onItemTap: { item in
                        router.navigate(to: .itemDetail(browseItem: item))
                    },
                    onNearEnd: { _ in Task { await viewModel.load(reset: false) } }
                )
                #else
                CatalogGrid(
                    items: viewModel.items,
                    isLoading: viewModel.isLoading,
                    hasMore: viewModel.hasMore,
                    onItemTap: { item in
                        router.navigate(to: .itemDetail(browseItem: item))
                    },
                    onLoadMore: {
                        Task { await viewModel.load(reset: false) }
                    }
                )
                #endif
            }
            .padding(.horizontal, SiloTheme.padding)
            .padding(.top, SiloTheme.smallPadding)
            .padding(.bottom, SiloTheme.largePadding)
        }
    }
}
