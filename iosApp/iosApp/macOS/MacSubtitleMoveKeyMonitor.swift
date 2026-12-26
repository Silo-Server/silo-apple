import AppKit
import SwiftUI

/// The Mac's keys while subtitles are being moved. The player's own shortcuts
/// do nothing meanwhile.
struct MacSubtitleMoveKeyMonitor: View {
    let onMove: (SubtitleMoveSession.Direction) -> Void
    let onDone: () -> Void

    /// Fifteen steps a second, however fast the Mac repeats keys.
    private static let shortestRepeat: TimeInterval = 1 / 15
    @State private var lastStep: TimeInterval = 0

    var body: some View {
        MacWindowEventMonitor(matching: .keyDown) { event, _ in
            switch Self.input(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                              modifiers: event.modifierFlags) {
            case .move(let direction):
                guard !event.isARepeat || event.timestamp - lastStep >= Self.shortestRepeat else { return true }
                lastStep = event.timestamp
                onMove(direction)
            case .done: onDone()
            // Space and Return press a button that keyboard navigation chose.
            case .activation: return !NSApp.isFullKeyboardAccessEnabled
            case .playerShortcut: break
            case nil: return false
            }
            return true
        }
    }

    enum Input: Equatable {
        case move(SubtitleMoveSession.Direction)
        case done
        case activation
        case playerShortcut
    }

    static func input(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags) -> Input? {
        if modifiers.isDisjoint(with: [.command, .control, .option]) {
            switch keyCode {
            case 123: return .move(.left)
            case 124: return .move(.right)
            case 125: return .move(.down)
            case 126: return .move(.up)
            case 53: return .done
            default: break
            }
        }
        switch MacPlayerCommand(keyCode: keyCode, characters: characters, modifiers: modifiers) {
        case .playPause, .confirm: return .activation
        case nil: return nil
        default: return .playerShortcut
        }
    }
}
