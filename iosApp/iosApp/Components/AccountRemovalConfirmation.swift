import SwiftUI

/// Asks before signing out of an account, removing a server, or replacing an
/// account that signed in again as someone else (`AppRouter.pendingRemoval`).
/// Applied once at the root, so every screen that starts one (the profile
/// menu, the picker, Settings › Accounts, the server list) shows the same
/// confirmation.
///
/// iPhone, iPad and Mac use the system alert, like the app's other
/// confirmations. Apple TV uses the app's own dialog with Cancel focused
/// (spec §4.4): a system dialog that focused "Sign out" caused an accidental
/// sign-out on a TV.
struct AccountRemovalConfirmationModifier: ViewModifier {
    let router: AppRouter
    var scene: AccountAlertScene = .main

    private var isActive: Bool { router.pendingRemovalScene == scene }

    func body(content: Content) -> some View {
        confirmation(content.alert(.accountAlertTitle, isPresented: Binding(
            get: { router.accountActionErrorScene == scene && router.accountActionError != nil },
            set: { if !$0, router.accountActionErrorScene == scene { router.accountActionError = nil } }
        )) {
            Button(.shellNoticeOk, role: .cancel) { }
        } message: {
            Text(router.accountActionError ?? "")
        })
    }

    private func confirmation(_ content: some View) -> some View {
        #if os(tvOS)
        content
            // Focus stays in the dialog while it is up.
            .disabled(isActive && router.pendingRemoval != nil)
            .overlay {
                if isActive, let request = router.pendingRemoval {
                    TVSettingsConfirmationOverlay(
                        // AppRouter writes this text in English for now.
                        title: .verbatim(request.title),
                        message: request.message.flatMap { $0.isEmpty ? nil : .verbatim($0) },
                        confirmTitle: .verbatim(request.confirmTitle),
                        cancel: cancel,
                        confirm: { router.perform(request) }
                    )
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: router.pendingRemoval)
        #else
        content
            .alert(
                router.pendingRemoval?.title ?? "",
                isPresented: isPresented,
                presenting: router.pendingRemoval
            ) { request in
                Button(request.confirmTitle, role: .destructive) { router.perform(request) }
                Button(request.cancelTitle, role: .cancel, action: cancel)
            } message: { request in
                if let message = request.message {
                    Text(message)
                }
            }
        #endif
    }

    #if !os(tvOS)
    private var isPresented: Binding<Bool> {
        Binding(
            get: { isActive && router.pendingRemoval != nil },
            set: { if !$0, isActive { cancel() } }
        )
    }
    #endif

    private func cancel() {
        if isActive { router.pendingRemoval = nil }
    }
}
