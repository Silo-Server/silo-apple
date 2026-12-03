#if os(iOS)
import CarPlay
import UIKit

/// The CarPlay scene. Silo is a CarPlay audio app: the car can connect it
/// with no phone window at all, so everything it needs (session restore,
/// the player, downloads) comes from app-wide owners, never from the
/// phone's `ContentView`.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CarPlayController?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        MainActor.assumeIsolated {
            let controller = CarPlayController(
                interfaceController: interfaceController,
                displayScale: interfaceController.carTraitCollection.displayScale
            )
            self.controller = controller
            controller.connect()
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        MainActor.assumeIsolated {
            controller?.disconnect()
            controller = nil
        }
    }
}
#endif
