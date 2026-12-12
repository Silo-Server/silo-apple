#if os(macOS)
import AppKit
import SwiftUI

/// The back gestures a menu item can't carry: ⌘← and the mouse's back
/// button, alongside Go > Back (⌘[). Only events for this view's window
/// count, so each window steps back through its own pages.
///
/// ⌘← stays with a text field that is editing (it moves to the start of the
/// line there) and with the player (previous chapter). The mouse's back
/// button closes the player like any other page.
struct MacBackNavigationMonitor: View {
    let isPlayerOnScreen: Bool
    let canGoBack: Bool
    let goBack: () -> Void

    var body: some View {
        MacWindowEventMonitor(matching: [.keyDown, .otherMouseUp]) { event, window in
            guard canGoBack else { return false }
            switch event.type {
            case .otherMouseUp:
                guard event.buttonNumber == MacBackGesture.mouseBackButton else { return false }
            case .keyDown:
                guard MacBackGesture.isCommandLeftArrow(
                    keyCode: event.keyCode,
                    modifiers: event.modifierFlags
                ), !isPlayerOnScreen, !(window.firstResponder is NSText) else { return false }
            default:
                return false
            }
            goBack()
            return true
        }
    }
}

enum MacBackGesture {
    /// The "back" side button on a mouse that has one.
    static let mouseBackButton = 3
    static let leftArrowKeyCode: UInt16 = 123

    /// ⌘← with no other modifier. Arrow keys carry the function and numeric
    /// pad flags, which don't count.
    static func isCommandLeftArrow(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        keyCode == leftArrowKeyCode
            && modifiers.intersection([.command, .control, .option, .shift]) == .command
    }
}
#endif
