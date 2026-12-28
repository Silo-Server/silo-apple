#if os(iOS)
import SwiftUI
import UIKit

/// Opens the rooms picker over whatever is on screen: a page, the Remote or
/// the player.
///
/// UIKit presents it, once. A SwiftUI sheet belongs to the view that asked for
/// it, and unfolding an iPhone Duo rebuilds pages, which closes their sheets.
@MainActor
enum SiloRemotePickerPresenter {
    /// - Parameter session: The playback to show, or whatever plays here.
    static func present(session: String?, onDismiss: @escaping () -> Void = {}) {
        guard let top, !(top is SiloRemotePickerHost) else { return }
        top.present(SiloRemotePickerHost(session: session, onDismiss: onDismiss), animated: true)
    }

    /// The controller on top of everything the app shows.
    static var top: UIViewController? {
        guard var top = SiloRemoteScreen.scene?.keyWindow?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// The same, from a sheet that gives way to the picker.
    static func present(replacing dismiss: DismissAction, session: String?) {
        close(dismiss) { present(session: session) }
    }

    /// Closes the sheet on top, then lets `next` present something.
    static func close(_ dismiss: DismissAction, then next: @escaping @MainActor () async -> Void) {
        let sheet = top
        dismiss()
        Task {
            // UIKit ignores a sheet presented while another one still closes.
            for _ in 0..<60 where sheet?.presentingViewController != nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await next()
        }
    }
}

private final class SiloRemotePickerHost: UIHostingController<AnyView> {
    private let onDismiss: () -> Void

    init(session: String?, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(rootView: AnyView(EmptyView()))
        rootView = AnyView(
            SiloRemotePicker(
                preferredSession: session, dismiss: { [weak self] in self?.dismiss(animated: true) },
                setTall: { [weak self] in self?.setTall($0) }
            )
            .modifier(SiloRemotePickerLanguage())
        )
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(SiloRemotePicker.surface)
        // Beside each other, the header and the rooms need more than the
        // system's sheet width.
        modalPresentationStyle = .formSheet
        preferredContentSize = CGSize(width: 760, height: 640)
        guard let sheet = sheetPresentationController else { return }
        let half = UISheetPresentationController.Detent.custom(identifier: .init("half")) { context in
            // An open Duo and iPad have the width for all of it at once.
            guard context.containerTraitCollection.horizontalSizeClass == .compact else {
                return min(660, context.maximumDetentValue)
            }
            let height = context.maximumDetentValue * 0.55
            // On the folded Duo a little less, so that the sheet starts below
            // the clock and may use the width of its column.
            return context.maximumDetentValue < 700 ? min(height, 346) : height
        }
        sheet.detents = [half, .large()]
        sheet.prefersGrabberVisible = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var isTall = false

    private func setTall(_ tall: Bool) {
        guard tall != isTall, let sheet = sheetPresentationController else { return }
        isTall = tall
        sheet.animateChanges { sheet.selectedDetentIdentifier = tall ? .large : .init("half") }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onDismiss() }
    }
}

/// The language the app shows, which a view outside its tree does not inherit.
struct SiloRemotePickerLanguage: ViewModifier {
    @State private var preferences = AppLanguagePreferences.shared

    func body(content: Content) -> some View {
        content
            .environment(\.locale, preferences.locale)
            .environment(\.layoutDirection, preferences.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}
#endif
