#if os(iOS) || os(tvOS)
import SwiftUI
import UIKit

/// Whether the view that presents the player is free to. SwiftUI holds back a
/// cover while its view has presented something else, whoever presented it.
@MainActor
struct SiloRemoteScreen {
    /// The flag also counts a page that is on its way out.
    var isCovered: (AppRouter?, Bool) -> Bool = { router, countsLeaving in
        guard let page = presenter(router).flatMap(presented) else { return false }
        return countsLeaving || !page.isBeingDismissed
    }

    var uncover: (AppRouter?) -> Void = { router in
        guard let presenter = presenter(router), let page = presented(by: presenter),
              !page.isBeingDismissed, !page.isBeingPresented else { return }
        presenter.dismiss(animated: true)
    }

    /// The app's root view, or on iPhone and iPad an open detail, which
    /// presents players itself.
    private static func presenter(_ router: AppRouter?) -> UIViewController? {
        let root = scene?.keyWindow?.rootViewController
        #if os(iOS)
        if router?.presentedItemDetail != nil { return root.flatMap(presented) }
        #endif
        return root
    }

    private static func presented(by controller: UIViewController) -> UIViewController? {
        let page = controller.presentedViewController ?? controller.children.lazy.compactMap(presented).first
        #if os(tvOS)
        // The standby screen closes by itself when a player opens.
        if (page as? TVOverlayHostingController<AnyView>)?.givesWay == true { return nil }
        #endif
        return page
    }

    static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// Remote's progress or failure, in the panel and over the rest of the app.
struct SiloRemoteStatusPill: View {
    let status: SiloRemoteStatus
    let dismiss: () -> Void

    #if os(tvOS)
    private let ring: CGFloat = 28
    #else
    private let ring: CGFloat = 18
    #endif

    var body: some View {
        switch status {
        case .moving: progress(.remoteDevicesMoving)
        case .joining: progress(.remoteDevicesJoining)
        case .asking(let name): progress(.remoteDevicesAsking(name))
        case .failed(let failure):
            #if os(tvOS)
            // It expires by itself. Nothing here may take focus.
            message(failure).statusPillChrome()
            #else
            Button(action: dismiss) {
                HStack(spacing: 12) {
                    message(failure)
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .statusPillChrome()
            }
            .buttonStyle(.plain)
            #endif
        }
    }

    private func progress(_ label: LocalizedStringResource) -> some View {
        HStack(spacing: 10) {
            SiloControlLoadingRing(diameter: ring, lineWidth: ring / 8)
            Text(label).font(.callout.weight(.semibold))
        }
        .statusPillChrome()
        .accessibilityElement(children: .combine)
    }

    private func message(_ failure: SiloRemoteFailure) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
            Text(verbatim: failure.message)
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .task(id: failure.id) { AccessibilityNotification.Announcement(failure.message).post() }
    }
}

/// Shows Remote's status and the phone's invitation above every page, sheet
/// and dialog. The root view cannot: a view only presents over what is on
/// screen, so an invitation asked from under a detail or sheet never appears.
struct SiloRemoteOverlayModifier: ViewModifier {
    let devices: SiloRemoteDevices

    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var window: SiloRemoteWindow?
    @State private var playerClosed = ContinuousClock.now - .seconds(1)

    private var isNeeded: Bool { devices.rootStatus != nil || devices.invite != nil }

    func body(content: Content) -> some View {
        content
            // An iPhone player turns the screen as it opens and closes. Another
            // window on screen meanwhile leaves the page or player sideways.
            .onChange(of: devices.hasPlayer) { _, hasPlayer in
                if hasPlayer { hide() } else { playerClosed = .now }
            }
            .task(id: isNeeded) {
                if isNeeded {
                    try? await Task.sleep(until: playerClosed + .seconds(1), clock: .continuous)
                    if !Task.isCancelled { show() }
                } else if window != nil {
                    // Let it fade first.
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled { hide() }
                }
            }
            .onDisappear(perform: hide)
    }

    private func show() {
        guard window == nil, let scene = SiloRemoteScreen.scene else { return }
        let window = SiloRemoteWindow(windowScene: scene)
        let host = UIHostingController(rootView: SiloRemoteOverlay(devices: devices) { [weak window] in
            window?.touchable = $0
        }
        .environment(\.locale, locale)
        .environment(\.layoutDirection, layoutDirection))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.windowLevel = .normal + 1
        window.overrideUserInterfaceStyle = .dark
        #if os(tvOS)
        window.isUserInteractionEnabled = false
        #endif
        window.isHidden = false
        self.window = window
    }

    private func hide() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }
}

/// Passes every touch outside its own controls to the app, and never becomes
/// key, so tvOS focus and the keyboard stay where they are.
final class SiloRemoteWindow: UIWindow {
    var touchable = CGRect.zero

    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard rootViewController?.presentedViewController != nil || touchable.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

private struct SiloRemoteOverlay: View {
    let devices: SiloRemoteDevices
    let onFrame: (CGRect) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(tvOS)
    private let edge = Alignment.bottom
    private let inset: CGFloat = 0
    #else
    private let edge = Alignment.top
    /// Below the buttons every page and sheet keeps along its top.
    private let inset: CGFloat = 52
    #endif

    var body: some View {
        ZStack(alignment: edge) {
            Color.clear
            if let status = devices.rootStatus {
                SiloRemoteStatusPill(status: status, dismiss: devices.dismissFailure)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onFrame($0) }
                    .padding(8)
                    .padding(.top, inset)
                    .transition(.opacity)
                    .onDisappear { onFrame(.zero) }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: devices.rootStatus)
        #if os(iOS)
        .alert(Text(.remoteDevicesInvite), isPresented: Binding(
            get: { devices.invite != nil }, set: { _ in }
        ), presenting: devices.invite) { invitation in
            if invitation.requestedBy != nil {
                Button(.remoteDevicesAlways) { devices.answer(invitation, .always) }
                Button(.remoteDevicesOnce) { devices.answer(invitation, .once) }
                Button(.remoteDevicesNever, role: .destructive) { devices.answer(invitation, .never) }
                Button(.remoteDevicesDecline, role: .cancel) { devices.answer(invitation, .decline) }
            } else {
                // An older server does not say who asks, so there is nothing
                // to remember.
                Button(.remoteDevicesAccept) { devices.answer(invitation, .once) }
                Button(.remoteDevicesDecline, role: .cancel) { devices.answer(invitation, .decline) }
            }
        } message: { invitation in
            if invitation.requestedBy != nil, let name = invitation.requestedByName {
                Text(.remoteDevicesAsks(name))
            } else if let name = invitation.sourceName {
                Text(verbatim: name)
            }
        }
        #endif
    }
}
#endif
