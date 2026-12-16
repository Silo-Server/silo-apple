#if !os(tvOS)
import SwiftUI

/// A sign-in may be followed by a password change or profile selection. Carry
/// only the new login's identity until the first viewer opens Home.
struct SyncLoginOffer: Identifiable {
    let selection: SyncLoginSelection
    let identity: SyncAccountLabel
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
        return Self(selection: selection, identity: SyncAccountLabel(login: current),
                    enabled: store.enabled)
    }
}

extension AppRouter {
    /// Playback and companion setup can temporarily own presentation. Only
    /// observe those changes while there is an offer waiting to be shown.
    var syncOfferDeferred: Bool { syncLoginCandidate != nil && !canOpenSyncAccount }

    func consumeSyncOffer(_ candidate: SyncLoginSelection, choice: SyncLoginOffer?) -> SyncLoginOffer? {
        guard syncLoginCandidate == candidate else { return nil }
        if choice != nil && syncOfferDeferred { return nil }
        syncLoginCandidate = nil
        return choice
    }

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
    @State private var enrollment: Presentation?
    @Environment(\.isStartupSplashVisible) private var splash
    @Environment(\.scenePhase) private var phase
    @AppStorage(SyncLaunchOffer.offered) private var launchOffered = false

    private struct Presentation: Identifiable {
        let id = UUID()
        let entry: SyncEnrollmentCoordinator.Entry
        let isLaunchOffer: Bool
    }

    func body(content: Content) -> some View {
        content
            .task(id: "\(AccountScope.current?.localAccountId ?? "")|\(AuthService.shared.profileId ?? "")|\(splash)|\(router.canOpenSyncAccount)|\(phase == .active)|\(launchOffered)") {
                guard !splash, phase == .active else { return }
                let auth = AuthService.shared
                let profile = auth.profileId
                let store = SyncStore.shared
                if let candidate = router.syncLoginCandidate, let profile {
                    await CurrentProfileStore.shared.refresh()
                    guard !Task.isCancelled, router.syncLoginCandidate == candidate,
                          auth.profileId == profile else { return }
                    let viewer = CurrentProfileStore.shared.freshProfile
                    try? store.load()
                    let choice = SyncLoginOffer.review(
                        candidate, current: auth.openAccount, child: viewer?.id == profile ? viewer?.isChild : nil,
                        store: store, canCreate: SyncSettings.canCreate(at: SyncServices.selected.store),
                        server: ServerRegistry.shared.entry(matching: candidate.server)?.verifiedServerId
                    )
                    if let ready = router.consumeSyncOffer(candidate, choice: choice) {
                        enrollment = Presentation(entry: .firstLogin(ready.selection), isLaunchOffer: false)
                        return
                    }
                    if router.syncOfferDeferred { return }
                }
                if enrollment == nil, let profile, router.canOpenSyncAccount,
                   router.pendingRemoval == nil, store.incomingLink == nil, store.renewedLogin == nil,
                   !launchOffered {
                    try? store.load()
                    if !store.enabled, SyncSettings.canCreate(at: SyncServices.selected.store),
                       store.vault?.uncertainDelete == nil, store.vault?.pendingRecovery == nil {
                        let initialAccount = AccountScope.current?.localAccountId
                        await CurrentProfileStore.shared.refresh()
                        guard !Task.isCancelled, phase == .active,
                              auth.profileId == profile,
                              AccountScope.current?.localAccountId == initialAccount,
                              router.canOpenSyncAccount, router.pendingRemoval == nil,
                              store.incomingLink == nil, store.renewedLogin == nil,
                              !launchOffered, !store.enabled else { return }
                        let viewer = CurrentProfileStore.shared.freshProfile
                        let isChild = viewer?.id == profile ? viewer?.isChild : nil
                        let accounts = (try? AccountStore.shared.accounts()) ?? []
                        let plan = SyncEnrollmentPlan(
                            accounts: accounts,
                            servers: ServerRegistry.shared.entries,
                            activeID: initialAccount,
                            store: store
                        )
                        if SyncLaunchOffer.shouldOffer(
                            offered: launchOffered,
                            enabled: store.enabled,
                            canCreate: SyncSettings.canCreate(at: SyncServices.selected.store),
                            child: isChild,
                            eligibleCount: plan.eligibleCount
                        ) {
                            enrollment = Presentation(entry: .existingAccounts, isLaunchOffer: true)
                            return
                        }
                    }
                }
                if enrollment == nil { await tour.check(profileId: profile) }
            }
            .sheet(item: $enrollment, onDismiss: {
                Task { await tour.check(profileId: AuthService.shared.profileId) }
            }) { active in
                SyncEnrollmentView(entry: active.entry)
                    .environment(router)
            }
    }
}

/// Keep the fields separate even when a user or server name contains punctuation.
struct SyncAccountLabel: Equatable {
    let username: String
    let server: String

    init(login: Account) {
        username = ServerIdentity.usable(login.username) ?? login.serverUserId ?? ""
        server = login.origin
    }

    init(member: SyncAccount) {
        username = ServerIdentity.usable(member.username) ?? member.account
        server = ServerIdentity.usable(member.name) ?? member.server
    }

    var description: String { SyncAccount.label(username: username, server: server) }
}

struct SyncAccountLine: View {
    let identity: SyncAccountLabel
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: identity.username).font(.body.weight(.medium))
                Text(verbatim: identity.server)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }
}
#endif
