#if os(tvOS)
import SwiftUI
import UIKit

extension View {
    /// Shows an overlay that owns focus while it is up: a picker or a
    /// confirmation drawn over the page.
    ///
    /// Don't draw such an overlay in a `ZStack` over a disabled page: when it
    /// closes, focus lands on some other control before it can be sent back.
    /// Here the overlay has a view controller of its own. The page stays
    /// enabled, and the focus engine returns to the control that opened the
    /// overlay by itself, so callers write no focus on close.
    ///
    /// `fullScreenCover` isolates focus too, but Menu closes one through the
    /// system's animated dismissal, about a second with nothing focused.
    ///
    /// Present the next sheet or cover from `onDismiss`: until then this one
    /// is still up, and nothing else can be presented.
    ///
    /// The overlay belongs to its page. Whatever covers the page, such as a
    /// link that opens another one or a system dialog, hides it, and it shows
    /// again when the page is back on top.
    ///
    /// The overlay handles Menu itself (`onExitCommand`). It inherits only
    /// the locale, the layout direction and a channel menu's styling; pass it
    /// any model it needs.
    ///
    /// - Parameter givesWay: It closes by itself for a player, so it doesn't
    ///   count as something in the player's way (`SiloRemoteScreen`).
    func tvFocusCover<Item: Identifiable, Overlay: View>(
        item: Item?,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Overlay
    ) -> some View {
        background {
            TVFocusCoverHost(itemId: item.map { AnyHashable($0.id) }, overlay: item.map(content), onDismiss: onDismiss)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    func tvFocusCover<Overlay: View>(
        isPresented: Bool,
        givesWay: Bool = false,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Overlay
    ) -> some View {
        background {
            TVFocusCoverHost(
                itemId: isPresented ? AnyHashable(true) : nil,
                overlay: isPresented ? content() : nil,
                givesWay: givesWay,
                onDismiss: onDismiss
            )
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

private struct TVFocusCoverHost<Overlay: View>: UIViewRepresentable {
    let itemId: AnyHashable?
    let overlay: Overlay?
    var givesWay = false
    let onDismiss: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TVFocusCoverAnchor {
        let anchor = TVFocusCoverAnchor()
        context.coordinator.anchor = anchor
        anchor.onWindowChange = { [coordinator = context.coordinator] in coordinator.scheduleUpdate() }
        return anchor
    }

    func updateUIView(_ view: TVFocusCoverAnchor, context: Context) {
        let environment = context.environment
        context.coordinator.onDismiss = onDismiss
        context.coordinator.givesWay = givesWay
        context.coordinator.show(
            itemId,
            overlay.map {
                AnyView(
                    TVFocusCoverContent(content: $0)
                        .id(itemId)
                        .environment(\.locale, environment.locale)
                        .environment(\.layoutDirection, environment.layoutDirection)
                        .environment(\.isTVChannelMenu, environment.isTVChannelMenu)
                )
            }
        )
    }

    static func dismantleUIView(_ view: TVFocusCoverAnchor, coordinator: Coordinator) {
        coordinator.onDismiss = nil
        coordinator.show(nil, nil)
    }

    @MainActor
    final class Coordinator {
        var onDismiss: (() -> Void)?
        var givesWay = false
        weak var anchor: TVFocusCoverAnchor?
        private var overlay: AnyView?
        private var controller: TVOverlayHostingController<AnyView>?
        private var isUpdateScheduled = false
        private var isClosing = false

        func show(_ itemId: AnyHashable?, _ overlay: AnyView?) {
            let wasWanted = self.overlay != nil
            self.overlay = itemId == nil ? nil : overlay
            if wasWanted, self.overlay == nil, controller == nil {
                // Closed by its owner while something else had it hidden.
                DispatchQueue.main.async { [self] in
                    if self.overlay == nil, controller == nil, !isClosing { onDismiss?() }
                }
            }
            if let controller, let overlay = self.overlay {
                controller.rootView = overlay
            } else {
                scheduleUpdate()
            }
        }

        /// A page pushed over this one takes its views out of the window.
        private var visibleOverlay: AnyView? { anchor?.window == nil ? nil : overlay }

        /// UIKit can't present or dismiss from inside a SwiftUI update.
        func scheduleUpdate(after delay: TimeInterval = 0) {
            guard !isUpdateScheduled, (visibleOverlay == nil) != (controller == nil) else { return }
            isUpdateScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
                isUpdateScheduled = false
                update()
            }
        }

        private func update() {
            if let visibleOverlay, controller == nil {
                // Something else is on top, or on its way in or out. No event
                // says when it is gone: focus can be back on the page before
                // a closing player is. So look again shortly.
                guard let top = TVFocusSystemProbe.topViewController(),
                      !top.isBeingPresented, !top.isBeingDismissed,
                      anchor?.isDescendant(of: top.view) == true else {
                    scheduleUpdate(after: 0.05)
                    return
                }
                let controller = TVOverlayHostingController(rootView: visibleOverlay)
                controller.givesWay = givesWay
                controller.onClosed = { [weak self, weak controller] in
                    guard let self, let controller, self.controller === controller else { return }
                    self.controller = nil
                    if self.overlay == nil {
                        // Its owner closed it too, and is waiting to hear.
                        self.onDismiss?()
                    } else {
                        self.scheduleUpdate()
                    }
                }
                self.controller = controller
                top.present(controller, animated: false)
            } else if visibleOverlay == nil, let controller {
                self.controller = nil
                isClosing = true
                // Still wanted when only its page went away.
                let isClosedByOwner = overlay == nil
                // Ask the presenter: a controller that has presented another,
                // such as a picker over a dialog, dismisses only that one.
                (controller.presentingViewController ?? controller)
                    .dismiss(animated: false) { [self] in
                        isClosing = false
                        if isClosedByOwner { onDismiss?() }
                    }
            }
        }
    }
}

private final class TVFocusCoverAnchor: UIView {
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }
}

/// Hosts an overlay above the page, and reports when it closes. That can be
/// without its owner asking: SwiftUI closes whatever is up before it presents
/// a system dialog or the player.
final class TVOverlayHostingController<Content: View>: UIHostingController<Content> {
    var onClosed: (() -> Void)?
    var givesWay = false

    override init(rootView: Content) {
        super.init(rootView: rootView)
        view.backgroundColor = .clear
        modalPresentationStyle = .overFullScreen
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A long-press menu is drawn in the window before it is presented, and
        // that hand-over looks like a dismissal here. Ask once it is done.
        DispatchQueue.main.async { [self] in
            if presentingViewController == nil { onClosed?() }
        }
    }
}

private struct TVFocusCoverContent<Content: View>: View {
    let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false

    var body: some View {
        content
            // Never fully clear, so the engine can focus it from the start.
            .opacity(isShown || reduceMotion ? 1 : 0.02)
            .onAppear {
                withAnimation(.easeOut(duration: SiloTheme.fastDuration)) { isShown = true }
            }
    }
}
#endif
