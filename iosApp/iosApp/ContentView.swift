import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ContentView: View {
    @State var router: AppRouter

    /// macOS passes the app's router so the `Settings` scene acts on the same
    /// session; other platforms let the view own its router.
    @MainActor
    init(router: AppRouter? = nil) {
        _router = State(initialValue: router ?? AppRouter())
    }
    @State private var serverRegistry = ServerRegistry.shared
    @State private var configuration = SessionConfiguration.shared
    @State private var recovery = RecoveryRefresh()
    #if os(iOS)
    /// The app's one audiobook player, shared with CarPlay.
    @State private var audioStore = AudioPlaybackStore.shared
    #else
    @State private var audioStore = AudioPlaybackStore()
    #endif
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var deepLinkCoordinator = SiloDeepLinkCoordinator.shared
    @State private var isApplyingProfileReturnPolicy = false
    #if os(iOS)
    @State private var siloControl = SiloControlClient()
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    #endif
    #if DEBUG
    @State private var debugPlayContentId: String?
    @State private var didAttemptDebugAutoPlay = false
    @State private var didAttemptDebugDiagnostics = false
    #endif
    @State private var didStartInitialStateCheck = false
    @State private var didFinishStartupSplash = false
    @State var serverRecoveryCoordinator = RestoredServerRecoveryCoordinator()
    #if os(iOS) || os(tvOS)
    @State private var diagnosticsModel = DiagnosticsViewModel()
    #endif
    /// Deep link URL received before the auth state was ready. Content links
    /// drain on the next `.authenticated` transition. There is intentionally
    /// only one deferred intent: a newer external URL supersedes an older one.
    @State private var pendingDeepLink: URL?
    #if !os(tvOS)
    @State private var pendingIssueOwner: HTTPRequestIdentity?
    private var pendingIssueRevision: UInt64? {
        guard let pendingIssueOwner, configuration.owner == pendingIssueOwner else { return nil }
        return deepLinkRevision
    }
    #endif
    #if os(iOS)
    /// A TV sign-in link being approved (`silo://device?…`).
    @State private var deviceApprovalLink: DeviceApprovalLink?
    #endif
    /// Monotonically identifies the newest accepted external navigation
    /// intent. Async play lookups must still own this revision before they can
    /// present anything.
    @State private var deepLinkRevision: UInt = 0
    @State private var playDeepLinkTask: Task<Void, Never>?
    #if !os(tvOS)
    @State private var downloadLinkOwner: AccountScope?
    @State private var downloadLinkExpiry: Task<Void, Never>?
    #endif
    /// Shared with every screen that renders cards. Injected, not observed:
    /// nothing here draws from it, and observing it re-ran this whole body on
    /// every publish.
    private let overlayPrefs = OverlayPrefsStore.shared

    /// Server-synced navigation and card presentation for this client family.
    /// The store paints its offline cache first, then reconciles whenever the
    /// authenticated server/profile boundary changes.
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.scenePhase) private var scenePhase
    /// Set when the scene enters the background, so `.active` refreshes only
    /// on a real return to the app.
    @State private var isReturningFromBackground = false
    #if os(iOS)
    /// When the scene last entered the background, for the Home refresh
    /// threshold on return.
    @State private var sceneBackgroundedAt: Date?
    #endif

    // The root modifier chain runs presentedContent -> appEventContent ->
    // sessionTaskContent -> body. Swift 6.2 cannot type-check it as one
    // expression, so it is split into stages; SwiftUI modifier order still
    // follows that reading order.
    /// The identity `authContent` is keyed on. Server setup holds no server
    /// data, and connecting makes the new server active before the app moves
    /// to sign-in; re-keying there would flash a fresh, empty setup screen
    /// between the two.
    private var authContentIdentity: String? {
        if router.authState == .needsServerSetup { return "serverSetup" }
        // Change Account switches server and account underneath the profile
        // flow; the flow's root is rebuilt for the account that opens
        // (`profileFlowRoot`) rather than the whole stack mid-switch.
        if router.authState == .needsProfile { return "profileSelection" }
        if router.isReceivingCompanionSetup { return router.companionRoot }
        return serverRegistry.activeServerId
    }

    private var presentedContent: some View {
        authContent
        // A server change is a hard data boundary even when both servers map
        // to the same auth state. Re-key the routed subtree so profile, home,
        // library, focus, and modal state cannot survive from the old server.
        .id(authContentIdentity)
        // Moving between first-run screens (setup, sign-in, profiles)
        // crossfades instead of cutting, while the brand light stays put
        // behind them. Entering the app itself is not animated here.
        .animation(router.authState.showsMarqueeBackdrop ? .easeInOut(duration: 0.4) : nil, value: router.authState)
        // The first-run backdrop lives outside the re-keyed subtree so it
        // keeps drifting while screens and servers change in front of it.
        .background {
            if router.authState.showsMarqueeBackdrop {
                MarqueeBackdrop()
                    .transition(.opacity)
            }
        }
        // The app builds and loads underneath the splash so the first screen
        // is complete when it lifts. Nothing below may take input or focus
        // until then; on tvOS an enabled hidden page would follow the remote.
        .accessibilityHidden(isShowingStartupSplash)
        #if os(tvOS)
        .disabled(isShowingStartupSplash)
        #endif
        .environment(\.isStartupSplashVisible, isShowingStartupSplash)
        .overlay {
            if isShowingStartupSplash {
                startupSplash
            }
        }
        .modifier(WatchPartyPresentationModifier(router: router))
        .environment(audioStore)
        #if os(iOS)
        .environment(siloControl)
        .modifier(RemotePlaybackRoutingModifier(router: router, siloControl: siloControl))
        .modifier(MetadataCurationHost(router: router, inDetail: false))
        .onReceive(NotificationCenter.default.publisher(for: .metadataItemDidChange)) { note in
            if let event = note.object as? MetadataItemChangeEvent { router.applyMetadataChange(event) }
        }
        #endif
        .environmentObject(overlayPrefs)
        .preferredColorScheme(.dark)
        .modifier(AccountRemovalConfirmationModifier(router: router))
        .modifier(AddProfileFromMenuModifier(router: router))
        #if !os(tvOS)
        .modifier(ProfileOpeningCoverModifier(router: router))
        .modifier(ProfileSwitcherModifier(router: router))
        .alert(LegacyDownloadStorage.noticeMessage, isPresented: Binding(
            get: {
                !isShowingStartupSplash && DownloadManager.shared.legacyDownloadsNoticePending
            },
            set: { if !$0 { DownloadManager.shared.acknowledgeLegacyDownloadsNotice() } }
        )) {
            Button(.shellNoticeOk, role: .cancel) { DownloadManager.shared.acknowledgeLegacyDownloadsNotice() }
        }
        #endif
        #if os(tvOS) && DEBUG
        .modifier(TVFocusDebugActivationModifier())
        #endif
        #if os(iOS)
        .companionPairingCard(
            enabled: !isShowingStartupSplash,
            authState: router.authState
        )
        .sheet(item: $deviceApprovalLink) { link in
            DeviceLinkApprovalView(link: link, onAddServer: { url in
                // Add the server, then come back to this link once signed in.
                deviceApprovalLink = nil
                pendingDeepLink = link.url
                router.prefillServerSetup(with: url)
                router.resetToServerSetup()
            }, onSignIn: { server, pending in
                // Sign in to that saved server again, then come back here.
                deviceApprovalLink = nil
                router.signIn(forTVApproval: pending, on: server)
            }, onAddAccount: { server, pending, choosingAccount in
                deviceApprovalLink = nil
                router.addAccount(forTVApproval: pending, on: server, choosingAccount: choosingAccount)
            }, onClose: { deviceApprovalLink = nil })
        }
        #endif
        #if DEBUG
        .modifier(DebugPlayerPresentationModifier(
            contentId: debugPlayContentId,
            isPresented: debugPlayerPresentation,
            router: router,
            overlayPrefs: overlayPrefs
        ))
        #endif
        #if os(iOS) || os(tvOS)
        .modifier(DiagnosticsPromptPresentationModifier(
            model: diagnosticsModel,
            isEnabled: router.authState == .authenticated && !isShowingStartupSplash && !skipsDiagnosticsPrompt
        ))
        #endif
    }

    #if os(iOS) || os(tvOS)
    /// A script that drives the app must not press the prompt's buttons.
    private var skipsDiagnosticsPrompt: Bool {
        #if DEBUG
        AgentAutomation.skipsPrompts
        #else
        false
        #endif
    }
    #endif

    private var appEventContent: some View {
        presentedContent
        .onChange(of: isShowingStartupSplash) { _, isShowing in
            if !isShowing { startupContentRevealed() }
        }
        .onChange(of: deepLinkCoordinator.pendingURL) { _, _ in
            drainIncomingDeepLink()
        }
        .onChange(of: currentDeepLinkIdentity) { _, _ in
            playDeepLinkTask?.cancel()
            playDeepLinkTask = nil
        }
        .onAppear {
            drainIncomingDeepLink()
            // Reachability recovery edge for a sticky update-required verdict
            // (see `ConnectionMonitor.onContractRecheckNeeded`). Idempotent,
            // so repeated appearances just reinstall the same closure.
            ConnectionMonitor.shared.onContractRecheckNeeded = {
                Task { await AuthService.shared.refreshActiveServerName() }
            }
            #if os(iOS) || os(tvOS)
            // The first frame SwiftUI actually produced. A launch whose
            // breadcrumbs stop at `process_start` never got here, which
            // separates a failure in static/scene setup from one in the
            // startup work `authContent` drives below.
            LaunchTimeline.recordRootViewAppeared()
            #endif
            #if os(tvOS)
            ExitSentinel.shared.appDidEnterForeground()
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .siloSessionExpired)) { notification in
            guard let event = notification.object as? SessionExpiryEvent,
                  event.disposition == .persistentSessionCleared else { return }
            Task { @MainActor in
                // Delivery is asynchronous. Revalidate at the destructive
                // consumer so a same-server login that replaced this epoch
                // after posting cannot be routed back to login.
                guard await TokenStore.shared.shouldConsumeSessionExpiryEvent(event) else { return }
                audioStore.dismissFullPlayer()
                Task { await audioStore.player.close() }
                // Not a sign-out: the account stays saved, waiting to sign in
                // again, and its downloads stay (spec §4.4).
                router.expiredSession()
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .carPlayProfileSelected)) { note in
            guard let scope = note.object as? AccountScope, scope == AccountScope.current,
                  scope.profileId != nil else { return }
            audioStore.dismissFullPlayer()
            router.resetAfterServerResolution(to: .authenticated)
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .siloProfileVerificationRequired)) { notification in
            guard let event = notification.object as? ProfileVerificationRequiredEvent else { return }
            Task { await AuthService.shared.recoverFromProfileVerificationRequired(event) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .siloProfileSelectionRequired)) { note in
            #if os(iOS)
            // A CarPlay server switch can complete after its saved account
            // has been removed. The old server's Home no longer applies.
            if let destination = note.object as? String, destination == serverRegistry.activeServerId,
               AuthService.shared.openAccount == nil {
                audioStore.dismissFullPlayer()
                router.routeWithoutSignedInAccount()
                return
            }
            #endif
            guard shouldPresentProfileSelectionAfterRecovery(
                isLoggedIn: AuthService.shared.isLoggedIn,
                activeProfileID: AuthService.shared.profileId
            ) else { return }
            // The profile that owned any open player is gone. Close video and
            // audio as the background-return policy does, so neither keeps
            // reporting progress without a profile nor reopens after the
            // user verifies again. The account, downloads and server stay.
            router.presentedPlayer = nil
            audioStore.dismissFullPlayer()
            Task { await audioStore.player.close() }
            // The picker stays up even with one profile left. Opening that
            // profile at once would move the person to it unasked, and
            // returns to Home fast enough that the previous profile's
            // screens are kept.
            router.pickerRequestedByPerson = true
            router.showProfileSelection()
        }
        .onChange(of: serverRegistry.activeServerId) { previousServerID, activeServerID in
            guard previousServerID != activeServerID,
                  router.authState == .needsServerSetup,
                  !router.isReceivingCompanionSetup,
                  shouldPresentProfileSelectionAfterRecovery(
                      isLoggedIn: AuthService.shared.isLoggedIn,
                      activeProfileID: AuthService.shared.profileId
                  ) else { return }
            // A server and account were added on the setup screen outside a
            // phone's session. During one, a phone may push several sign-ins
            // and the setup screen routes on when it ends (contract §B.7);
            // leaving it at the first would end the session.
            router.skipsSingleProfilePicker = true
            router.showProfileSelection()
        }
        #if os(iOS) || os(tvOS)
        .onReceive(NotificationCenter.default.publisher(for: .diagnosticsPendingReportCreated)) { _ in
            guard router.authState == .authenticated else { return }
            Task { await diagnosticsModel.handleForeground() }
        }
        // Memory pressure is the one launch/runtime failure the user perceives
        // as "it just closed" and that leaves no other trace: the jetsam kill
        // that usually follows produces no termination notification and no
        // crash report the app can see. One warning-level breadcrumb followed
        // by silence is the readable signature of that outcome.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didReceiveMemoryWarningNotification
        )) { _ in
            LaunchTimeline.recordMemoryWarning(state: Self.diagnosticsScenePhase(scenePhase))
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willTerminateNotification
        )) { _ in
            // Recorded before ExitSentinel disarms so a clean shutdown is
            // distinguishable from an abnormal exit at the same point in the
            // timeline: the abnormal one simply lacks this line.
            LaunchTimeline.recordTermination(state: Self.diagnosticsScenePhase(scenePhase))
            #if os(tvOS)
            ExitSentinel.shared.appWillTerminate()
            #endif
        }
        #endif
        #if os(tvOS)
        .onReceive(NotificationCenter.default.publisher(for: .temporaryRemoteAuthExpired)) { notification in
            guard let event = notification.object as? SessionExpiryEvent,
                  event.disposition == .temporarySessionExpired else { return }
            Task { @MainActor in
                guard await TokenStore.shared.shouldConsumeSessionExpiryEvent(event) else { return }
                TVControlReceiver.shared.temporaryAuthExpired(expected: event)
            }
        }
        #endif
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            markProfileAwayStartForTermination()
        }
        #endif
    }

    /// What the local route depends on: the active server's saved address and
    /// identity, and whether the app is signed in.
    private var localRouteKey: String {
        let server = serverRegistry.activeServer
        return [server?.id, server?.url, server?.verifiedServerId,
                router.authState == .authenticated ? "signed-in" : "signed-out"]
            .map { $0 ?? "-" }.joined(separator: "|")
    }

    struct ConfigurationKey: Equatable {
        let signedIn: Bool
        let server: String?
        let profile: String?
        let generation: UInt64
        let switching: Bool
    }

    private var configurationKey: ConfigurationKey {
        ConfigurationKey(signedIn: router.authState == .authenticated,
                         server: serverRegistry.activeServerId, profile: serverRegistry.activeProfileId,
                         generation: configuration.generation, switching: configuration.switchingAccounts)
    }

    #if os(iOS) || os(tvOS)
    struct RemoteActivity: Equatable {
        let profile: ConfigurationKey
        let enabled: Bool

        init(profile: ConfigurationKey, phase: ScenePhase, isReturning: Bool, hasPlayer: Bool, showingSplash: Bool,
             pictureInPicture: Bool) {
            self.profile = profile
            // Playback goes on under Control Center, a banner, the app switcher
            // or a system dialog, which make the scene inactive. It is inactive
            // on the way back from the background as well, but would decline an
            // invitation that waits there.
            var isOnScreen = phase == .active || phase == .inactive && !isReturning
            #if os(tvOS)
            // A TV is inactive under its screen saver too. Nobody should send a
            // film there.
            if phase == .inactive, !hasPlayer { isOnScreen = false }
            #endif
            // Keep the same polling task while AVKit takes over the playing session.
            enabled = profile.signedIn && !profile.switching && !showingSplash && (isOnScreen || pictureInPicture)
        }
    }

    private var remoteActivity: RemoteActivity {
        #if os(iOS)
        let engaged = pictureInPicture.isEngaged
        #else
        let engaged = false
        #endif
        return RemoteActivity(profile: configurationKey, phase: scenePhase, isReturning: isReturningFromBackground,
                              hasPlayer: SiloRemoteDevices.shared.staysInactive(router),
                              showingSplash: isShowingStartupSplash, pictureInPicture: engaged)
    }

    private var remoteEventContent: some View {
        let devices = SiloRemoteDevices.shared
        let activity = remoteActivity
        return appEventContent
            #if os(iOS)
            .onChange(of: scenePhase, initial: true) { _, phase in
                devices.sceneIsActive = phase == .active
                if phase == .background { devices.enteredBackground() }
            }
            .onAppear { devices.control = siloControl }
            #endif
            .task(id: activity) {
                guard activity.enabled, !Task.isCancelled else { return }
                await devices.run(router: router, audio: audioStore) {
                    #if os(iOS)
                    siloControl.hideRemoteControl()
                    #endif
                }
            }
            .modifier(SiloRemoteOverlayModifier(devices: devices))
    }
    #else
    private var remoteEventContent: some View { appEventContent }
    #endif

    private var sessionTaskContent: some View {
        remoteEventContent
        #if DEBUG
        .task {
            // Debug: auto-play from launch argument -debugPlay <contentId>
            if let idx = CommandLine.arguments.firstIndex(of: "-debugPlay"),
               idx + 1 < CommandLine.arguments.count {
                let contentId = CommandLine.arguments[idx + 1]
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                debugPlayContentId = contentId
            }
        }
        .task {
            await maybeDebugAutoLogin()
        }
        #if os(iOS) || os(tvOS)
        .onAppear {
            AgentAutomation.shared.start(.init(router: router, audio: audioStore, diagnostics: diagnosticsModel) {
                isShowingStartupSplash
            })
        }
        #endif
        #endif
        .task(id: router.authState) {
            if router.authState != .authenticated {
                if router.authState != .loading { configuration.leaveProfile() }
                WatchPartySession.shared.leave(forgetRecent: router.authState != .loading && router.authState != .needsProfile)
                playDeepLinkTask?.cancel()
                playDeepLinkTask = nil
            }
            #if os(iOS) || os(tvOS)
            if router.authState != .authenticated {
                // The initial `.loading` state is not an identity boundary.
                // Keep the previous run's persisted breadcrumbs and playback
                // sessions intact until tvOS can capture any abnormal-exit
                // leftover after restored authentication resolves. Explicit
                // profile/server switches and sign-out own their destructive
                // cleanup paths separately.
                DiagnosticsCoordinator.authenticationStateBecameUnavailable()
                diagnosticsModel.reset()
            }
            #endif
            #if DEBUG
            await maybeAutoPlayForDebug()
            #endif
            #if os(iOS)
            if router.authState == .authenticated || router.authState == .needsProfile {
                // A TV approval that waited for this sign-in ("Sign in",
                // "Not you?" › another account, or a newly added server).
                // Approval is account-level, so it reopens before a profile
                // is picked; other links still wait for one.
                if let link = router.takePendingDeviceApproval() {
                    pendingDeepLink = link.url
                }
                if router.authState == .needsProfile, let url = pendingDeepLink, DeviceApprovalLink(url: url) != nil {
                    pendingDeepLink = nil
                    handleDeepLink(url, revision: deepLinkRevision)
                }
            }
            #endif
            if router.authState == .authenticated {
                #if DEBUG && (os(iOS) || os(tvOS))
                if CommandLine.arguments.contains("-debugWatchParty") || CommandLine.arguments.contains("-debugWatchPartyCode") {
                    router.navigate(to: .watchParty)
                }
                #endif
                let hasPendingDeepLink = pendingDeepLink != nil
                drainPendingDeepLinkIfReady()
                #if os(tvOS)
                restoreTrailerReturnIfNeeded(hasPriorityLaunchIntent: hasPendingDeepLink)
                await ExitSentinel.shared.captureLeftoverIfNeeded()
                #endif
            }
        }
        // A signed-in profile reads the server's speed reading at once, so a
        // start in the first seconds sends it; the speed test waits a few
        // seconds for the first screen to settle. The server task below also
        // hands over each server it commits.
        .task(id: router.authState == .authenticated) {
            await handOffSignedInSession()
        }
        // Work that can prompt the user, or that competes with the first
        // screen for bandwidth, waits until the splash has lifted.
        .task(id: isAuthenticatedAppVisible) {
            guard isAuthenticatedAppVisible else { return }
            #if !os(tvOS)
            DownloadManager.shared.resumeSyncAfterReveal()
            #endif
            #if os(iOS) || os(tvOS)
            await diagnosticsModel.handleForeground()
            #endif
            #if os(iOS)
            await ApplePushRegistrationCoordinator.shared.prepareForAuthenticatedProfile()
            #endif
        }
        #if !os(tvOS)
        .task(id: configurationKey) {
            guard router.authState == .authenticated, !configuration.switchingAccounts,
                  await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled,
                  TokenStore.shared.temporaryOwnerSnapshot == nil,
                  HTTPRequestIdentity.activeProfile() != nil else { return }
            await DownloadManager.shared.onAppActive { isAuthenticatedAppVisible }
        }
        .onChange(of: DownloadManager.shared.selectedAccess) { _, access in
            if access == .usable { drainPendingDeepLinkIfReady() }
        }
        .onChange(of: DownloadManager.shared.capabilityDecision) { _, decision in
            guard let decision, decision == AccountScope.current else { return }
            drainPendingDeepLinkIfReady()
        }
        .onChange(of: configuration.generation) { _, _ in
            if downloadLinkOwner != nil { cancelDownloadLink() }
        }
        .onChange(of: router.path.count) { _, _ in cancelDownloadLink() }
        #if os(iOS)
        .onChange(of: router.activeDestinationID) { _, _ in cancelDownloadLink() }
        .onChange(of: router.presentedPlayer == nil) { _, closed in
            if closed, pendingIssueOwner != nil { drainPendingDeepLinkIfReady() }
        }
        #endif
        #endif
        #if DEBUG
        #if os(iOS) || os(tvOS)
        .task(id: router.authState) {
            await maybeSendDiagnosticsForDebug()
        }
        #endif
        #endif
        .task(id: configurationKey) {
            guard router.authState == .authenticated, !configuration.switchingAccounts,
                  await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled else { return }
            configuration.seed()
            await configuration.refresh(reason: "session_hydrate")
        }
        .onChange(of: ConnectionMonitor.shared.isServerReachable) { _, reachable in
            guard isProfileInUse else { return }
            #if !os(tvOS)
            if !reachable { drainPendingDeepLinkIfReady() }
            #endif
            if reachable, recovery.serverIsBack(for: configuration.generation) { refreshAfterOutage() }
        }
        .onChange(of: recovery.due) {
            let isWanted = isProfileInUse && ConnectionMonitor.shared.isServerReachable
            if recovery.claim(for: configuration.generation, if: isWanted) { refreshAfterOutage() }
        }
        .task(id: serverRegistry.activeServerId) {
            // ServerRegistry publishes the destination ID while its identity
            // transition lease is still held. Wait before reading or
            // retargeting any server-scoped state so this task cannot race the
            // final token commit. A superseded SwiftUI task is cancelled while
            // queued and must perform no work for the stale destination.
            guard await HTTPClient.shared.waitForRequestDispatchOpen() else { return }
            guard !Task.isCancelled else { return }
            #if os(iOS) || os(tvOS)
            diagnosticsModel.reset()
            #endif
            // `activeServerId` changes before ServerRegistry finishes its
            // async token retarget. Complete that boundary here before any
            // server-scoped overlay request, then clear and rehydrate even
            // when the destination remains `.authenticated`.
            await TokenStore.shared.switchActiveServer(
                serverId: serverRegistry.activeServerId ?? ""
            )
            guard !Task.isCancelled else { return }
            // A restored session can reach `.authenticated` before this
            // commit, and a server switch can stay `.authenticated` across
            // it, so the speed scheduler follows the committed server here.
            await handOffSignedInSession()
            Task { await AuthService.shared.refreshActiveServerName() }
            if router.authState == .authenticated {
                // Keep household profiles current across server switches so the
                // native toolbar profile menu stays reconciled without per-tab fetches.
                StartupContentPrefetcher.prefetchProfiles()
                #if os(iOS) || os(tvOS)
                await diagnosticsModel.handleForeground()
                #endif
            }
        }
        // The local route follows the active server, its identity and whether
        // the app is signed in to it (LocalRouteController).
        .task(id: localRouteKey) {
            guard await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled else { return }
            LocalRouteController.shared.update(
                activeServer: serverRegistry.activeServer,
                isSignedIn: router.authState == .authenticated
            )
        }
        .task(id: serverRegistry.activeProfileId) {
            #if os(iOS) || os(tvOS)
            diagnosticsModel.reset()
            #endif
            #if os(iOS) || os(tvOS)
            if router.authState == .authenticated { await diagnosticsModel.handleForeground() }
            #endif
        }
    }

    var body: some View {
        sessionTaskContent
        // The speed scheduler starts out in the background and follows the
        // scene from its first phase, so a launch into the background reads
        // and tests nothing.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { BandwidthProbeScheduler.shared.setForeground(true) }
        }
        .onChange(of: scenePhase) { _, newPhase in
            #if os(iOS) || os(tvOS)
            // Single funnel for every scene edge. `LaunchTimeline` decides the
            // tier (`.inactive` is verbose noise; active/background are the
            // timeline) and stamps the inter-phase `duration_ms`.
            LaunchTimeline.recordScenePhase(Self.diagnosticsScenePhase(newPhase))
            #endif
            switch newPhase {
            case .active:
                LocalRouteController.shared.sceneDidBecomeActive()
                BandwidthProbeScheduler.shared.setForeground(true)
            case .background:
                #if os(iOS)
                if !SessionBootstrap.shared.isCarPlayConnected {
                    LocalRouteController.shared.sceneDidEnterBackground()
                }
                #else
                LocalRouteController.shared.sceneDidEnterBackground()
                #endif
                BandwidthProbeScheduler.shared.setForeground(false)
            default: break
            }
            #if os(iOS)
            switch newPhase {
            case .active:
                siloControl.appDidBecomeActive()
                DownloadManager.shared.sceneDidBecomeActive()
            case .background:
                siloControl.appDidEnterBackground()
                // Keep series monitoring alive while backgrounded; only
                // worth a wake when the profile can download at all.
                if DownloadManager.shared.downloadsEnabled {
                    DownloadBackgroundRefresh.schedule()
                }
            default:
                break
            }
            #endif
            #if os(tvOS)
            switch newPhase {
            case .active:
                ExitSentinel.shared.appDidEnterForeground()
            case .background:
                ExitSentinel.shared.appDidEnterBackground()
                // Back on the switch picker reopens a profile without its PIN
                // only while the person is still at the TV.
                router.forgetProfileSwitchReturn()
            default:
                break
            }
            #endif

            // Foreground recovery edge for a sticky update-required verdict:
            // a server upgraded while the app was backgrounded never trips
            // the reachability edge, so re-probe here. A failed probe leaves
            // the verdict untouched.
            if newPhase == .active, ConnectionMonitor.shared.isServerUpdateRequired {
                Task { await AuthService.shared.refreshActiveServerName() }
            }

            if newPhase == .background {
                isReturningFromBackground = true
                #if os(iOS)
                sceneBackgroundedAt = .now
                #endif
                markProfileAwayStartIfNeeded()
                return
            }
            // The first activation of a cold launch happens under the splash,
            // where the launch path already does this work. A return while
            // the splash is still up is handled when it lifts.
            guard !isShowingStartupSplash else { return }
            // Control Center, banners, and the app switcher pass through
            // `.inactive` without backgrounding; only a real return refreshes.
            guard newPhase == .active else { return }
            handleReturnFromBackgroundIfNeeded()
        }
        .onChange(of: audioStore.player.isPlaying) { _, _ in
            updateProfileAwayStartForBackgroundPlayback()
        }
        #if os(iOS)
        .onChange(of: pictureInPicture.isEngaged) { _, _ in
            updateProfileAwayStartForBackgroundPlayback()
        }
        #endif
        .modifier(ConfigurationVisibility(authenticated: router.authState == .authenticated
            && (keepsProfileActiveInBackground || !launchPreferences.requiresSelectionAfterBackground())))
        .modifier(RequestsScreensCloser(router: router))
        #if !os(tvOS)
        .task(id: pendingIssueRevision) {
            guard let owner = pendingIssueOwner, configuration.owner == owner else { return }
            await IssueStore.shared.resolvePendingLink(for: owner)
        }
        .onChange(of: IssueStore.shared.resolved) { _, resolved in
            if resolved, pendingDeepLink?.host?.lowercased() == "issues" { drainPendingDeepLinkIfReady() }
        }
        .onChange(of: configuration.generation) { _, _ in
            guard pendingIssueOwner != nil else { return }
            pendingIssueOwner = nil
            if pendingDeepLink?.host?.lowercased() == "issues" { pendingDeepLink = nil }
        }
        #endif
    }

    private var isAuthenticatedAppVisible: Bool {
        router.authState == .authenticated && !isShowingStartupSplash
    }

    /// Someone uses the open profile, and it need not be chosen again first.
    private var isProfileInUse: Bool {
        isAuthenticatedAppVisible && scenePhase == .active &&
            (keepsProfileActiveInBackground || !launchPreferences.requiresSelectionAfterBackground())
    }

    private func refreshAfterOutage() {
        Task { await configuration.refresh(reason: "reconnect", force: true) }
        #if !os(tvOS)
        Task { await DownloadManager.shared.ensureCapability(force: true) }
        #endif
    }

    /// Hands the signed-in session to the speed scheduler, and sends the plan
    /// summaries an earlier run kept for it.
    private func handOffSignedInSession() async {
        let scheduler = BandwidthProbeScheduler.shared
        // Video players register themselves when their playback starts.
        // An audiobook loading holds tests off as well as one playing.
        scheduler.isMediaActive = { [audioStore] in
            audioStore.player.isPlaying || audioStore.player.isLoading || audioStore.player.engineState == .loading
        }
        guard router.authState == .authenticated else {
            scheduler.setActiveServer(nil)
            return
        }
        // Captures only a committed identity, never one mid-transition.
        guard await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled else { return }
        let auth = await TokenStore.shared.captureOrdinaryRequestAuth()
        // The session may have ended while this hand-off waited: a sign-out
        // handed over meanwhile must not be undone by a stale sign-in.
        guard !Task.isCancelled, router.authState == .authenticated else { return }
        scheduler.setActiveSession(auth.map {
            BandwidthProbeSession(
                serverId: $0.account.serverId,
                credentialGeneration: $0.account.credentialGenerationID,
                profileId: $0.profileId
            )
        })
        // Authentication can finish before the server switch commits its
        // credentials. Both paths reach this handoff with a usable profile.
        if let auth, auth.profileId != nil, WatchPartyEntry.isEnabled {
            Task { await WatchPartySession.shared.refreshSupportIfNeeded(for: auth) }
        }
        // Plan summaries an earlier run kept for this server and profile,
        // because the app ended before their plans did.
        if let auth { await PlanSummaryJournal.shared.replay(as: auth) }
    }

    /// Background audio, PiP, a playing channel, and an authenticated CarPlay
    /// session are still active use of the selected profile, so their running
    /// time does not count toward a profile-selection timeout. A channel or
    /// CarPlay cannot bring back a time that has already run out.
    private var keepsProfileActiveInBackground: Bool {
        if audioStore.player.isPlaying { return true }
        #if os(iOS)
        if pictureInPicture.isEngaged { return true }
        if LiveTVStore.shared.stream.isPlaying || SessionBootstrap.shared.isCarPlayAuthenticated,
           !launchPreferences.requiresSelectionAfterBackground() {
            return true
        }
        #endif
        return false
    }

    private func markProfileAwayStartIfNeeded(at date: Date = .now) {
        guard router.authState == .authenticated,
              AuthService.shared.profileId != nil else { return }
        launchPreferences.markBackgrounded(at: date, stillInUse: keepsProfileActiveInBackground)
    }

    /// macOS does not reliably publish a background scene phase before Cmd-Q.
    /// Termination always ends active playback, so it starts an away interval
    /// even when media was still playing at the time of the notification.
    private func markProfileAwayStartForTermination(at date: Date = .now) {
        guard AuthService.shared.isLoggedIn,
              AuthService.shared.profileId != nil else { return }
        launchPreferences.markBackgrounded(at: date)
    }

    /// If background playback starts, hold the away clock. If it later stops
    /// while Silo is still hidden, begin a fresh interval at that point.
    private func updateProfileAwayStartForBackgroundPlayback() {
        guard scenePhase == .background else { return }
        if keepsProfileActiveInBackground {
            launchPreferences.holdAwayInterval()
        } else {
            markProfileAwayStartIfNeeded()
        }
    }

    /// Turn an expired away interval into the same durable identity boundary
    /// as an explicit profile switch. The account and remembered-profile hint
    /// remain available to Who's Watching, or to Change Account, which shows
    /// in its place when several accounts are saved.
    @MainActor
    private func applyProfileReturnPolicy() async {
        guard !isApplyingProfileReturnPolicy,
              router.authState == .authenticated,
              !keepsProfileActiveInBackground,
              launchPreferences.requiresSelectionAfterBackground(),
              let expectedProfileID = AuthService.shared.profileId else {
            return
        }
        isApplyingProfileReturnPolicy = true
        defer { isApplyingProfileReturnPolicy = false }

        // Retire player UI and audio state while the old profile still owns
        // request identity, then close the HTTP dispatch gate and clear every
        // profile-scoped cache through AuthService.
        router.presentedPlayer = nil
        audioStore.dismissFullPlayer()
        await audioStore.player.close()

        guard router.authState == .authenticated,
              !keepsProfileActiveInBackground,
              launchPreferences.requiresSelectionAfterBackground() else {
            return
        }
        var deactivated = await AuthService.shared.deactivateProfile(
            preserveRememberedProfile: true,
            markSelectionRequired: true,
            expectedProfileID: expectedProfileID
        )
        #if os(tvOS)
        if !deactivated {
            let endedTemporaryIdentity = await RemotePlaybackIdentityManager.shared.end()
            let hasTemporaryIdentity = await TokenStore.shared.hasTemporaryScope()
            guard endedTemporaryIdentity || !hasTemporaryIdentity else {
                return
            }
            guard router.authState == .authenticated,
                  !keepsProfileActiveInBackground,
                  launchPreferences.requiresSelectionAfterBackground(),
                  AuthService.shared.profileId == expectedProfileID else {
                return
            }
            deactivated = await AuthService.shared.deactivateProfile(
                preserveRememberedProfile: true,
                markSelectionRequired: true,
                expectedProfileID: expectedProfileID
            )
        }
        #endif
        guard deactivated else { return }
        router.showProfileSelectionAfterReturn()
    }

    #if os(iOS) || os(tvOS)
    private static func diagnosticsScenePhase(_ phase: ScenePhase) -> String {
        switch phase {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
    #endif

    /// The splash always plays to the end. It also stays up while the stored
    /// route is still unresolved, which only a very slow Keychain can cause.
    private var isShowingStartupSplash: Bool {
        !didFinishStartupSplash || router.authState == .loading
    }

    private var startupSplash: some View {
        StartupSplashView {
            #if os(iOS) || os(tvOS)
            LaunchTimeline.recordSplashFinished()
            #endif
            configuration.mark("splash finished")
            didFinishStartupSplash = true
        }
        .task {
            guard !didStartInitialStateCheck else { return }
            didStartInitialStateCheck = true
            #if os(iOS) || os(tvOS)
            LaunchTimeline.recordInitialStateCheckStarted()
            #endif
            await checkInitialState()
        }
    }

    #if DEBUG
    private var debugPlayerPresentation: Binding<Bool> {
        Binding(
            get: { debugPlayContentId != nil },
            set: { if !$0 { debugPlayContentId = nil } }
        )
    }
    #endif

    /// Resolves a `silo://` URL (or its legacy `continuum://` alias) to a
    /// navigation action. Supported shapes:
    /// - `silo://item/{contentId}` — push the detail screen
    /// - `silo://play/{contentId}` — push the player (resume from
    ///   last known position)
    /// - `silo://downloads` — select the Downloads tab (local
    ///   download notifications)
    /// - `silo://watch-party?server=…&token=…` — join a Watch Party
    ///   invitation (see `WatchPartyInvitation`)
    /// - `silo://search?q={term}` — open Search with `term` filled in
    ///   (Siri's in-app search; see `SiriSearchLink`)
    /// - `silo://cast?host=…&port=…&id=…` — connect the remote to the Roku
    ///   whose pairing code was scanned (iOS; see `SiloControlPairingLink`)
    ///
    /// If the auth state isn't ready yet, the link is queued in
    /// `pendingDeepLink` until startup commits its initial route.
    private func drainIncomingDeepLink() {
        guard let url = deepLinkCoordinator.consumePendingURL() else { return }
        acceptDeepLink(url)
    }

    private func drainPendingDeepLinkIfReady() {
        guard let url = pendingDeepLink else { return }
        #if !os(tvOS)
        // Only a link already admitted by handleDeepLink can own a timer.
        if let owner = downloadLinkOwner {
            guard owner == AccountScope.current else {
                cancelDownloadLink()
                return
            }
            guard !shouldWaitForDownloadCapability(url) else { return }
            downloadLinkExpiry?.cancel()
            downloadLinkOwner = nil
        }
        #endif
        pendingDeepLink = nil
        handleDeepLink(url, revision: deepLinkRevision)
    }

    #if !os(tvOS)
    private func cancelDownloadLink() {
        downloadLinkExpiry?.cancel()
        downloadLinkOwner = nil
        if pendingDeepLink?.host?.lowercased() == "downloads" { pendingDeepLink = nil }
    }

    private func bindDownloadLink(_ url: URL) {
        guard downloadLinkOwner == nil, router.authState == .authenticated,
              let scope = AccountScope.current, scope.profileId != nil else { return }
        downloadLinkOwner = scope
        let revision = deepLinkRevision
        downloadLinkExpiry = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard revision == deepLinkRevision, downloadLinkOwner == scope else { return }
            // Last opportunity to serve a slow check from local media.
            // Never transfer this intent to a different owner or queue it again.
            let local = AccountScope.current == scope && DownloadManager.shared.selectedAccess == .usable
            cancelDownloadLink()
            guard local, isAuthenticatedAppVisible, !launchPreferences.requiresSelectionAfterBackground() else { return }
            #if os(iOS)
            guard pushAdmission(for: url) == .open else { return }
            #endif
            openDownloadsTab()
        }
    }
    #endif

    private func openDownloadsTab() {
        // Select the tab rather than pushing the route — a push stacks
        // a duplicate Downloads screen when that tab is already showing,
        // and hides the tab context from anywhere else.
        #if os(iOS)
        router.popToRoot(for: .app(.downloads))
        #else
        router.popToRoot()
        #endif
        router.switchTab(to: .downloads)
    }

    private func shouldWaitForDownloadCapability(_ url: URL) -> Bool {
        #if os(tvOS)
        false
        #else
        let downloads = DownloadManager.shared
        return url.host?.lowercased() == "downloads" &&
            (!downloads.isLoaded(AccountScope.current) || (downloads.capabilityDecision != AccountScope.current &&
                !(downloads.downloadsEnabled && !ConnectionMonitor.shared.isServerReachable)))
        #endif
    }

    /// Accept a newly delivered external navigation intent. Navigation is
    /// deliberately last-write-wins: replacing an older deferred URL and
    /// cancelling its async play lookup prevents stale startup work from
    /// overriding the user's newest tap.
    private func acceptDeepLink(_ url: URL) {
        #if !os(tvOS)
        cancelDownloadLink()
        pendingIssueOwner = nil
        #endif
        deepLinkRevision &+= 1
        pendingDeepLink = nil
        #if os(iOS)
        // A TV approval waiting for a sign-in, or its card on screen, is an
        // older intent too. A newer approval link presents its own card.
        _ = router.takePendingDeviceApproval()
        deviceApprovalLink = nil
        #endif
        playDeepLinkTask?.cancel()
        playDeepLinkTask = nil
        handleDeepLink(url, revision: deepLinkRevision)
    }

    #if os(iOS)
    private func pushAdmission(for url: URL) -> ApplePushDeepLinkCoordinator.Admission {
        ApplePushDeepLinkCoordinator.admission(
            for: url,
            profileInUse: router.authState == .authenticated && !launchPreferences.requiresSelectionAfterBackground(),
            activeServer: serverRegistry.activeServer,
            activeProfileID: serverRegistry.activeProfileId
        )
    }
    #endif

    private func handleDeepLink(_ url: URL, revision: UInt) {
        // Nothing opens over the startup splash; `startupContentRevealed`
        // replays the link once it lifts.
        guard !isShowingStartupSplash else {
            pendingDeepLink = url
            return
        }
        #if os(iOS)
        // A notification from another server or profile does not navigate,
        // whichever branch below its link would take. A link held for
        // profile selection is decided again for the profile chosen.
        switch pushAdmission(for: url) {
        case .open: break
        case .wait:
            pendingDeepLink = url
            return
        case .drop:
            return
        }
        // A TV sign-in code from the web approval page. Approval is
        // account-level: it waits for a signed-in session, not a profile.
        if let link = DeviceApprovalLink(url: url) {
            guard router.authState == .authenticated || router.authState == .needsProfile else {
                pendingDeepLink = url
                return
            }
            deviceApprovalLink = link
            return
        }
        // A Roku's pairing code, scanned with the Camera. The remote needs a
        // profile on the Roku's server to connect under.
        if let link = SiloControlPairingLink(url: url) {
            guard router.authState == .authenticated,
                  !launchPreferences.requiresSelectionAfterBackground() else {
                pendingDeepLink = url
                return
            }
            Task { await siloControl.connect(pairingLink: link) }
            return
        }
        #endif
        if WatchPartyEntry.isEnabled, WatchPartyInvitation(url: url) != nil {
            guard router.authState == .authenticated,
                  !launchPreferences.requiresSelectionAfterBackground() else {
                pendingDeepLink = url
                return
            }
            let identity = currentDeepLinkIdentity
            playDeepLinkTask = Task { @MainActor in
                guard canCompletePlayDeepLink(revision: revision, identity: identity) else { return }
                router.navigate(to: .watchParty)
                let joined = await WatchPartySession.shared.join(invitation: url.absoluteString)
                guard canCompletePlayDeepLink(revision: revision, identity: identity) else { return }
                if joined && WatchPartySession.shared.playbackContext == nil { router.dismissItemDetail() }
                if deepLinkRevision == revision { playDeepLinkTask = nil }
            }
            return
        }
        guard SiloURLScheme.isAppURL(url),
              let host = url.host?.lowercased() else { return }

        // A content link received while the app is returning must not race the
        // timeout lock and briefly open data for the previous profile. The
        // authenticated-state task drains it after profile selection succeeds.
        guard !launchPreferences.requiresSelectionAfterBackground() else {
            pendingDeepLink = url
            return
        }

        #if !os(tvOS)
        if host == "issues" {
            guard let link = IssueLink(path: url.path(percentEncoded: false)) else { return }
            guard router.authState == .authenticated, let owner = HTTPRequestIdentity.activeProfile() else {
                pendingDeepLink = url
                return
            }
            guard pendingIssueOwner == nil || pendingIssueOwner == owner else { return }
            guard IssueStore.shared.resolved else {
                pendingIssueOwner = owner
                pendingDeepLink = url
                return
            }
            pendingIssueOwner = nil
            guard configuration.owner == owner, IssueStore.shared.available != nil else { return }
            #if os(iOS)
            if router.presentedPlayer != nil {
                pendingDeepLink = url
                pendingIssueOwner = owner
                return
            }
            #endif
            router.navigate(to: .issues(link.id))
            return
        }

        #endif
        if host == "downloads" {
            guard router.authState == .authenticated else {
                pendingDeepLink = url
                return
            }
            guard !shouldWaitForDownloadCapability(url) else {
                pendingDeepLink = url
                #if !os(tvOS)
                bindDownloadLink(url)
                #endif
                return
            }
            // The tab only exists while downloads are enabled — a stale
            // download notification tapped after a profile/capability
            // change must not select a tab that never renders.
            guard DownloadManager.shared.downloadsEnabled else { return }
            openDownloadsTab()
            return
        }

        #if os(iOS) || os(tvOS)
        if let term = SiriSearchLink.term(from: url) {
            guard router.authState == .authenticated else {
                pendingDeepLink = url
                return
            }
            router.requestSearch(query: term)
            return
        }
        #endif

        guard !url.pathComponents.isEmpty else { return }
        let contentId = url.pathComponents
            .dropFirst()
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let contentId, !contentId.isEmpty else { return }

        guard router.authState == .authenticated else {
            pendingDeepLink = url
            return
        }

        switch host {
        case "item":
            router.navigate(to: .itemDetail(contentId: contentId))
        case "play":
            let identity = currentDeepLinkIdentity
            playDeepLinkTask = Task { @MainActor in
                await routePlayDeepLink(
                    contentId: contentId,
                    revision: revision,
                    identity: identity
                )
                if deepLinkRevision == revision {
                    playDeepLinkTask = nil
                }
            }
        default:
            break
        }
    }

    #if os(tvOS)
    /// Consumes a fresh trailer handoff as soon as authentication resolves,
    /// before unrelated startup hydration can delay navigation. A queued deep
    /// link remains the priority launch intent, but the trailer record is still
    /// consumed so it cannot ghost-navigate a later launch.
    private func restoreTrailerReturnIfNeeded(hasPriorityLaunchIntent: Bool) {
        guard let route = TVTrailerReturnStore.shared.consumeColdLaunchRestore(),
              !hasPriorityLaunchIntent,
              router.path.isEmpty else {
            return
        }
        router.navigate(to: route)
    }
    #endif

    private struct DeepLinkIdentity: Equatable {
        let serverId: String?
        let profileId: String?
    }

    private var currentDeepLinkIdentity: DeepLinkIdentity {
        DeepLinkIdentity(
            serverId: serverRegistry.activeServerId,
            profileId: serverRegistry.activeProfileId
        )
    }

    private func canCompletePlayDeepLink(
        revision: UInt,
        identity: DeepLinkIdentity
    ) -> Bool {
        !Task.isCancelled
            && revision == deepLinkRevision
            && router.authState == .authenticated
            && identity == currentDeepLinkIdentity
    }

    @MainActor
    private func routePlayDeepLink(
        contentId: String,
        revision: UInt,
        identity: DeepLinkIdentity
    ) async {
        do {
            let detail = try await SiloAPI.shared.itemDetail(contentId: contentId)
            guard canCompletePlayDeepLink(revision: revision, identity: identity) else {
                return
            }
            if detail.isAudiobook {
                audioStore.play(contentId: contentId)
                return
            }
        } catch {
            // Fall through to the existing video route when the type cannot be resolved.
        }

        guard canCompletePlayDeepLink(revision: revision, identity: identity) else {
            return
        }
        router.presentPlayer(
            contentId: contentId,
            startFromBeginning: false,
            resumePosition: nil
        )
    }

    /// Commit the stored session's route as soon as it is read, so the app
    /// builds and loads underneath the splash, then validate the session with
    /// the server. The splash owns this task: when it lifts, an unfinished
    /// validation is cancelled and the local route stands, which keeps an
    /// offline launch from waiting on the network.
    private func checkInitialState() async {
        #if os(iOS)
        // Shared with CarPlay, which may have restored the session already.
        let local = await SessionBootstrap.shared.localResolution()
        #else
        await AccountSessions.removeServersWithoutAccounts()
        let local = await RestoredSessionAuthResolver.resolveLocal()
        #endif
        guard !Task.isCancelled, router.authState == .loading else { return }
        commitInitialState(local.state)

        guard let expectedAccount = local.restoredAccount else { return }
        let validation = await AuthService.shared.validateRestoredSession(
            expected: expectedAccount
        )
        guard !Task.isCancelled, router.authState == local.state else { return }
        let validatedState = await RestoredSessionAuthResolver.state(
            after: validation,
            fallingBackTo: local.state
        )
        guard !Task.isCancelled,
              router.authState == local.state,
              validatedState != local.state else { return }
        commitInitialState(validatedState)

        #if DEBUG
        Task.detached(priority: .background) { await Self.logTopShelfDiagnostics() }
        #endif
    }

    private func commitInitialState(_ state: AppRouter.AuthState) {
        #if os(iOS) || os(tvOS)
        LaunchTimeline.recordInitialStateResolved(state: state.diagnosticsState)
        #endif
        if state == .authenticated { configuration.seed() }
        StartupContentPrefetcher.prefetchForInitialRoute(state)
        router.commitLaunchRoute(state)
        configuration.mark("route committed")
    }

    /// Saved servers' push registrations still need renewing while no
    /// profile is in use, or their display tokens lapse at Who's Watching.
    private func maintainPushRegistrationsWithoutProfile() {
        #if os(iOS)
        Task { await ApplePushRegistrationCoordinator.shared.maintainWithoutProfile() }
        #endif
    }

    /// The splash has lifted over a committed route. Launch intents that
    /// present UI (deep links, sheets, the player) were held until now.
    /// A return to the foreground after a real background: the profile
    /// return policy, then the refreshes for what may have changed away.
    private func handleReturnFromBackgroundIfNeeded() {
        // A push, a background refresh or CarPlay may have started Silo with
        // nobody at the screen. This process then never saw anyone leave, but
        // the interval away is still running.
        let isStillAway = router.authState == .authenticated && launchPreferences.state.backgroundedAt != nil
        guard isReturningFromBackground || isStillAway else { return }
        isReturningFromBackground = false
        #if os(iOS)
        let backgroundedAt = sceneBackgroundedAt
        sceneBackgroundedAt = nil
        #endif
        guard router.authState == .authenticated else {
            maintainPushRegistrationsWithoutProfile()
            return
        }
        if keepsProfileActiveInBackground {
            launchPreferences.clearBackgroundedAt()
        } else if launchPreferences.requiresSelectionAfterBackground() {
            Task { await applyProfileReturnPolicy() }
            maintainPushRegistrationsWithoutProfile()
            return
        } else {
            launchPreferences.clearBackgroundedAt()
        }

        #if os(iOS) || os(tvOS)
        let stamp = configuration.generation
        Task {
            guard await HTTPClient.shared.waitForRequestDispatchOpen(), stamp == configuration.generation,
                  let owner = configuration.owner, owner == HTTPRequestIdentity.activeProfile(),
                  TokenStore.shared.temporaryOwnerSnapshot == nil, scenePhase != .background,
                  router.authState == .authenticated else { return }
            let profiles = StartupContentPrefetcher.ForegroundProfiles()
            async let profile: Void = configuration.refreshProfile(stamp: stamp, foreground: profiles)
            #if os(tvOS)
            await ExitSentinel.shared.captureLeftoverIfNeeded()
            #endif
            await diagnosticsModel.handleForeground(profiles: profiles)
            await profile
        }
        #endif
        // Detail pages read this lazily, so the next one re-reads it
        // instead of every foreground paying for a request.
        AdvisoryAgePreferenceStore.shared.markStale()
        #if os(iOS)
        Task {
            await ApplePushRegistrationCoordinator.shared.prepareForAuthenticatedProfile()
            await ApplePushRegistrationCoordinator.shared.registerCurrentDeviceTokenIfPossible()
        }
        #endif
        #if os(tvOS)
        NotificationCenter.default.post(name: .homeSectionsShouldRefresh, object: nil)
        #elseif os(iOS)
        if HomeForegroundRefreshPolicy.shouldRefresh(backgroundedAt: backgroundedAt) {
            NotificationCenter.default.post(name: .homeSectionsShouldRefresh, object: nil)
        }
        #endif
        #if !os(tvOS)
        Task { await DownloadManager.shared.onAppActive() }
        // Libraries hidden or shown again on another device. tvOS reloads
        // its library tabs on its own return from background.
        Task { _ = try? await StartupContentPrefetcher.fetchUserLibraries(reusingRecent: false) }
        #endif
    }

    private func startupContentRevealed() {
        configuration.mark("content revealed")
        #if os(iOS) || os(tvOS)
        LaunchTimeline.recordFirstContent(state: router.authState.diagnosticsState)
        #endif
        if scenePhase == .active {
            handleReturnFromBackgroundIfNeeded()
        }
        guard let url = pendingDeepLink else { return }
        switch router.authState {
        case .authenticated:
            drainPendingDeepLinkIfReady()
        #if os(iOS)
        case .needsProfile where DeviceApprovalLink(url: url) != nil:
            pendingDeepLink = nil
            handleDeepLink(url, revision: deepLinkRevision)
        #endif
        default:
            break
        }
    }

    #if DEBUG
    /// Dumps the state the Top Shelf extension relies on, plus the last
    /// breadcrumb the extension wrote. tvOS captures main-app stdout only,
    /// so this is how we inspect the extension's view of the world
    /// post-hoc. Run off the critical launch path.
    private static func logTopShelfDiagnostics() async {
        let suite = SharedStorage.suite
        let accountKeychain = SharedKeychain(audience: .userIndependent)
        let profileKeychain = SharedKeychain(audience: .currentUser)
        let hasServerURL = suite.string(forKey: SharedStorage.serverUrlKey) != nil
        let hasProfileID = suite.string(forKey: SharedStorage.profileIdKey) != nil
        let hasAccess = accountKeychain.get(SharedStorage.mirroredAccessTokenAccount) != nil
        let hasProfile = profileKeychain.get(SharedStorage.mirroredProfileTokenAccount) != nil
        let lastRun = suite.string(forKey: SharedStorage.topShelfLastRunAtKey) ?? "<never>"
        let hasLastStatus = suite.string(forKey: SharedStorage.topShelfLastStatusKey) != nil
        print("[TopShelfDiag] hasServerURL=\(hasServerURL) hasProfileID=\(hasProfileID) mirroredAccess=\(hasAccess) mirroredProfile=\(hasProfile)")
        print("[TopShelfDiag] lastRunAt=\(lastRun) hasLastStatus=\(hasLastStatus)")
    }
    #endif

    #if DEBUG
    private func maybeAutoPlayForDebug() async {
        guard router.authState == .authenticated else { return }
        guard !didAttemptDebugAutoPlay else { return }

        if let searchQuery = debugPlaySearchQuery {
            didAttemptDebugAutoPlay = true

            do {
                debugPlayContentId = try await resolveDebugSearchContentId(query: searchQuery)
            } catch {
                print("[DebugPlaySearch] Failed to resolve '\(searchQuery)': \(error)")
            }
            return
        }

        guard CommandLine.arguments.contains("-debugPlayFirst") else { return }
        didAttemptDebugAutoPlay = true

        do {
            let home = try await SiloAPI.shared.homeSections()
            guard let contentId = home.sections.lazy
                .compactMap({ $0.items.first?.contentId })
                .first else {
                return
            }
            debugPlayContentId = contentId
        } catch {
            print("[DebugPlayFirst] Failed to fetch home sections: \(error)")
        }
    }

    private var debugPlaySearchQuery: String? {
        guard let index = CommandLine.arguments.firstIndex(of: "-debugPlaySearch"),
              index + 1 < CommandLine.arguments.count else {
            return nil
        }
        return CommandLine.arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func debugLaunchArgValue(_ name: String) -> String? {
        guard let index = CommandLine.arguments.firstIndex(of: name),
              index + 1 < CommandLine.arguments.count else {
            return nil
        }
        return CommandLine.arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if os(iOS) || os(tvOS)
    /// Debug-only physical-device hook for exercising the complete hosted
    /// diagnostics path after launch-driven playback has had time to start.
    /// The argument value is a bounded delay in seconds; no report is sent
    /// unless the tester explicitly supplies it.
    private func maybeSendDiagnosticsForDebug() async {
        guard router.authState == .authenticated,
              !didAttemptDebugDiagnostics,
              let rawDelay = debugLaunchArgValue("-debugSendDiagnosticsAfter"),
              let requestedDelay = UInt64(rawDelay) else {
            return
        }
        didAttemptDebugDiagnostics = true

        let delay = min(requestedDelay, 300)
        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
        guard !Task.isCancelled, router.authState == .authenticated else { return }

        if CommandLine.arguments.contains("-debugDiagnosticsHosted"),
           diagnosticsModel.selectedDestination != .hosted {
            await diagnosticsModel.setDestination(.hosted)
        }
        await diagnosticsModel.handleForeground()
        await diagnosticsModel.createAndSendManualReport()
        print("[DebugDiagnostics] \(diagnosticsModel.notice?.text(in: Locale(identifier: "en")) ?? "No upload result.")")
    }
    #endif

    /// Debug: sign in from launch arguments, with the password accepted from
    /// `SILO_DEBUG_PASSWORD` so physical-device runs do not expose it in the
    /// process arguments. Simulator fixtures may still pass `-debugPassword`.
    /// Selects the primary (or only) PIN-less profile.
    private func maybeDebugAutoLogin() async {
        let password = debugLaunchArgValue("-debugPassword")
            ?? ProcessInfo.processInfo.environment["SILO_DEBUG_PASSWORD"]
        guard router.authState != .authenticated,
              let server = debugLaunchArgValue("-debugServer"),
              let username = debugLaunchArgValue("-debugUsername"),
              let password,
              !password.isEmpty else {
            return
        }
        do {
            try await DebugSignIn.run(server: server, username: username, password: password, router: router)
            // A re-login while already authenticated flips no auth state, so
            // nothing else hands the new session over.
            await handOffSignedInSession()
            print("[DebugAutoLogin] signed in and selected profile")
        } catch {
            print("[DebugAutoLogin] failed: \(error)")
        }
    }
    private func resolveDebugSearchContentId(query: String) async throws -> String {
        let response = try await SiloAPI.shared.catalogPage(.search(query, type: nil, limit: 20)).response

        let normalizedQuery = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let preferredItem = response.items.first { item in
            item.type == "series" &&
            item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == normalizedQuery
        } ?? response.items.first { item in
            item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == normalizedQuery
        } ?? response.items.first

        guard let preferredItem else {
            throw DebugAutoPlayError.noSearchResults(query: query)
        }

        if preferredItem.type == "series" {
            let seasons = try await SiloAPI.shared.seasons(seriesId: preferredItem.contentId)
            guard let firstSeason = seasons.seasons.sorted(by: { $0.seasonNumber < $1.seasonNumber }).first else {
                throw DebugAutoPlayError.noPlayableEpisode(seriesTitle: preferredItem.title)
            }

            let episodes = try await SiloAPI.shared.episodes(
                seriesId: preferredItem.contentId,
                seasonNumber: firstSeason.seasonNumber
            )
            guard let firstEpisode = episodes.episodes
                .sorted(by: { $0.episodeNumber < $1.episodeNumber })
                .first else {
                throw DebugAutoPlayError.noPlayableEpisode(seriesTitle: preferredItem.title)
            }

            print(
                "[DebugPlaySearch] Resolved '\(query)' to series=\(preferredItem.title) " +
                "season=\(firstSeason.seasonNumber) episode=\(firstEpisode.episodeNumber) contentId=\(firstEpisode.contentId)"
            )
            return firstEpisode.contentId
        }

        print("[DebugPlaySearch] Resolved '\(query)' to \(preferredItem.type) contentId=\(preferredItem.contentId)")
        return preferredItem.contentId
    }
    #endif
}

func shouldPresentProfileSelectionAfterRecovery(
    isLoggedIn: Bool,
    activeProfileID: String?
) -> Bool {
    isLoggedIn && activeProfileID == nil
}
