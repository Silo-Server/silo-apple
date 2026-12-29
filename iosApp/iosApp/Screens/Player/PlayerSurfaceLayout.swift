#if !os(macOS)
import SwiftUI

/// Next Up supplies geometry, never another video view. Moving a shared
/// AVPlayerLayer between two representables lets an outgoing view steal or
/// detach the incoming view's picture during a SwiftUI transition.
struct PlayerPreviewBoundsKey: PreferenceKey {
    struct Value {
        var bounds: Anchor<CGRect>?
        var viewport: Anchor<CGRect>?
        var actions: Anchor<CGRect>?
    }

    static var defaultValue: Value { Value() }

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.bounds = next.bounds ?? value.bounds
        value.viewport = next.viewport ?? value.viewport
        value.actions = next.actions ?? value.actions
    }
}

struct PlayerSurfaceLayout<Surface: View, Content: View>: View {
    let isPreview: Bool
    /// Fit keeps the picture clear of the Dynamic Island and notch, which a
    /// scope-width video would otherwise run under. Fill and Stretch use the
    /// whole screen, and the black backdrop always does.
    var fitsSafeArea = false
    @ViewBuilder let surface: () -> Surface
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.playerTabletopLayout) private var tabletopLayout
    #endif

    var body: some View {
        content()
            .overlayPreferenceValue(PlayerPreviewBoundsKey.self) { geometry in
                // A reader that ignores the safe area reports zero insets, so
                // the outer one supplies them.
                GeometryReader { safeArea in
                    let insets = safeArea.safeAreaInsets
                    GeometryReader { proxy in
                        let playing = Self.playingFrame(
                            in: proxy.size, insets: insets, fitsSafeArea: fitsSafeArea, foldY: foldY(in: proxy)
                        )
                        let frame = isPreview ? geometry.bounds.map { proxy[$0] } ?? playing : playing
                        let subtitleInsets = isPreview ? SubtitleInsets()
                            : Self.subtitleInsets(of: frame, in: proxy.size, insets: insets, foldY: foldY(in: proxy))
                        // Moved subtitles go on above and below the picture.
                        let drawn = CGRect(
                            x: playing.minX, y: playing.minY + subtitleInsets.top, width: playing.width,
                            height: playing.height - subtitleInsets.top - subtitleInsets.bottom
                        )
                        let viewport = isPreview ? geometry.viewport.map { proxy[$0] } ?? playing : drawn
                        // One structural identity in both modes. Only geometry changes;
                        // expansion must not load, seek, bind a second host, or resume.
                        surface()
                            .environment(\.subtitleInsets, subtitleInsets)
                            .frame(width: frame.width, height: frame.height)
                            .clipShape(SurfaceShape(
                                cornerRadius: isPreview ? 8 : 0, top: subtitleInsets.top, bottom: subtitleInsets.bottom
                            ))
                            .overlay {
                                RoundedRectangle(cornerRadius: isPreview ? 8 : 0)
                                    .stroke(.white.opacity(isPreview ? 0.16 : 0), lineWidth: 1)
                            }
                            .shadow(color: .black.opacity(isPreview ? 0.55 : 0), radius: isPreview ? 34 : 0, y: isPreview ? 18 : 0)
                            .position(x: frame.midX, y: frame.midY)
                            // Respect the original ScrollView's clipping even though
                            // the video itself is a persistent sibling of that view.
                            .mask {
                                Rectangle()
                                    .frame(width: viewport.width, height: viewport.height)
                                    .position(x: viewport.midX, y: viewport.midY)
                            }
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isPreview)
                    }
                    .ignoresSafeArea()
                }
                .allowsHitTesting(false)
                .accessibilityHidden(isPreview)
            }
    }

    /// Where subtitles can go around a picture in `frame`. The bottom of the
    /// screen is the fold in the tabletop posture.
    static func subtitleInsets(
        of frame: CGRect, in size: CGSize, insets: EdgeInsets, foldY: CGFloat? = nil
    ) -> SubtitleInsets {
        let bottom = min(max(foldY ?? size.height, 0), size.height)
        return SubtitleInsets(
            safe: coveredInsets(of: frame, in: size, insets: insets), top: -frame.minY, bottom: frame.maxY - bottom
        )
    }

    /// How far each safe-area inset reaches into `frame`. The sides match, so
    /// centred text stays centred on the picture.
    static func coveredInsets(of frame: CGRect, in size: CGSize, insets: EdgeInsets) -> EdgeInsets {
        let side = max(0, max(insets.leading, insets.trailing) - min(frame.minX, size.width - frame.maxX))
        return EdgeInsets(
            top: max(0, insets.top - frame.minY), leading: side,
            bottom: max(0, insets.bottom - (size.height - frame.maxY)), trailing: side
        )
    }

    /// The whole screen, or everything above the fold in the iPhone Duo's
    /// tabletop posture, less the sensor housing when `fitsSafeArea`.
    static func playingFrame(in size: CGSize, insets: EdgeInsets, fitsSafeArea: Bool, foldY: CGFloat? = nil) -> CGRect {
        var frame = CGRect(origin: .zero, size: size)
        #if os(iOS)
        if let foldY { frame.size.height = min(max(foldY, 0), frame.height) }
        guard fitsSafeArea else { return frame }
        // The Duo's status column protects controls. Mirroring it would
        // shrink the picture on both sides, so let video extend behind
        // the corner camera. Other phones still clear the notch or island.
        let hasStatusColumn = UIDevice.current.userInterfaceIdiom == .phone
            && StatusColumnLayout(safeArea: insets) != nil
        let side = hasStatusColumn ? 0 : max(insets.leading, insets.trailing)
        // Matching insets on opposite edges keep the picture centred. The top
        // inset is mirrored at the bottom in place of the home indicator's,
        // which may overlay video and would shrink landscape Fit for nothing.
        let vertical = min(insets.top, frame.height / 2)
        frame = frame.inset(by: UIEdgeInsets(top: vertical, left: side, bottom: vertical, right: side))
        #endif
        return frame
    }

    private func foldY(in proxy: GeometryProxy) -> CGFloat? {
        #if os(iOS)
        tabletopLayout.map { $0.videoMaxY - proxy.frame(in: .global).minY }
        #else
        nil
        #endif
    }
}

/// Cuts the picture and its subtitles, which can go beyond its top and bottom.
private struct SurfaceShape: Shape {
    var cornerRadius: CGFloat
    /// As in ``SubtitleInsets``.
    var top: CGFloat
    var bottom: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(cornerRadius, AnimatablePair(top, bottom)) }
        set { (cornerRadius, top, bottom) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: CGRect(
            x: rect.minX, y: rect.minY + top, width: rect.width, height: max(0, rect.height - top - bottom)
        ), cornerRadius: cornerRadius)
    }
}

#if os(iOS)
/// iOS keeps one vertical preview/actions stack through rotation.
struct PlayerNextUpMobileLayout<Preview: View, Panel: View>: View {
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let panel: (_ compact: Bool) -> Panel

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width > proxy.size.height
            PlayerNextUpStackLayout(compact: compact) {
                preview()
                panel(compact)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, compact ? 8 : 16)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// Measure the actual action panel first, then fit the preview above it.
/// Keeping the same stack and video anchor across sizes avoids reparenting
/// the playing surface or guessing how much room the text and buttons need.
struct PlayerNextUpStackLayout: Layout {
    var compact: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let panelWidth = min(bounds.width, compact ? 560 : 380)
        let panelSize = subviews[1].sizeThatFits(.init(width: panelWidth, height: nil))
        let gap: CGFloat = compact ? 8 : 16
        let availableHeight = max(0, bounds.height - panelSize.height - gap)
        let previewWidth = min(compact ? 280 : 300, bounds.width, availableHeight * 16 / 9)
        let previewHeight = previewWidth * 9 / 16
        let totalHeight = previewHeight + gap + panelSize.height
        let top = bounds.minY + max(0, (bounds.height - totalHeight) / 2)
        subviews[0].place(at: CGPoint(x: bounds.midX, y: top), anchor: .top,
                          proposal: .init(width: previewWidth, height: previewHeight))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: top + previewHeight + gap), anchor: .top,
                          proposal: .init(width: panelWidth, height: panelSize.height))
    }
}
#endif
#endif
