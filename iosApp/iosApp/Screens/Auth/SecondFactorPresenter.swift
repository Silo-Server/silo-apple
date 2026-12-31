import SwiftUI

#if os(tvOS)
/// No action on Apple TV needs a recent second step.
final class SecondFactorPlace {
    static var inFront: SecondFactorPlace? { nil }
}

extension SecondFactorGuard {
    static let live = SecondFactorGuard { _ in .notShown }
}
#else

/// Shows the code step over whatever asked for it: a page, a sheet, or the
/// pairing card. UIKit (AppKit on the Mac) presents it, because the actions
/// that need it start from places that are sheets themselves.
extension SecondFactorGuard {
    static let live = SecondFactorGuard { step in
        let host = SecondFactorHost(step: step)
        let isShown = await host.appear()
        let end = isShown ? await step.result() : .notShown
        await host.close()
        return end
    }
}

/// How often to look whether the step can be shown, and is.
private let pause = Duration.milliseconds(50)
/// Five seconds on screen, for sheets that open or close and for another step.
private let looks = 100

#if os(iOS)
import UIKit

typealias SecondFactorPlace = UIWindowScene

extension UIWindowScene {
    static var inFront: UIWindowScene? { SiloRemoteScreen.scene }
}

@MainActor
private final class SecondFactorHost: UIHostingController<SecondFactorSheet> {
    private let step: SecondFactorStep
    private var hasAppeared = false

    init(step: SecondFactorStep) {
        self.step = step
        super.init(rootView: SecondFactorSheet(step: step))
        overrideUserInterfaceStyle = .dark
        modalPresentationStyle = .formSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Presents the step where it was asked for and returns whether it got on
    /// screen, or ended before it did. UIKit ignores a sheet presented while another one opens or
    /// closes, so this waits for that. Time in the background doesn't count.
    func appear() async -> Bool {
        var left = looks
        while step.isOpen, !Task.isCancelled, !hasAppeared {
            guard left > 0, let scene = step.place else { return false }
            if scene.activationState != .background {
                left -= 1
                if presentingViewController == nil, let top = scene.topViewController, top.canPresentStep {
                    top.present(self, animated: true)
                }
            }
            try? await Task.sleep(for: pause)
        }
        return hasAppeared || !step.isOpen
    }

    /// Closes the step, with whatever it presents, and waits until it is gone.
    /// UIKit ignores that while the step opens and doesn't always say so, so
    /// this looks for itself, and not forever.
    func close() async {
        // A task of its own, because a cancelled one doesn't sleep.
        await Task {
            for _ in 0..<looks {
                guard let presenter = presentingViewController else { return }
                if hasAppeared, !isBeingDismissed { presenter.dismiss(animated: true) }
                try? await Task.sleep(for: pause)
            }
        }.value
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        // It can end long before, for example with the app in the background.
        if !step.isOpen, !isBeingDismissed { presentingViewController?.dismiss(animated: true) }
    }

    /// Swiped away, or closed with the page below it.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { step.leave() }
    }
}

private extension UIViewController {
    var canPresentStep: Bool {
        presentedViewController == nil && !isBeingPresented && !isBeingDismissed && !(self is SecondFactorHost)
    }
}
#else
import AppKit

typealias SecondFactorPlace = NSWindow

extension NSWindow {
    /// The window in front, not a sheet on it. The main window comes first: a
    /// dialog that just closed can still be the key one, on no window any more.
    static var inFront: NSWindow? {
        var window = NSApp.mainWindow ?? NSApp.keyWindow
        while let parent = window?.sheetParent { window = parent }
        return window
    }

    fileprivate var topSheet: NSWindow {
        var top = self
        while let sheet = top.attachedSheet { top = sheet }
        return top
    }
}

@MainActor
private final class SecondFactorHost {
    private let step: SecondFactorStep
    private let sheet: SecondFactorWindow

    init(step: SecondFactorStep) {
        self.step = step
        sheet = SecondFactorWindow(contentViewController: NSHostingController(rootView: SecondFactorSheet(step: step)))
    }

    /// Attaches the step to the window it was asked for in, over that window's
    /// own sheet, and returns whether it got on screen. The window needs no
    /// content view controller, which SwiftUI's windows may lack. AppKit
    /// doesn't say that a sheet is closing, so one must stay for a moment.
    func appear() async -> Bool {
        var left = looks, steady = 0
        weak var last: NSWindow?
        while step.isOpen, !Task.isCancelled {
            if sheet.sheetParent != nil, sheet.isVisible { return true }
            guard left > 0, let window = step.place, window.isVisible else { return false }
            left -= 1
            if sheet.sheetParent == nil {
                let top = window.topSheet
                steady = top === last ? steady + 1 : 0
                last = top
                if top === window || steady >= 6, !(top is SecondFactorWindow) {
                    top.beginSheet(sheet) { [step] _ in step.leave() }
                }
            }
            try? await Task.sleep(for: pause)
        }
        return !step.isOpen
    }

    func close() async {
        sheet.sheetParent?.endSheet(sheet)
    }
}

private final class SecondFactorWindow: NSWindow {}
#endif
#endif
