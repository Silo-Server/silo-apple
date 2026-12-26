#if !os(macOS)
import SwiftUI
import UIKit

/// Arrow, Select and Escape presses for moving subtitles, from the Siri
/// Remote or a hardware keyboard. Holding an arrow repeats the step.
///
/// The remote's Menu button is left to the player's `onExitCommand`, which
/// SwiftUI delivers whatever has focus.
struct SubtitleMoveKeyView: UIViewRepresentable {
    var label: String?
    var value: String?
    let onMove: (SubtitleMoveSession.Direction) -> Void
    var onReset: (() -> Void)?
    let onDone: () -> Void

    func makeUIView(context: Context) -> SubtitleMoveKeyUIView {
        let view = SubtitleMoveKeyUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: SubtitleMoveKeyUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: SubtitleMoveKeyUIView) {
        view.onMove = onMove
        view.onReset = onReset
        view.onDone = onDone
        view.isAccessibilityElement = label != nil
        view.accessibilityLabel = label
        view.accessibilityValue = value
    }
}

final class SubtitleMoveKeyUIView: UIView {
    static let repeatDelay: TimeInterval = 0.4
    static let repeatInterval: TimeInterval = 0.07

    var onMove: (SubtitleMoveSession.Direction) -> Void = { _ in }
    var onReset: (() -> Void)?
    var onDone: () -> Void = {}

    private var held: SubtitleMoveSession.Direction?
    private var repeatTimer: Timer?

    #if os(tvOS)
    override var canBecomeFocused: Bool { true }
    #else
    override var canBecomeFirstResponder: Bool { true }
    #endif

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return release() }
        #if os(iOS)
        becomeFirstResponder()
        #endif
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let passed = presses.filter { press in
            guard let input = Self.input(for: press) else { return true }
            if case .move(let direction) = input { hold(direction) }
            return false
        }
        if !passed.isEmpty { super.pressesBegan(passed, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let passed = presses.filter { press in
            switch Self.input(for: press) {
            case .move(let direction):
                if held == direction { release() }
            case .done:
                // On release, so the same press cannot reach what takes focus.
                release()
                onDone()
            case .ignored:
                break
            case nil:
                return true
            }
            return false
        }
        if !passed.isEmpty { super.pressesEnded(passed, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release()
        super.pressesCancelled(presses, with: event)
    }

    func hold(_ direction: SubtitleMoveSession.Direction) {
        release()
        held = direction
        onMove(direction)
        let timer = Timer(
            fire: .now + Self.repeatDelay, interval: Self.repeatInterval, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let held = self.held else { return }
                self.onMove(held)
            }
        }
        repeatTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func release() {
        held = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    enum Input: Equatable {
        case move(SubtitleMoveSession.Direction)
        case done
        /// Keys that act on the player, which do nothing here.
        case ignored
    }

    private static func input(for press: UIPress) -> Input? {
        if let key = press.key { return input(for: key.keyCode) }
        return input(for: press.type)
    }

    static func input(for type: UIPress.PressType) -> Input? {
        switch type {
        case .leftArrow: return .move(.left)
        case .rightArrow: return .move(.right)
        case .upArrow: return .move(.up)
        case .downArrow: return .move(.down)
        case .select: return .done
        default: return nil
        }
    }

    static func input(for keyCode: UIKeyboardHIDUsage) -> Input? {
        switch keyCode {
        case .keyboardLeftArrow: return .move(.left)
        case .keyboardRightArrow: return .move(.right)
        case .keyboardUpArrow: return .move(.up)
        case .keyboardDownArrow: return .move(.down)
        case .keyboardEscape: return .done
        case .keyboardReturnOrEnter, .keypadEnter:
            #if os(tvOS)
            return .done
            #else
            return .ignored
            #endif
        case .keyboardSpacebar: return .ignored
        default: return nil
        }
    }

    // VoiceOver uses the remote's arrows itself, so it gets named actions.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard isAccessibilityElement else { return nil }
            let moves: [(LocalizedStringResource, SubtitleMoveSession.Direction)] = [
                (.playerSubtitlesMoveUp, .up), (.playerSubtitlesMoveDown, .down),
                (.playerSubtitlesMoveLeft, .left), (.playerSubtitlesMoveRight, .right),
            ]
            return moves.map { title, direction in
                UIAccessibilityCustomAction(name: AppLanguage.string(title)) { [weak self] _ in
                    self?.onMove(direction)
                    return true
                }
            } + [
                UIAccessibilityCustomAction(name: AppLanguage.string(.playerSubtitlesMoveReset)) { [weak self] _ in
                    self?.onReset?()
                    return true
                },
            ]
        }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        onDone()
        return true
    }
}
#endif
