import SwiftUI

#if os(iOS)
extension SystemStatusBand {
    /// Landscape stacks the time over the connection ring; portrait sets
    /// them side by side in a pill.
    var isLandscape: Bool { statusFrame.height > statusFrame.width }
}
#endif

extension View {
    /// The font of a root page's title (Home, a library, For You, Calendar).
    /// Beside the open iPhone Duo's status area every root title takes one
    /// larger size, so the band reads the same on each page; elsewhere the
    /// title keeps `font`.
    func rootPageTitleFont(_ font: Font = .siloTitle) -> some View {
        modifier(RootPageTitleFont(font: font))
    }
}

private struct RootPageTitleFont: ViewModifier {
    let font: Font
    #if os(iOS)
    @Environment(\.systemStatusBand) private var band
    @ScaledMetric(relativeTo: .title) private var bandTitleSize: CGFloat = 26
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.font(band == nil ? font : .system(size: bandTitleSize, weight: .bold))
        #else
        content.font(font)
        #endif
    }
}
