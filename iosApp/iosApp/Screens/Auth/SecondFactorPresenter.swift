import SwiftUI

#if os(tvOS)
extension SecondFactorGuard {
    /// No action on Apple TV needs a recent second step.
    static let live = SecondFactorGuard { _ in .left }
}
#else

/// Shows the code step over whatever asked for it: a page, a sheet, or the
/// pairing card. UIKit (AppKit on the Mac) presents it once, because the
/// actions that need it start from places that are sheets themselves.
extension SecondFactorGuard {
    static let live = SecondFactorGuard { step in
        guard let dismiss = present(step) else { return .left }
        let end = await step.result()
        await dismiss()
        return end
    }
}

#if os(iOS)
import UIKit

/// Shows `step`; nil when nothing is on screen to show it over. The returned
/// closure closes it and waits until it is gone.
@MainActor
private func present(_ step: SecondFactorStep) -> (@MainActor () async -> Void)? {
    guard let top = SiloRemotePickerPresenter.top, !(top is SecondFactorHost) else { return nil }
    let host = SecondFactorHost(step: step)
    top.present(host, animated: true)
    return {
        guard host.presentingViewController != nil, !host.isBeingDismissed else { return }
        await withCheckedContinuation { done in
            host.dismiss(animated: true) { done.resume() }
        }
    }
}

private final class SecondFactorHost: UIHostingController<SecondFactorSheet> {
    private let step: SecondFactorStep

    init(step: SecondFactorStep) {
        self.step = step
        super.init(rootView: SecondFactorSheet(step: step))
        overrideUserInterfaceStyle = .dark
        modalPresentationStyle = .formSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Swiped away.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { step.leave() }
    }
}
#else
import AppKit

@MainActor
private func present(_ step: SecondFactorStep) -> (@MainActor () async -> Void)? {
    guard let parent = NSApp.keyWindow?.contentViewController ?? NSApp.mainWindow?.contentViewController else { return nil }
    let host = NSHostingController(rootView: SecondFactorSheet(step: step))
    parent.presentAsSheet(host)
    return { parent.dismiss(host) }
}
#endif
#endif
