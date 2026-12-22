#if os(iOS)
import Darwin
import SwiftUI
import UIKit
import XCTest

/// The accessibility tree a SwiftUI view exposes in the unit-test host.
@MainActor
enum AccessibilityTree {
    /// SwiftUI only builds its accessibility tree once the app's
    /// accessibility runtime is on, which a plain unit-test host may not have
    /// done yet. This is the switch the AccessibilitySnapshot library flips.
    private static let setRuntimeEnabled: (@convention(c) (Bool) -> Void)? = {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(handle, "_AXSApplicationAccessibilitySetEnabled") else { return nil }
        typealias SetEnabled = @convention(c) (Bool) -> Void
        return unsafeBitCast(symbol, to: SetEnabled.self)
    }()

    /// Switch it off again when done, so later tests in the bundle do not run
    /// with SwiftUI accessibility trees active.
    static func setEnabled(_ enabled: Bool) {
        setRuntimeEnabled?(enabled)
    }

    /// Reads the labelled elements of `view` once one of them contains
    /// `marker`, while the view is still on screen: frames are gone after.
    static func read<Value>(
        _ view: some View, waitingFor marker: String, _ body: ([NSObject]) -> Value
    ) async throws -> Value {
        XCTAssertNotNil(setRuntimeEnabled, "Could not enable the accessibility runtime")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        var nodes: [NSObject] = []
        // Give the render a few passes after the marker shows up.
        var passesAfterMarker = 0
        for _ in 0..<40 {
            window.layoutIfNeeded()
            nodes = labelledNodes(window)
            if nodes.contains(where: { $0.accessibilityLabel?.contains(marker) == true }) {
                passesAfterMarker += 1
                if passesAfterMarker >= 5 { break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(passesAfterMarker, 0,
                             "Accessibility tree not exposed: \(nodes.compactMap(\.accessibilityLabel))")
        return body(nodes)
    }

    private static func labelledNodes(_ root: NSObject) -> [NSObject] {
        var nodes: [NSObject] = []
        var stack: [NSObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while let node = stack.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            // Asking for the count first makes a SwiftUI host build its tree;
            // reading `accessibilityElements` alone can come back empty.
            let count = node.accessibilityElementCount()
            if let label = node.accessibilityLabel, !label.isEmpty {
                nodes.append(node)
            }
            if let elements = node.automationElements as? [NSObject] {
                stack.append(contentsOf: elements)
            }
            if let elements = node.accessibilityElements as? [NSObject] {
                stack.append(contentsOf: elements)
            } else if count != NSNotFound, count > 0 {
                for index in 0..<count {
                    if let element = node.accessibilityElement(at: index) as? NSObject {
                        stack.append(element)
                    }
                }
            }
            if let view = node as? UIView {
                stack.append(contentsOf: view.subviews)
            }
        }
        return nodes
    }
}
#endif
