#if os(tvOS)
import SwiftUI

struct SyncTVView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var code: String?
    @State private var error = false
    @State private var expired = false
    @State private var attempt = 0
    @State private var advertiser = TVPairingAdvertiser()
    @State private var discovery = ReceiverPairingCoordinator()
    @State private var scanned = ReceiverPairingCoordinator()
    @State private var route: Route?
    @State private var advanced = false
    var requiredServer: String? = nil
    var renewal: TVPairingRenewal? = nil
    let onSuccess: ([ReceiverPairingCoordinator.CommittedAccount]) -> Void

    private enum Route { case found, scanned }

    private var active: ReceiverPairingCoordinator? {
        if route == .scanned { return scanned.state == .idle ? nil : scanned }
        if discovery.state == .idle || discovery.state == .linked { return nil }
        return discovery
    }

    var body: some View {
        Group {
            if let active {
                TVPairingReceiverView(coordinator: active) {
                    guard !advanced else { return }
                    advanced = true
                    if renewal == nil { dismiss() }
                    onSuccess(active.committedAccounts)
                }
            } else {
                HStack(spacing: 96) {
                    VStack(alignment: .leading, spacing: 32) {
                        Text(.siloSyncShowQR).font(.title)
                        if error {
                            Text(.siloSyncError)
                            Button(.siloSyncUpdate) { attempt += 1 }
                        } else {
                            if expired { Text(.siloSyncPairExpired) }
                            Text(.siloSyncPairHelp)
                            Label(.siloSyncPairing, systemImage: "iphone").foregroundStyle(.secondary)
                            Button(.commonCancel) { cancel() }
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    if let code { QRCodeView(content: code, size: 440).privacySensitive() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsBackdrop())
        .onExitCommand(perform: renewal == nil ? nil : cancel)
        .onAppear { router.isReceivingCompanionSetup = true }
        .task(id: attempt) { await receive() }
        .task {
            discovery.requiredServer = requiredServer
            discovery.renewal = renewal
            discovery.acceptDiscovery = {
                if route == .found { return true }
                guard route == nil else { return false }
                route = .found
                code = nil
                attempt += 1
                return true
            }
            await advertiser.advertise(state: requiredServer == nil ? .setup : .login, serverIdentity: requiredServer,
                                       while: { route == nil }) { session, stream in
                Task {
                    guard route == nil else { await session.close(); return }
                    await discovery.run(session: session, stream: stream)
                }
            }
        }
        .onChange(of: discovery.state) { _, state in
            if state == .idle {
                advertiser.release()
                if route == .found { restart() }
            }
        }
        .onChange(of: scanned.state) { _, state in
            if state == .idle, route == .scanned { restart() }
        }
        .onDisappear {
            router.isReceivingCompanionSetup = false
            advertiser.stop()
            discovery.acceptDiscovery = nil
            Task { await discovery.cancel(); await scanned.cancel() }
        }
    }

    private func cancel() {
        if renewal != nil { router.leaveSignIn() }
        else { dismiss() }
    }

    private func restart() {
        route = nil
        attempt += 1
    }

    private func receive() async {
        guard route == nil else { return }
        code = nil
        error = false
        do {
            let relay = try SyncRelay()
            code = try await relay.start()
            let nonce = try await relay.acceptSelection {
                guard route == nil, !Task.isCancelled else { return false }
                route = .scanned
                code = nil
                advertiser.stop()
                return true
            }
            try Task.checkCancellation()
            await discovery.cancel()
            scanned.requiredServer = requiredServer
            scanned.renewal = renewal
            let channel = SyncLANReceiver(relay: relay, nonce: nonce)
            await scanned.run(session: channel, stream: channel.stream, sealed: true)
            if !Task.isCancelled, route == .scanned, scanned.state == .idle { restart() }
        } catch SyncFailure.pairExpired {
            if !Task.isCancelled { expired = true; restart() }
        } catch {
            if !Task.isCancelled { code = nil; self.error = true }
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
            while !Task.isCancelled, phase == .active, SyncTVInboxes.shared.hasPendingWork {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await SyncTVInboxes.shared.refresh(pendingOnly: true)
            }
        }
    }
}
#endif
