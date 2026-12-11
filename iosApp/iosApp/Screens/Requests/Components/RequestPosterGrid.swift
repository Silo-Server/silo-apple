import SwiftUI

#if !os(tvOS)
/// Request cards in library search's grid (`CatalogGrid`): the shared
/// phone/pad column counts, 8pt gutters, and posters that fill their column.
/// The hub's search results and a Discover row's See all page use it.
/// The person page's Not in library view draws its own cards in it.
struct RequestPosterGrid<Item: Identifiable, Card: View>: View {
    let results: [Item]
    /// Quiet placeholders in the same cells instead of results, while loading.
    var placeholderCount: Int = 0
    /// Called when the last card appears, to load the next page.
    var onReachEnd: (() -> Void)? = nil
    /// One card at the cell's width.
    @ViewBuilder let card: (Item, CGFloat) -> Card

    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var gridWidth: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static var gridSpacing: CGFloat { 8 }
    private static var gridRowSpacing: CGFloat { 12 }

    #if os(iOS)
    private var metrics: BrowseGridMetrics {
        BrowseGridMetrics.resolve(
            containerWidth: gridWidth,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass,
            dynamicTypeSize: dynamicTypeSize,
            posterSize: uiCustomization.cardPresentation.posterSize,
            forcesThreeColumnsOnPhone: false
        )
    }
    #endif

    private var columns: [GridItem] {
        #if os(iOS)
        metrics.columns
        #else
        AdaptiveColumns.posters(
            for: horizontalSizeClass,
            posterSize: uiCustomization.cardPresentation.posterSize,
            spacing: Self.gridSpacing
        )
        #endif
    }

    private var cardWidth: CGFloat {
        #if os(macOS)
        // The Mac grid is one adaptive column that repeats to fit, so the
        // column count says nothing about the cell. Work the cell out the
        // way the grid does. Before the first measurement the fit is nil
        // and the card takes the cell's minimum width.
        let minimumWidth = SiloTheme.posterCardWidth * uiCustomization.cardPresentation.posterSize.scale
        return AdaptiveColumns.widthFittedPosters(
            containerWidth: gridWidth,
            minimumCardWidth: minimumWidth,
            spacing: Self.gridSpacing,
            minimumColumns: 1
        )?.cardWidth ?? minimumWidth
        #else
        return metrics.cardWidth
        #endif
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: Self.gridRowSpacing) {
            if placeholderCount > 0 {
                ForEach(0..<placeholderCount, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 7) {
                        RequestsSkeleton.block(
                            width: cardWidth,
                            height: cardWidth * (SiloTheme.posterCardHeight / SiloTheme.posterCardWidth),
                            cornerRadius: SiloTheme.cornerRadius
                        )
                        RequestsSkeleton.bar(width: cardWidth * 0.7, height: 10, opacity: 0.14)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                ForEach(results) { result in
                    card(result, cardWidth)
                        .frame(maxWidth: .infinity)
                        .onAppear {
                            if result.id == results.last?.id { onReachEnd?() }
                        }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard abs(width - gridWidth) >= 0.5 else { return }
            gridWidth = width
        }
        .accessibilityHidden(placeholderCount > 0)
    }
}

extension RequestPosterGrid where Item == RequestMediaResult, Card == RequestResultGridCard {
    /// Discovery results that open their request (or library item) on tap.
    init(results: [RequestMediaResult], placeholderCount: Int = 0, onReachEnd: (() -> Void)? = nil) {
        self.init(results: results, placeholderCount: placeholderCount, onReachEnd: onReachEnd) { result, width in
            RequestResultGridCard(result: result, width: width)
        }
    }
}

struct RequestResultGridCard: View {
    let result: RequestMediaResult
    let width: CGFloat
    @Environment(AppRouter.self) private var router

    var body: some View {
        RequestMediaCard(result: result, onTap: { router.openRequestResult(result) })
            .cardWidth(width)
    }
}
#endif
