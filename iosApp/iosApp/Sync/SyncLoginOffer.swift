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
              login.isSignedIn, login.tvOwner == nil, login.serverUserId?.isEmpty == false,
              (try? SyncWireAddress.typed(login.origin)) != nil else { return nil }
        return SyncLoginSelection(login)
    }

    @MainActor
    static func review(_ selection: SyncLoginSelection, current: Account?, child: Bool?,
                       store: SyncStore, canCreate: Bool, server: String?) -> Self? {
        guard let current, let server = ServerIdentity.usable(server), child == false, selection.matches(current), store.vault != nil,
              store.enabled || canCreate, store.incomingLink == nil, store.renewedLogin == nil,
              store.vault?.uncertainDelete == nil, store.vault?.pendingRecovery == nil,
              SyncEnrollmentPlan.membershipStatus(for: current, in: store, verifiedServer: server) == .notSynced,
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

    var canPresentSyncOffer: Bool {
        guard authState == .authenticated, canOpenSyncAccount, path.isEmpty,
              pendingRemoval == nil, accountActionError == nil, accountSignIn == nil,
              addProfileRequest == nil, pendingSoloPlayback == nil, !watchPartySheetPresented,
              !isShowingDetailOrPlayer, !isSigningOut else { return false }
        #if os(iOS)
        guard activeDestinationID == .app(.home), pendingDeviceApproval == nil else { return false }
        #endif
        return true
    }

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
        let entry: SyncEnrollmentCoordinator.Entry?
    }

    private struct Trigger: Equatable {
        let account: String?
        let profile: String?
        let candidate: SyncLoginSelection?
        let canPresent: Bool
        let launchOffered: Bool
        let reminderDue: Bool
    }

    private var canPresent: Bool {
        let store = SyncStore.shared
        return phase == .active && !splash && !tour.showTour && router.canPresentSyncOffer &&
            store.incomingLink == nil && store.renewedLogin == nil &&
            store.vault?.uncertainDelete == nil && store.vault?.pendingRecovery == nil
    }

    func body(content: Content) -> some View {
        let trigger = Trigger(account: AccountScope.current?.localAccountId, profile: AuthService.shared.profileId,
                              candidate: router.syncLoginCandidate, canPresent: canPresent,
                              launchOffered: launchOffered, reminderDue: SyncStore.shared.backupReminderDue)
        content
            .task(id: trigger) {
                guard trigger.canPresent, enrollment == nil else { return }
                if let profile = trigger.profile, let account = trigger.account {
                    await checkOffers(profile: profile, account: account)
                }
                if enrollment == nil && !Task.isCancelled && canPresent {
                    await tour.check(profileId: trigger.profile)
                }
            }
            .sheet(item: $enrollment, onDismiss: {
                Task { await tour.check(profileId: AuthService.shared.profileId) }
            }) { active in
                if let entry = active.entry {
                    SyncEnrollmentView(entry: entry).environment(router)
                } else {
                    SyncBackupReminderView(store: .shared).environment(router)
                }
            }
    }

    private func checkOffers(profile: String, account: String) async {
        let store = SyncStore.shared
        do { try store.load() } catch { return }
        guard canPresent, store.vault != nil,
              router.syncLoginCandidate != nil || (!launchOffered && !store.enabled) || store.backupReminderDue else { return }
        await CurrentProfileStore.shared.refresh()
        let auth = AuthService.shared
        guard !Task.isCancelled, canPresent, enrollment == nil, auth.profileId == profile,
              AccountScope.current?.localAccountId == account, let current = auth.openAccount,
              current.id == account, current.isSignedIn, current.tvOwner == nil,
              let viewer = CurrentProfileStore.shared.freshProfile, viewer.id == profile else { return }
        let canCreate = SyncSettings.canCreate(at: SyncServices.selected.store)
        if let candidate = router.syncLoginCandidate {
            let choice = SyncLoginOffer.review(
                candidate, current: current, child: viewer.isChild, store: store, canCreate: canCreate,
                server: ServerRegistry.shared.entry(matching: candidate.server)?.verifiedServerId
            )
            if let ready = router.consumeSyncOffer(candidate, choice: choice), ready.enabled || !launchOffered {
                enrollment = Presentation(entry: .firstLogin(ready.selection))
                return
            }
        }
        guard !viewer.isChild else { return }
        if store.backupReminderDue {
            enrollment = Presentation(entry: nil)
            return
        }
        guard !launchOffered, !store.enabled, canCreate,
              let logins = try? AccountStore.shared.accounts() else { return }
        let plan = SyncEnrollmentPlan(accounts: logins, servers: ServerRegistry.shared.entries,
                                      activeID: account, store: store)
        if SyncLaunchOffer.shouldOffer(offered: launchOffered, enabled: store.enabled, canCreate: canCreate,
                                       child: viewer.isChild, eligibleCount: plan.eligibleCount) {
            enrollment = Presentation(entry: .existingAccounts)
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
