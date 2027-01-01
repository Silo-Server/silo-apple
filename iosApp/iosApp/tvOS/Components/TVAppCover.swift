#if os(tvOS)
import SwiftUI
import UIKit

extension View {
    /// Shows a screen of the whole app, which owns focus and every press while
    /// it is up: over the page, the top bar, and whatever panel or menu is open.
    /// Focus is back where it was when it goes, as with `tvFocusCover`.
    ///
    /// It has a window of its own. `tvFocusCover` and the players are both
    /// presented by the page, and SwiftUI drops a player that is asked for while
    /// another cover still comes up. This one is up just when a player is due.
    ///
    /// It inherits only the locale and the layout direction.
    func tvAppCover<Cover: View>(isPresented: Bool, @ViewBuilder content: () -> Cover) -> some View {
        background {
            TVAppCoverHost(cover: isPresented ? content() : nil)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

private struct TVAppCoverHost<Cover: View>: UIViewRepresentable {
    let cover: Cover?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let anchor = UIView()
        context.coordinator.anchor = anchor
        return anchor
    }

    func updateUIView(_ view: UIView, context: Context) {
        let environment = context.environment
        context.coordinator.show(cover.map {
            AnyView($0.environment(\.locale, environment.locale).environment(\.layoutDirection, environment.layoutDirection))
        })
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.show(nil)
    }

    @MainActor
    final class Coordinator {
        weak var anchor: UIView?
        private var cover: AnyView?
        private var window: UIWindow?
        private weak var covered: UIWindow?

        func show(_ cover: AnyView?) {
            self.cover = cover
            // Not from inside a SwiftUI update.
            DispatchQueue.main.async { [self] in update() }
        }

        private func update() {
            guard let cover else {
                guard let window else { return }
                self.window = nil
                window.isHidden = true
                window.rootViewController = nil
                covered?.makeKey()
                return
            }
            if let host = window?.rootViewController as? UIHostingController<AnyView> {
                host.rootView = cover
            } else if let page = anchor?.window, let scene = page.windowScene {
                let window = UIWindow(windowScene: scene)
                window.windowLevel = page.windowLevel + 1
                window.rootViewController = UIHostingController(rootView: cover)
                self.window = window
                covered = scene.keyWindow ?? page
                window.makeKeyAndVisible()
            }
        }
    }
}
#endif
