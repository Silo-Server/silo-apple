import Darwin

enum AccessibilityRuntime {
    /// SwiftUI only builds its accessibility tree once the app's
    /// accessibility runtime is on, which a plain unit-test host may not have
    /// done yet. This is the switch the AccessibilitySnapshot library flips.
    static let setEnabled: (@convention(c) (Bool) -> Void)? = {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(handle, "_AXSApplicationAccessibilitySetEnabled") else { return nil }
        typealias SetEnabled = @convention(c) (Bool) -> Void
        return unsafeBitCast(symbol, to: SetEnabled.self)
    }()
}
