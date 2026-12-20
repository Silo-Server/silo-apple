#if os(tvOS)
import SwiftUI

/// A hello alone does not reserve the TV. Keep the code available while a
/// nearby phone chooses its account. Retired codes can never claim a retry.
struct TVPairingChoice {
    enum Route { case found, scanned, leaving }
    private(set) var route: Route?
    private(set) var attempt = 0

    mutating func claim(_ candidate: Route, attempt: Int) -> Bool {
        guard self.attempt == attempt, route == nil else { return false }
        route = candidate
        if candidate != .scanned { self.attempt += 1 }
        return true
    }

    mutating func restart() {
        route = nil
        attempt += 1
    }
}

struct TVSetupWelcome: View {
    let name: String
    let code: String?
    let unavailable: Bool
    let retry: () -> Void
    let useRemote: () -> Void
    var backToProfiles: (() -> Void)?
    @FocusState private var focus: Control?
    private enum Control { case remote }

    var body: some View {
        MarqueeTVScreen {
            MarqueeTVStatusChip(text: name, systemImage: "appletv")
        } copy: {
            MarqueeTVStatusChip(text: AppLanguage.string(.setupPhoneChip), showsSpinner: true)
                .padding(.bottom, 36)
            Text(.setupPhoneHeadline)
                .font(.system(size: MarqueeMetrics.heroFont, weight: .heavy))
                .kerning(-2)
                .foregroundStyle(Color.siloOnSurface)
                .accessibilityAddTraits(.isHeader)
            MarqueeTVBody(AppLanguage.string(unavailable
                ? LocalizedStringResource.siloSyncTvCodeUnavailable : .siloSyncTvSetupHelp), size: 32)
                .padding(.top, 28)
            Button(action: useRemote) {
                Label(.siloSyncUseRemote, systemImage: "appletvremote.gen4")
            }
            .buttonStyle(.marquee(.glass, fullWidth: false))
            .focused($focus, equals: .remote)
            .padding(.top, 52)
            if unavailable {
                Button(.commonTryAgain, action: retry)
                    .buttonStyle(.marquee(.plain, fullWidth: false))
                    .padding(.top, 14)
            }
            if let backToProfiles {
                Button(.signInBackToProfiles, action: backToProfiles)
                    .buttonStyle(.marquee(.plain, fullWidth: false))
                    .padding(.top, 14)
            }
        } card: {
            if unavailable {
                MarqueeTVSetupSteps()
            } else {
                MarqueeTVCard {
                    if let code {
                        QRCodeView(content: code, size: 468)
                            .padding(32)
                            .background(.white, in: RoundedRectangle(cornerRadius: 24))
                            .privacySensitive()
                            .accessibilityHidden(true)
                    } else {
                        ProgressView().frame(width: 532, height: 532)
                    }
                }
            }
        }
        .defaultFocus($focus, .remote, priority: .userInitiated)
        .marqueeTVSeedFocus($focus, .remote)
        .onExitCommand(perform: backToProfiles)
    }
}

struct SyncTVView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var code: String?
    @State private var error = false
    @State private var choice = TVPairingChoice()
    @State private var advertiser = TVPairingAdvertiser()
    @State private var discovery = ReceiverPairingCoordinator()
    @State private var scanned = ReceiverPairingCoordinator()
    @State private var advanced = false
    @State private var visible = false
    @FocusState private var fallbackFocus: FallbackControl?
    private enum FallbackControl { case cancel, retry }
    var requiredServer: String? = nil
    var renewal: TVPairingRenewal? = nil
    var setupRoute: AppRouter.AuthState? = nil
    var useRemote: (() -> Void)? = nil
    var backToProfiles: (() -> Void)? = nil
    let onSuccess: ([ReceiverPairingCoordinator.CommittedAccount]) -> Void

    private var current: Bool {
        visible && !advanced && (setupRoute == nil || setupRoute == router.authState)
    }

    private var active: ReceiverPairingCoordinator? {
        switch choice.route {
        case .found: discovery
        case .scanned: scanned
        default: nil
        }
    }

    var body: some View {
        ZStack {
            if let active, active.state != .idle {
                TVPairingReceiverView(coordinator: active) {
                    guard current else { return }
                    advanced = true
                    if setupRoute == nil && renewal == nil { dismiss() }
                    onSuccess(active.committedAccounts)
                }
            } else if choice.route != nil {
                VStack(spacing: 28) {
                    ProgressView()
                    Button(.commonCancel) {
                        if setupRoute != nil { restart() } else { cancel() }
                    }
                    .buttonStyle(.marquee(.plain, fullWidth: false))
                    .focused($fallbackFocus, equals: .cancel)
                }
                .marqueeTVSeedFocus($fallbackFocus, .cancel)
            } else if let useRemote {
                TVSetupWelcome(
                    name: AppleDeviceIdentity.current.name, code: code, unavailable: error,
                    retry: retryCode,
                    useRemote: { leave(useRemote) },
                    backToProfiles: backToProfiles.map { action in { leave(action) } }
                )
            } else {
                HStack(spacing: 96) {
                    VStack(alignment: .leading, spacing: 32) {
                        MarqueeTVStatusChip(text: AppleDeviceIdentity.current.name, systemImage: "appletv")
                        Text(.siloSyncShowQR).font(.title)
                        if error {
                            Text(.siloSyncTvCodeUnavailable)
                            Button(.commonTryAgain, action: retryCode)
                                .focused($fallbackFocus, equals: .retry)
                        } else {
                            Text(.siloSyncTvSetupHelp)
                            Label(.siloSyncPairing, systemImage: "iphone").foregroundStyle(.secondary)
                        }
                        Button(.commonCancel) { cancel() }
                            .focused($fallbackFocus, equals: .cancel)
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .focusSection()
                    if let code {
                        QRCodeView(content: code, size: 440)
                            .padding(24)
                            .background(.white, in: RoundedRectangle(cornerRadius: 20))
                            .privacySensitive()
                            .accessibilityHidden(true)
                    }
                }
                .defaultFocus($fallbackFocus, .cancel)
                .marqueeTVSeedFocus($fallbackFocus, .cancel)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { if setupRoute == nil { SettingsBackdrop() } }
        .onExitCommand(perform: renewal == nil ? nil : cancel)
        .onAppear {
            visible = true
            if setupRoute == nil { router.isReceivingCompanionSetup = true }
        }
        .task(id: current ? choice.attempt : nil) { [attempt = choice.attempt, current] in
            if current { await receive(attempt) }
        }
        .task {
            discovery.requiredServer = requiredServer
            discovery.renewal = renewal
            discovery.acceptDiscovery = { current && choice.route == .found }
            await advertiser.advertise(state: requiredServer == nil ? .setup : .login, serverIdentity: requiredServer,
                                       while: { current && choice.route == nil }) { session, stream in
                Task {
                    guard current, choice.route == nil else { await session.close(); return }
                    await discovery.run(session: session, stream: stream)
                    if discovery.state == .idle { advertiser.release() }
                }
            }
        }
        .onChange(of: discovery.state) { _, state in
            if state == .idle {
                advertiser.release()
                if choice.route == .found { restart() }
            } else if state != .linked, current, choice.claim(.found, attempt: choice.attempt) {
                router.isReceivingCompanionSetup = true
                code = nil
            }
        }
        .onChange(of: scanned.state) { _, state in
            if state == .idle, choice.route == .scanned { restart() }
        }
        .onDisappear {
            visible = false
            router.isReceivingCompanionSetup = false
            advertiser.stop()
            discovery.acceptDiscovery = nil
            Task { await discovery.cancel(); await scanned.cancel() }
        }
    }

    private func retryCode() {
        guard current, choice.route == nil else { return }
        choice.restart()
    }

    private func cancel() {
        if renewal != nil { router.leaveSignIn() }
        else { dismiss() }
    }

    private func leave(_ action: () -> Void) {
        guard current, choice.claim(.leaving, attempt: choice.attempt) else { return }
        advertiser.stop()
        action()
    }

    private func restart() {
        if setupRoute != nil { router.isReceivingCompanionSetup = false }
        choice.restart()
    }

    private func receive(_ attempt: Int) async {
        guard current, choice.route == nil, attempt == choice.attempt else { return }
        code = nil
        error = false
        do {
            let relay = try SyncRelay()
            let link = try await relay.start()
            guard !Task.isCancelled, current, choice.attempt == attempt else { return }
            code = link
            let nonce = try await relay.acceptSelection {
                guard current, !Task.isCancelled, choice.claim(.scanned, attempt: attempt) else { return false }
                router.isReceivingCompanionSetup = true
                code = nil
                return true
            }
            try Task.checkCancellation()
            await discovery.cancel()
            try Task.checkCancellation()
            guard current, choice.route == .scanned, choice.attempt == attempt else { return }
            scanned.requiredServer = requiredServer
            scanned.renewal = renewal
            let channel = SyncLANReceiver(relay: relay, nonce: nonce)
            await scanned.run(session: channel, stream: channel.stream, sealed: true)
            if !Task.isCancelled, choice.route == .scanned, scanned.state == .idle { restart() }
        } catch SyncFailure.pairExpired {
            if !Task.isCancelled, choice.attempt == attempt { restart() }
        } catch {
            if !Task.isCancelled, choice.attempt == attempt { code = nil; self.error = true }
        }
    }
}

struct SyncTVInboxLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.task(id: phase) {
            if phase == .background { SyncTVProfiles.shared.lock() }
            if phase == .active {
                await SyncTVInboxes.shared.refresh()
                await SyncTVProfiles.shared.refreshOpenSession()
            }
        }
        .task(id: phase == .active && SyncTVInboxes.shared.hasPendingWork) {
            if phase == .active { await SyncTVInboxes.shared.retryPending() }
        }
    }
}
#endif
