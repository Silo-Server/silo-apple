#if !os(tvOS)
import SwiftUI

/// The series action row's Download control. The page opens
/// `SeriesDownloadSheet` from it, which downloads once or monitors the
/// series.
struct SeriesDownloadButton: View {
    /// The series is auto-downloaded; the glyph fills.
    let isMonitored: Bool
    let action: () -> Void

    /// Filled, borderless circle over a caption, matching
    /// `PhoneLabeledAction`'s metrics.
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: isMonitored ? "arrow.down.circle.fill" : "arrow.down.to.line")
                    .font(.system(size: 19, weight: .regular))
                    .foregroundColor(Color.siloOnSurface)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(Color.white.opacity(isMonitored ? 0.18 : 0.10)))
                Text(.audiobookDetailDownload)
                    .siloScaledFont(size: 10, weight: .medium, relativeTo: .caption2)
                    .foregroundColor(Color.siloOnSurface.opacity(isMonitored ? 0.92 : 0.6))
                    .phoneActionCaption()
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.audiobookDetailDownload))
        .accessibilityValue(isMonitored ? Text(.downloadsMonitorStatusMonitoring) : Text(verbatim: ""))
    }
}
#endif
