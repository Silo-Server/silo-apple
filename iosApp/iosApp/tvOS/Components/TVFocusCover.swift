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
    /// The overlay handles Menu itself (`onExitCommand`). It inherits only
    /// the locale and layout direction; pass it any model it needs.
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
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Overlay
    ) -> some View {
        background {
            TVFocusCoverHost(
                itemId: isPresented ? AnyHashable(true) : nil,
                overlay: isPresented ? content() : nil,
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
    let onDismiss: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        let environment = context.environment
        context.coordinator.onDismiss = onDismiss
        context.coordinator.show(
            itemId,
            overlay.map {
                AnyView(
                    TVFocusCoverContent(content: $0)
                        .id(itemId)
                        .environment(\.locale, environment.locale)
                        .environment(\.layoutDirection, environment.layoutDirection)
                )
            }
        )
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.onDismiss = nil
        coordinator.show(nil, nil)
    }

    @MainActor
    final class Coordinator {
        var onDismiss: (() -> Void)?
        private var overlay: AnyView?
        private var controller: UIHostingController<AnyView>?
        private var isUpdateScheduled = false

        func show(_ itemId: AnyHashable?, _ overlay: AnyView?) {
            self.overlay = itemId == nil ? nil : overlay
            if let controller, let overlay = self.overlay {
                controller.rootView = overlay
            } else {
                scheduleUpdate()
            }
        }

        /// UIKit can't present or dismiss from inside a SwiftUI update.
        private func scheduleUpdate() {
            guard !isUpdateScheduled, (overlay == nil) != (controller == nil) else { return }
            isUpdateScheduled = true
            DispatchQueue.main.async { [self] in
                isUpdateScheduled = false
                update()
            }
        }

        private func update() {
            if let overlay, controller == nil {
                guard let presenting = TVFocusSystemProbe.topViewController() else { return }
                // Another screen is on its way in or out. Wait for it.
                guard !presenting.isBeingPresented, !presenting.isBeingDismissed else {
                    scheduleUpdate()
                    return
                }
                let controller = UIHostingController(rootView: overlay)
                controller.view.backgroundColor = .clear
                controller.modalPresentationStyle = .overFullScreen
                self.controller = controller
                presenting.present(controller, animated: false)
            } else if overlay == nil, let controller {
                self.controller = nil
                // Ask the presenter: a controller that has presented another,
                // such as a picker over a dialog, dismisses only that one.
                (controller.presentingViewController ?? controller)
                    .dismiss(animated: false) { [self] in onDismiss?() }
            }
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
