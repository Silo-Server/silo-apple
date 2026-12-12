import UIKit
import XCTest

@MainActor
func makeTestWindow(frame: CGRect) throws -> UIWindow {
    let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
        "The test host needs a connected window scene."
    )
    let window = UIWindow(windowScene: scene)
    window.frame = frame
    return window
}
