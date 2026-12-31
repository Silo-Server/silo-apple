#if os(tvOS)
import SwiftUI

// MARK: - Stats pane

struct HUDStatsPane: View {
    let stats: PlaybackStats

    private static let topAnchor = "stats.top"
    private static let bottomAnchor = "stats.bottom"

    var body: some View {
        HUDScrollablePane(
            accessibilityLabel: .playerStatsTitle,
            scrollTargetIDs: scrollTargetIDs,
            maxHeight: 620
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topAnchor)
                PlaybackStatsPanel(
                    stats: stats,
                    usesTVTypography: true,
                    usesTwoColumnLayout: true
                )
                // The last line clears the edge it scrolls to.
                Color.clear.frame(height: 12).id(Self.bottomAnchor)
            }
        }
    }

    /// Include both ends so Up reaches the first rows and Down can show
    /// the tail of a section taller than the viewport.
    private var scrollTargetIDs: [String] {
        var ids: [String] = [Self.topAnchor]
        if !stats.engineRows.isEmpty {
            ids.append(PlaybackStatsPanel.engineSectionID)
        }
        ids.append(Self.bottomAnchor)
        return ids
    }
}
#endif
