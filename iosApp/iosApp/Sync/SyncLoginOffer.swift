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
    @State private var offer: SyncLoginOffer?
    @Environment(\.isStartupSplashVisible) private var splash

    func body(content: Content) -> some View {
        content
            .task(id: "\(AccountScope.current?.localAccountId ?? "")|\(AuthService.shared.profileId ?? "")|\(splash)|\(router.syncOfferDeferred)") {
                guard !splash else { return }
                let auth = AuthService.shared
                let profile = auth.profileId
                if let candidate = router.syncLoginCandidate, let profile {
                    await CurrentProfileStore.shared.refresh()
                    guard !Task.isCancelled, router.syncLoginCandidate == candidate,
                          auth.profileId == profile else { return }
                    let viewer = CurrentProfileStore.shared.profile
                    let store = SyncStore.shared
                    try? store.load()
                    let choice = SyncLoginOffer.review(
                        candidate, current: auth.openAccount, child: viewer?.id == profile ? viewer?.isChild : nil,
                        store: store, canCreate: SyncSettings.canCreate(at: SyncServices.selected.store),
                        server: ServerRegistry.shared.entry(matching: candidate.server)?.verifiedServerId
                    )
                    if let ready = router.consumeSyncOffer(candidate, choice: choice) {
                        offer = ready
                        return
                    }
                    if router.syncOfferDeferred { return }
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
    #if os(iOS)
    @State private var promptHeight: CGFloat = 380
    #endif

    var body: some View {
        if accepted {
            SyncSettings(destination: offer.enabled ? .accounts : .enroll,
                         selected: offer.selection, localID: offer.selection.id)
        } else {
            VStack(spacing: 20) {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath.icloud.fill")
                        .font(.system(size: 46))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(.siloSyncAddLoginQuestion)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(.siloSyncAddLoginDetail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

                SyncAccountLine(identity: offer.identity, symbol: "person.crop.circle.fill", color: .secondary)
                    .padding(14)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))

                #if os(iOS)
                VStack(spacing: 4) {
                    Button { accepted = true } label: {
                        Text(actionTitle)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    Button(role: .cancel, action: deferOffer) {
                        Text(.siloSyncSetupLater).frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .multilineTextAlignment(.center)
                #else
                HStack {
                    Button(.siloSyncSetupLater, role: .cancel, action: deferOffer)
                        .keyboardShortcut(.cancelAction)
                    Button(actionTitle) { accepted = true }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
                .frame(maxWidth: .infinity, alignment: .trailing)
                #endif
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            #if os(iOS)
            .padding(.bottom, 12)
            .frame(idealWidth: 440, maxWidth: 460)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { promptHeight = $0 }
            .syncScrollIfNeeded()
            .presentationSizing(.fitted)
            .presentationDetents([.height(promptHeight), .large])
            #else
            .padding(.bottom, 24)
            .frame(width: 420)
            #endif
        }
    }

    private var actionTitle: LocalizedStringResource {
        offer.enabled ? .siloSyncAddLoginAction : .siloSyncEnable
    }

    private func deferOffer() {
        UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
        dismiss()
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
