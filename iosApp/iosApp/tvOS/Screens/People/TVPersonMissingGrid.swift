#if os(tvOS)
import SwiftUI

/// Request cards in `TVCatalogGrid`'s rows, asking for the next page a few
/// rows before the end (`PersonMissingTitlesModel.asksForNextPage`).
struct TVPersonMissingGrid: View {
    let items: [PersonMissingTitle]
    let hasMore: Bool
    let onNearEnd: () -> Void
    let card: (PersonMissingTitle, CGFloat) -> RequestMediaCard

    @State private var uiCustomization = UICustomizationPreferences.shared

    private let columnSpacing: CGFloat = 40
    private let rowSpacing: CGFloat = 48

    /// The library grid's columns and poster size, so both views line up.
    private var columnCount: Int {
        AdaptiveColumns.tvPosterCount(standardCount: 6, posterSize: uiCustomization.cardPresentation.posterSize)
    }

    private var cardWidth: CGFloat {
        SiloTheme.posterCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    var body: some View {
        TVCatalogGridRows(
            items: items,
            columnCount: columnCount,
            columnSpacing: columnSpacing,
            rowSpacing: rowSpacing
        ) { index, title in
            card(title, cardWidth)
                .onAppear { onCardAppear(index: index) }
        }
        .focusSection()
    }

    private func onCardAppear(index: Int) {
        guard PersonMissingTitlesModel.asksForNextPage(
            atIndex: index, itemCount: items.count, columnCount: columnCount, hasMore: hasMore
        ) else { return }
        onNearEnd()
    }
}
#endif
