import SwiftUI

/// Lays out one line of text as the player would on this screen, out of
/// sight, so `measurement` holds the player's own height for a preset. The
/// film is taken to be widescreen, and a phone to stay the way it is held.
struct SubtitlePlayerSample: View {
    let appearance: SubtitleAppearance
    let placement: SubtitlePlacement
    let measurement: SubtitleStackMeasurement

    #if !os(macOS)
    @State private var screen: WindowGeometry?
    #endif

    var body: some View {
        #if os(macOS)
        // Settings has a window of its own, so the player's is not known.
        sample(on: CGSize(width: 1280, height: 720), insets: SubtitleInsets())
        #else
        WindowGeometryReader { screen = $0 }
            .overlay {
                if let screen { sample(on: screen) }
            }
        #endif
    }

    #if !os(macOS)
    private func sample(on screen: WindowGeometry) -> some View {
        typealias Surface = PlayerSurfaceLayout<EmptyView, EmptyView>
        let frame = Surface.playingFrame(
            in: screen.size, insets: screen.insets, fitsSafeArea: PlayerSettings.shared.videoGravity == .fit
        )
        return sample(
            on: frame.size, insets: Surface.subtitleInsets(of: frame, in: screen.size, insets: screen.insets)
        )
    }
    #endif

    private func sample(on surface: CGSize, insets: SubtitleInsets) -> some View {
        let bounds = CGRect(origin: .zero, size: surface)
        let textRect = PlayerSettings.shared.videoGravity == .fit ? SubtitlePane.widescreen(in: surface) : bounds
        let style = AetherSubtitleRenderStyle(appearance: appearance)
        return SubtitleStackLayout(
            pane: SubtitlePane(player: surface, insets: insets),
            textRect: textRect, placement: placement, measurement: measurement
        ) {
            style.decorated(
                style.plainText(AppLanguage.string(.playerSubtitlesMoveSample), videoRect: textRect), videoRect: textRect
            )
        }
        .frame(width: surface.width, height: surface.height)
        .environment(\.layoutDirection, .leftToRight)
        .hidden()
    }
}

#if !os(macOS)
private struct WindowGeometry: Equatable {
    let size: CGSize
    let insets: EdgeInsets
}

/// The window's own size and safe area. Settings' bars and columns add to the
/// safe area SwiftUI reports, and the player has none of them.
private struct WindowGeometryReader: UIViewRepresentable {
    let onChange: (WindowGeometry) -> Void

    func makeUIView(context: Context) -> ReaderView { ReaderView() }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ReaderView: UIView {
        var onChange: ((WindowGeometry) -> Void)?
        private var reported: WindowGeometry?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        /// After the layout pass, which may not change the state it reads.
        func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window else { return }
                let insets = window.safeAreaInsets
                let geometry = WindowGeometry(size: window.bounds.size, insets: EdgeInsets(
                    top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right
                ))
                guard geometry != reported else { return }
                reported = geometry
                onChange?(geometry)
            }
        }
    }
}
#endif
