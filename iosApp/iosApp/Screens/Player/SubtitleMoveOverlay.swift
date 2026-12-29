import SwiftUI

/// Shown over the bare picture while the viewer moves the subtitles. It takes
/// every drag, tap, key and remote press, so none reaches playback.
struct SubtitleMoveOverlay: View {
    let viewModel: PlayerViewModel
    let session: SubtitleMoveSession
    /// Set when the controls have their own area below the picture, as on a
    /// half-folded phone: the bar goes there and never covers text.
    var barStaysBelow = false

    #if os(macOS)
    @GestureState private var isDragging = false
    #elseif os(tvOS)
    @FocusState private var hasFocus: Bool
    #endif

    var body: some View {
        ZStack {
            #if os(tvOS)
            SubtitleMoveKeyView(
                label: AppLanguage.string(.playerSubtitlesMoveTitle),
                value: AppLanguage.string(session.label),
                onMove: session.move,
                onReset: session.reset,
                onDone: { viewModel.endMovingSubtitles() }
            )
            .focused($hasFocus)
            .ignoresSafeArea()
            .onAppear { hasFocus = true }
            #else
            dragSurface
            keys
            #endif
            SubtitleMoveBar(session: session, onDone: { viewModel.endMovingSubtitles() })
                .padding(Self.barPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: Self.barIsAbove(session, staysBelow: barStaysBelow) ? .top : .bottom)
        }
        #if !os(tvOS)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { viewModel.endMovingSubtitles() }
        #endif
    }

    /// The bar is in the half without the text.
    static func barIsAbove(_ session: SubtitleMoveSession, staysBelow: Bool) -> Bool {
        !staysBelow && !session.placement.isHigh
    }

    #if os(tvOS)
    private static let barPadding: CGFloat = 0
    #else
    private static let barPadding: CGFloat = 16

    private var dragSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .onTapGesture {}
            #if os(iOS)
            .gesture(SubtitleMoveDragGesture(onDrag: session.drag, onEnd: session.endDrag))
            #else
            .highPriorityGesture(
                DragGesture(minimumDistance: 2)
                    .updating($isDragging) { _, dragging, _ in dragging = true }
                    .onChanged { session.drag(by: $0.translation) }
            )
            // Also runs when the system cancels the drag.
            .onChange(of: isDragging) { _, dragging in
                if !dragging { session.endDrag() }
            }
            #endif
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var keys: some View {
        #if os(macOS)
        MacSubtitleMoveKeyMonitor(onMove: session.move) { viewModel.endMovingSubtitles() }
            .frame(width: 0, height: 0)
        #else
        SubtitleMoveKeyView(onMove: session.move) { viewModel.endMovingSubtitles() }
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
        #endif
    }
    #endif
}

#if os(iOS)
/// A drag by the first finger. `DragGesture` goes on with a second finger
/// where the first one was, which makes the text jump.
private struct SubtitleMoveDragGesture: UIGestureRecognizerRepresentable {
    let onDrag: (CGSize) -> Void
    let onEnd: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            let translation = recognizer.translation(in: recognizer.view)
            onDrag(CGSize(width: translation.x, height: translation.y))
        case .ended, .cancelled:
            onEnd()
        default:
            break
        }
    }
}
#endif

extension View {
    /// Keeps notices, which start at the top, in the half without the bar that
    /// moves subtitles.
    func besideSubtitleMoveBar(_ session: SubtitleMoveSession?, barStaysBelow: Bool = false) -> some View {
        VStack(spacing: 0) {
            if let session, SubtitleMoveOverlay.barIsAbove(session, staysBelow: barStaysBelow) {
                Color.clear
            }
            frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// Ends the move when something else takes the picture, and says when a move
/// could not be saved. On the player itself, which outlives the overlay.
struct SubtitleMoveSupervision: ViewModifier {
    let viewModel: PlayerViewModel
    /// Something the player shows in place of the picture's controls.
    let isInterrupted: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.subtitleMove != nil && (isInterrupted || !viewModel.canKeepMovingSubtitles)) { _, ends in
                if ends { viewModel.endMovingSubtitles(returnsToMenu: false) }
            }
            .onChange(of: viewModel.settings.subtitlePlaceFailures) { _, _ in
                viewModel.showSubtitlePlacementFailure()
            }
    }
}

/// Says outside the player that a change of the place could not be saved.
struct SubtitlePlaceFailureAlert: ViewModifier {
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onChange(of: PlayerSettings.shared.subtitlePlaceFailures) { _, _ in isPresented = true }
            .alert(Text(PlayerSettings.shared.subtitlePlaceFailureMessage), isPresented: $isPresented) {}
    }
}

/// The arrows, the current place, Reset and Done. A television only names the
/// remote's buttons.
struct SubtitleMoveBar: View {
    let session: SubtitleMoveSession
    let onDone: () -> Void

    var body: some View {
        #if os(tvOS)
        VStack(spacing: 6) {
            Text(session.label)
                .font(.system(size: 28, weight: .semibold))
                .monospacedDigit()
            Text(.playerSubtitlesMoveTvHint)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 34)
        .padding(.vertical, 18)
        .tvPlayerGlassPanel(isDialog: false)
        .accessibilityHidden(true)
        #else
        VStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    arrows
                    value
                    actions
                }
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        arrows
                        value
                    }
                    actions
                }
                VStack(spacing: 4) {
                    arrows
                    value
                    actions
                }
                VStack(spacing: 4) {
                    arrows
                    value.minimumScaleFactor(0.5)
                    resetButton
                    doneButton
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            Text(.playerSubtitlesMoveHint)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), tint: .black.opacity(0.38))
        // Larger text would take the half of the picture the subtitles are in.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        #endif
    }

    #if !os(tvOS)
    /// As wide as the longest place, or the arrows would slip from under the
    /// finger that taps them.
    private var value: some View {
        ZStack {
            ForEach(SubtitlePositionPreset.allCases, id: \.self) { preset in
                Text(preset.labelResource).hidden()
            }
            Text(Self.farthest(SubtitlePlace.xRange.lowerBound).label).hidden()
            Text(Self.farthest(SubtitlePlace.xRange.upperBound).label).hidden()
            Text(session.label)
        }
        .font(.callout.weight(.semibold))
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 4)
    }

    private static func farthest(_ shift: Int) -> SubtitlePlacement {
        SubtitlePlacement(preset: .bottom, place: SubtitlePlace(x: shift, y: SubtitlePlace.yRange.upperBound))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            resetButton
            doneButton
        }
        .buttonStyle(.bordered)
        .tint(.white)
        .fixedSize()
    }

    private var resetButton: some View {
        Button(.playerSubtitlesMoveReset) { session.reset() }
            .frame(minHeight: 44)
    }

    private var doneButton: some View {
        Button(.commonDone, action: onDone)
            .fontWeight(.semibold)
            .frame(minHeight: 44)
    }

    /// The directions are those of the picture, in every language.
    private var arrows: some View {
        HStack(spacing: 4) {
            arrow(.left, "arrow.left", .playerSubtitlesMoveLeft)
            arrow(.down, "arrow.down", .playerSubtitlesMoveDown)
            arrow(.up, "arrow.up", .playerSubtitlesMoveUp)
            arrow(.right, "arrow.right", .playerSubtitlesMoveRight)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func arrow(
        _ direction: SubtitleMoveSession.Direction, _ symbol: String, _ label: LocalizedStringResource
    ) -> some View {
        Button { session.move(direction) } label: {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.12), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .disabled(!session.canMove(direction))
        .opacity(session.canMove(direction) ? 1 : 0.35)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(session.label))
    }
    #endif
}
