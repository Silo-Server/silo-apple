#if !os(tvOS)
import SwiftUI

/// A sign-in may be followed by a password change or profile selection. Carry
/// only the new login's identity until the first viewer opens Home.
struct SyncLoginOffer: Identifiable {
    let selection: SyncLoginSelection
    let label: String
    let enabled: Bool
    var id: String { selection.id }

    static func candidate(_ login: Account?, previous: Set<String>?) -> SyncLoginSelection? {
        guard let login, let previous, !previous.contains(login.id),
              login.isSignedIn, login.tvOwner == nil, login.serverUserId != nil,
              (try? SyncWireAddress.typed(login.origin)) != nil else { return nil }
        return SyncLoginSelection(login)
    }

    @MainActor
    static func review(_ selection: SyncLoginSelection, current: Account?, child: Bool?,
                       store: SyncStore, canCreate: Bool, server: String?) -> Self? {
        guard let current, child == false, selection.matches(current), store.vault != nil,
              store.enabled || canCreate, store.incomingLink == nil, store.renewedLogin == nil,
              store.vault?.uncertainDelete == nil, store.vault?.pendingRecovery == nil,
              !store.accounts.contains(where: {
                  $0.account == current.serverUserId && ($0.server == server || $0.contains(current.origin))
              }) else { return nil }
        return Self(selection: selection, label: SyncAccount.label(username: current.username, server: current.origin),
                    enabled: store.enabled)
    }
}

extension AppRouter {
    func prepareSyncOffer(previous: Set<String>?) {
        syncLoginCandidate = nil
        guard accountSignIn?.renewingAccountId == nil, accountSignIn?.syncSelection == nil,
              !isReceivingCompanionSetup else { return }
        #if os(iOS)
        guard pendingDeviceApproval == nil else { return }
        #endif
        syncLoginCandidate = SyncLoginOffer.candidate(AuthService.shared.openAccount, previous: previous)
    }
}

struct SyncAfterLogin: ViewModifier {
    let router: AppRouter
    let tour: OnboardingTourGateModel
    @State private var offer: SyncLoginOffer?
    @Environment(\.isStartupSplashVisible) private var splash

    func body(content: Content) -> some View {
        content
            .task(id: "\(AccountScope.current?.localAccountId ?? "")|\(AuthService.shared.profileId ?? "")|\(splash)") {
                guard !splash else { return }
                let auth = AuthService.shared
                let profile = auth.profileId
                if let candidate = router.syncLoginCandidate, let profile {
                    await CurrentProfileStore.shared.refresh()
                    guard !Task.isCancelled, router.syncLoginCandidate == candidate,
                          auth.profileId == profile else { return }
                    router.syncLoginCandidate = nil
                    let viewer = CurrentProfileStore.shared.profile
                    let store = SyncStore.shared
                    try? store.load()
                    if viewer?.id == profile, router.canOpenSyncAccount,
                       let choice = SyncLoginOffer.review(candidate, current: auth.openAccount, child: viewer?.isChild,
                           store: store, canCreate: SyncSettings.canCreate(at: SyncServices.selected.store),
                           server: ServerRegistry.shared.entry(matching: candidate.server)?.verifiedServerId) {
                        offer = choice
                        return
                    }
                }
                if offer == nil { await tour.check(profileId: profile) }
            }
            .sheet(item: $offer, onDismiss: {
                Task { await tour.check(profileId: AuthService.shared.profileId) }
            }) { offer in
                SyncLoginChoice(offer: offer)
                    .environment(router)
            }
    }
}

struct SyncLoginChoice: View {
    let offer: SyncLoginOffer
    @Environment(\.dismiss) private var dismiss
    @State private var accepted = false

    var body: some View {
        if accepted {
            SyncSettings(destination: offer.enabled ? .accounts : .enroll,
                         selected: offer.selection, localID: offer.selection.id)
        } else {
            VStack(spacing: 20) {
                Image(systemName: "person.badge.plus").font(.largeTitle).foregroundStyle(.tint)
                Text(.siloSyncAddLoginQuestion).font(.title2.bold())
                Text(verbatim: offer.label).font(.headline).privacySensitive()
                Text(.siloSyncAddLoginDetail).foregroundStyle(.secondary)
                Button(offer.enabled ? LocalizedStringResource.siloSyncAddLoginAction : .siloSyncEnable) {
                    accepted = true
                }.buttonStyle(.borderedProminent).controlSize(.large)
                Button(.siloSyncSetupLater, role: .cancel) {
                    UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
                    dismiss()
                }
            }
            .multilineTextAlignment(.center)
            .padding(28)
            .frame(maxWidth: 480)
            .syncScrollIfNeeded()
            #if os(iOS)
            .presentationDetents([.medium, .large])
            #else
            .frame(minWidth: 420, minHeight: 360)
            #endif
        }
    }
}
#endif
