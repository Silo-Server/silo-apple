import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ContentView: View {
    @State private var router = AppRouter()
    @State private var serverRegistry = ServerRegistry.shared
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
    @State private var serverRecoveryCoordinator = RestoredServerRecoveryCoordinator()
    #if os(iOS) || os(tvOS)
    @State private var diagnosticsModel = DiagnosticsViewModel()
    #endif
    /// Deep link URL received before the auth state was ready. Content links
    /// drain on the next `.authenticated` transition. There is intentionally
    /// only one deferred intent: a newer external URL supersedes an older one.
    @State private var pendingDeepLink: URL?
    #if os(iOS)
    /// A TV sign-in link being approved (`silo://device?…`).
    @State private var deviceApprovalLink: DeviceApprovalLink?
    #endif
    /// Monotonically identifies the newest accepted external navigation
    /// intent. Async play lookups must still own this revision before they can
    /// present anything.
    @State private var deepLinkRevision: UInt = 0
    @State private var playDeepLinkTask: Task<Void, Never>?
    /// `downloadsEnabled == false` is ambiguous until the current scope's
    /// capability refresh finishes. Keep Downloads links queued during that
    /// window instead of treating the initial false value as authoritative.
    @State private var isDownloadCapabilityHydrated = false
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
        #if os(iOS) || os(tvOS)
        .modifier(WatchPartyPresentationModifier(router: router))
        .task(id: router.authState) {
            if WatchPartyEntry.isEnabled, router.authState == .authenticated {
                await WatchPartySession.shared.refreshCapabilities()
            }
        }
        #endif
        .environment(audioStore)
        #if os(iOS)
        .environment(siloControl)
        .modifier(RemotePlaybackRoutingModifier(router: router, siloControl: siloControl))
        #endif
        .environmentObject(overlayPrefs)
        .preferredColorScheme(.dark)
        .alert(.accountAlertTitle, isPresented: Binding(
            get: { router.accountActionError != nil },
            set: { if !$0 { router.accountActionError = nil } }
        )) {
            Button(.shellNoticeOk, role: .cancel) { router.accountActionError = nil }
        } message: {
            Text(router.accountActionError ?? "")
        }
        .modifier(AccountRemovalConfirmationModifier(router: router))
        .modifier(AddProfileFromMenuModifier(router: router))
        #if !os(tvOS)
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
            isEnabled: router.authState == .authenticated && !isShowingStartupSplash
        ))
        #endif
    }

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
        .onReceive(NotificationCenter.default.publisher(for: .siloProfileVerificationRequired)) { notification in
            guard let event = notification.object as? ProfileVerificationRequiredEvent else { return }
            Task { await AuthService.shared.recoverFromProfileVerificationRequired(event) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .siloProfileSelectionRequired)) { _ in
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

    private var sessionTaskContent: some View {
        appEventContent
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
        #endif
        .task(id: router.authState) {
            if router.authState != .authenticated {
                WatchPartySession.shared.leave(forgetRecent: router.authState != .loading && router.authState != .needsProfile)
                playDeepLinkTask?.cancel()
                playDeepLinkTask = nil
                isDownloadCapabilityHydrated = false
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
                isDownloadCapabilityHydrated = false
                drainPendingDeepLinkIfReady()
                #if os(tvOS)
                restoreTrailerReturnIfNeeded(hasPriorityLaunchIntent: hasPendingDeepLink)
                await ExitSentinel.shared.captureLeftoverIfNeeded()
                #endif
                await refreshSessionStores()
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
            #if os(iOS) || os(tvOS)
            await diagnosticsModel.handleForeground()
            #endif
            #if os(iOS)
            // Doesn't wait for the permission alert, so it can't delay onAppActive.
            await ApplePushRegistrationCoordinator.shared.prepareForAuthenticatedProfile()
            #endif
            #if !os(tvOS)
            // Drain a queued Downloads link as soon as the capability is
            // known. The reconciliation and sync that follow inside
            // onAppActive() can take several network round-trips on a slow
            // server and must not hold a notification tap hostage.
            await DownloadManager.shared.onAppActive {
                guard !Task.isCancelled,
                      router.authState == .authenticated else { return }
                isDownloadCapabilityHydrated = true
                drainPendingDeepLinkIfReady()
            }
            #endif
        }
        #if DEBUG
        #if os(iOS) || os(tvOS)
        .task(id: router.authState) {
            await maybeSendDiagnosticsForDebug()
        }
        #endif
        #endif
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
            overlayPrefs.clear()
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
                // Nothing below reads title art, and surfaces show its cached
                // answer meanwhile, so it need not hold up overlay hydration.
                Task { await TitleArtPreferences.shared.refresh() }
                Task { await ThemeMusicPreferences.shared.refresh() }
                Task { await AppLanguagePreferences.shared.refresh() }
                await uiCustomization.refresh()
                await SeekIntervalPreferences.shared.refresh()
                await EpisodeSpoilerPreferences.shared.refresh()
                // The one hydration whose outcome is never optional: `clear()`
                // above guarantees a real fetch, so the wrapper's
                // short-circuit case cannot apply here and a failure leaves
                // every card — including the server-wide overlay default — on registry
                // defaults for a server the user just switched to.
                await hydrateOverlayPrefs(phase: "server_switch_hydrate")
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
            if router.authState == .authenticated {
                Task { await TitleArtPreferences.shared.refresh() }
                Task { await ThemeMusicPreferences.shared.refresh() }
                Task { await AppLanguagePreferences.shared.refresh() }
                await uiCustomization.refresh()
                await SeekIntervalPreferences.shared.refresh()
                await EpisodeSpoilerPreferences.shared.refresh()
                #if os(iOS) || os(tvOS)
                await diagnosticsModel.handleForeground()
                #endif
            }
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
        .modifier(RequestsScreensCloser(router: router))
    }

    /// Overlay hydration is the one post-authentication refresh whose failure
    /// is silently sticky: `hydrateIfNeeded()` leaves `hasHydrated == false`
    /// and every card renders from registry defaults — including the
    /// server-wide overlay default — until a later foreground happens to succeed. Wrapping the
    /// single funnel both call sites already share turns "my badges are wrong"
    /// into a dated line with an outcome.
    ///
    /// The store swallows the error and exposes it as `lastError`, so the
    /// reason is read back rather than caught. That text is server-authored, so
    /// only its presence is logged, as a fixed token. A still-broken store
    /// leaves `hasHydrated == false` and therefore re-fetches — and re-reports
    /// a failure — on every foreground; that repetition is the intended signal
    /// that overlays are persistently stale rather than transiently slow.
    ///
    /// Only the call that actually performed the fetch reports an outcome.
    /// `hydrateIfNeeded()` short-circuits when the store is already hydrated or
    /// a hydration is in flight — the cold-start case, where
    /// `StartupContentPrefetcher.prefetchAuthenticatedContent()` starts an
    /// unawaited hydration before this runs. In that window `lastError` has
    /// already been cleared by the running `refresh()` and reads as success, so
    /// reporting here would stamp a near-zero-duration success on a request
    /// that may still fail. A missing line costs a reader nothing; a false
    /// success actively misdirects the person debugging that cold start.
    private var isAuthenticatedAppVisible: Bool {
        router.authState == .authenticated && !isShowingStartupSplash
    }

    /// Session-scoped stores read after every sign-in or cold start. They are
    /// independent, so they load together rather than one round trip at a time.
    private func refreshSessionStores(overlayPhase: String = "session_hydrate") async {
        async let overlay: Void = hydrateOverlayPrefs(phase: overlayPhase)
        async let ai: Void = AICapabilities.shared.refresh()
        async let imageSize: Void = ImageSizeCapability.shared.refresh()
        async let requests: Void = RequestsFeatureStore.shared.refresh()
        async let shuffle: Void = ShuffleFeatureStore.shared.refresh()
        async let ratingSources: Void = RatingSourcesStore.shared.refresh()
        async let subtitles: Void = SubtitleProvidersStore.shared.refresh()
        async let sectionItemLimit: Void = SectionItemLimitSupport.shared.refresh()
        async let profile: Void = CurrentProfileStore.shared.refresh()
        async let customization: Void = uiCustomization.refresh()
        async let seek: Void = SeekIntervalPreferences.shared.refresh()
        async let titleArt: Void = TitleArtPreferences.shared.refresh()
        async let spoilers: Void = EpisodeSpoilerPreferences.shared.refresh()
        async let themeMusic: Void = ThemeMusicPreferences.shared.refresh()
        async let appLanguage: Void = AppLanguagePreferences.shared.refresh()
        _ = await (overlay, ai, imageSize, requests, shuffle, ratingSources, subtitles, sectionItemLimit, profile,
                   customization, seek, titleArt, spoilers, themeMusic, appLanguage)
    }

    @MainActor
    private func hydrateOverlayPrefs(phase: String) async {
        #if os(iOS) || os(tvOS)
        let mark = LaunchTimeline.mark()
        guard await overlayPrefs.hydrateIfNeeded() else { return }
        LaunchTimeline.recordRefreshOutcome(
            phase: phase,
            since: mark,
            failureReason: overlayPrefs.lastError == nil ? nil : "overlay_prefs_unavailable"
        )
        #else
        await overlayPrefs.hydrateIfNeeded()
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
        // Plan summaries an earlier run kept for this server and profile,
        // because the app ended before their plans did.
        if let auth { await PlanSummaryJournal.shared.replay(as: auth) }
    }

    /// Background audio, PiP, and an authenticated, non-expired CarPlay
    /// session are still active use of the selected profile, so their running
    /// time does not count toward a profile-selection timeout.
    private var keepsProfileActiveInBackground: Bool {
        if audioStore.player.isPlaying { return true }
        #if os(iOS)
        if pictureInPicture.isEngaged { return true }
        if SessionBootstrap.shared.isCarPlayAuthenticated,
           !launchPreferences.requiresSelectionAfterBackground() {
            return true
        }
        #endif
        return false
    }

    private func markProfileAwayStartIfNeeded(at date: Date = .now) {
        guard router.authState == .authenticated,
              AuthService.shared.profileId != nil else { return }
        if keepsProfileActiveInBackground {
            if !launchPreferences.requiresSelectionAfterBackground(at: date) {
                launchPreferences.clearBackgroundedAt()
            }
        } else {
            launchPreferences.markBackgrounded(at: date)
        }
    }

    /// macOS does not reliably publish a background scene phase before Cmd-Q.
    /// Termination always ends active playback, so it starts an away interval
    /// even when media was still playing at the time of the notification.
    private func markProfileAwayStartForTermination(at date: Date = .now) {
        guard AuthService.shared.isLoggedIn,
              AuthService.shared.profileId != nil else { return }
        launchPreferences.markBackgrounded(at: date)
    }

    /// If background playback starts, stop the away clock. If it later stops
    /// while Silo is still hidden, begin a fresh interval at that point.
    private func updateProfileAwayStartForBackgroundPlayback() {
        guard scenePhase == .background else { return }
        markProfileAwayStartIfNeeded()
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

    @ViewBuilder
    private var authContent: some View {
        switch router.authState {
        case .loading:
            // Covered by the startup splash until the stored route resolves.
            Color.siloBackground.ignoresSafeArea()

        case .needsServerSetup:
            #if os(tvOS)
            TVServerSetupView(router: router)
            #elseif os(iOS)
            NavigationStack {
                ServerSetupView(router: router)
            }
            #else
            ServerSetupView(router: router)
            #endif

        case .needsLogin:
            NavigationStack(path: $router.path) {
                loginRoot
                    .navigationDestination(for: Route.self) { route in
                        destinationView(for: route)
                    }
            }

        case .serverRecovery(let reason):
            NavigationStack(path: $router.path) {
                RestoredServerRecoveryView(
                    router: router,
                    reason: reason,
                    coordinator: serverRecoveryCoordinator
                )
                    .navigationDestination(for: Route.self) { route in
                        profileFlowDestination(for: route)
                    }
            }
            .environment(router)

        case .needsPasswordChange:
            #if os(tvOS)
            // Apple TV never hands off to the password change
            // (`ProfileSelectionViewModel.handsOffToPasswordChange`); its picker
            // shows the error instead.
            profileSelection
            #elseif os(iOS)
            NavigationStack {
                PasswordChangeView(router: router)
            }
            #else
            PasswordChangeView(router: router)
            #endif

        case .needsProfile:
            profileSelection

        case .authenticated:
            #if os(tvOS)
            TVMainTabView(router: router)
                .onboardingTourGate(router: router)
            #else
            MainTabView(router: router)
                .onboardingTourGate(router: router)
            #endif
        }
    }

    private var profileSelection: some View {
        NavigationStack(path: $router.path) {
            profileFlowRoot
                .navigationDestination(for: Route.self) { route in
                    profileFlowDestination(for: route)
                }
        }
        .environment(router)
    }

    /// The open account's "Who's watching?", or Change Account while no
    /// account is open and another can be chosen (spec §4.1), or while the
    /// person chooses the account first (spec §4.2).
    @ViewBuilder
    private var profileFlowRoot: some View {
        if router.authState == .needsProfile, router.showsChangeAccountRoot {
            #if os(tvOS)
            TVChangeAccountView()
            #else
            ChangeAccountView()
            #endif
        } else {
            ProfileSelectionView(router: router)
                .id(router.profileFlowRevision)
        }
    }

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
        guard !shouldWaitForDownloadCapability(url) else { return }
        pendingDeepLink = nil
        handleDeepLink(url, revision: deepLinkRevision)
    }

    private func shouldWaitForDownloadCapability(_ url: URL) -> Bool {
        #if os(tvOS)
        false
        #else
        url.host?.lowercased() == "downloads" && !isDownloadCapabilityHydrated
        #endif
    }

    /// Accept a newly delivered external navigation intent. Navigation is
    /// deliberately last-write-wins: replacing an older deferred URL and
    /// cancelling its async play lookup prevents stale startup work from
    /// overriding the user's newest tap.
    private func acceptDeepLink(_ url: URL) {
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
        switch ApplePushDeepLinkCoordinator.admission(
            for: url,
            profileInUse: router.authState == .authenticated && !launchPreferences.requiresSelectionAfterBackground(),
            activeServer: serverRegistry.activeServer,
            activeProfileID: serverRegistry.activeProfileId
        ) {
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
        #if os(iOS) || os(tvOS)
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
        #endif
        guard SiloURLScheme.isAppURL(url),
              let host = url.host?.lowercased() else { return }

        // A content link received while the app is returning must not race the
        // timeout lock and briefly open data for the previous profile. The
        // authenticated-state task drains it after profile selection succeeds.
        guard !launchPreferences.requiresSelectionAfterBackground() else {
            pendingDeepLink = url
            return
        }

        if host == "downloads" {
            guard router.authState == .authenticated else {
                pendingDeepLink = url
                return
            }
            guard !shouldWaitForDownloadCapability(url) else {
                pendingDeepLink = url
                return
            }
            // The tab only exists while downloads are enabled — a stale
            // download notification tapped after a profile/capability
            // change must not select a tab that never renders.
            guard DownloadManager.shared.downloadsEnabled else { return }
            // Select the tab rather than pushing the route — a push stacks
            // a duplicate Downloads screen when that tab is already showing,
            // and hides the tab context from anywhere else.
            #if os(iOS)
            router.popToRoot(for: .app(.downloads))
            #else
            router.popToRoot()
            #endif
            router.switchTab(to: .downloads)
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

    @ViewBuilder
    private var loginRoot: some View {
        #if os(tvOS)
        TVLoginView(router: router)
        #else
        LoginView(router: router)
        #endif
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
        StartupContentPrefetcher.prefetchForInitialRoute(state)
        router.commitLaunchRoute(state)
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
        guard isReturningFromBackground else { return }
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

        // Capabilities and settings may have changed while the app was
        // away. Most of these refreshes go to the network every time.
        #if os(tvOS)
        Task {
            await ExitSentinel.shared.captureLeftoverIfNeeded()
            await diagnosticsModel.handleForeground()
        }
        #elseif os(iOS)
        Task { await diagnosticsModel.handleForeground() }
        #endif
        // Detail pages read this lazily, so the next one re-reads it
        // instead of every foreground paying for a request.
        AdvisoryAgePreferenceStore.shared.markStale()
        Task { await refreshSessionStores(overlayPhase: "foreground_refresh") }
        // The account's profiles and profile limit, which the profile menu
        // draws its profile row from; a cold launch reads them in
        // `StartupContentPrefetcher.prefetchForInitialRoute`.
        StartupContentPrefetcher.prefetchProfiles()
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
            _ = try await AuthService.shared.checkServer(url: server)
            try await AuthService.shared.login(username: username, password: password)
            let profiles = try await StartupContentPrefetcher.fetchProfiles()
            guard let profile = profiles.first(where: \.isPrimary)
                ?? (profiles.count == 1 ? profiles.first : nil) else {
                print("[DebugAutoLogin] no selectable profile")
                return
            }
            try await AuthService.shared.selectProfile(
                profileId: profile.id,
                requiresPIN: profile.hasPin
            )
            StartupContentPrefetcher.prefetchAuthenticatedContent()
            await PlayerSettings.shared.refreshFromServer()
            router.resetToHome()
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

    @ViewBuilder
    private func destinationView(for route: Route) -> some View {
        switch route {
        case .serverNeedsSetup:
            #if os(tvOS)
            TVServerNeedsSetupView(router: router)
            #else
            ServerNeedsSetupView(router: router)
            #endif
        case .serverSetup:
            #if os(tvOS)
            TVServerSetupView(router: router)
            #else
            ServerSetupView(router: router)
            #endif
        default:
            // Signed-out screens push only the routes above, and every
            // auth-state change clears `router.path` first, so reaching this
            // is a bug.
            let _ = assertionFailure("No signed-out destination for \(route)")
            EmptyStateView(icon: "questionmark.circle", title: AppLanguage.string(.shellRouteUnknown), subtitle: nil)
                .siloPageBackground()
        }
    }

    /// Destinations reachable from the profile-selection stack. The
    /// "Change Server" chip pushes `.serverList`; from there the user
    /// can swap active servers or dive into `.serverSetup` to add a
    /// new one. Auth-flow routes are included so an "Add Server" tap
    /// on tvOS — which stays inside this stack rather than flipping
    /// `authState` — still lands on a real view.
    @ViewBuilder
    private func profileFlowDestination(for route: Route) -> some View {
        switch route {
        case .serverList:
            ServerListView()
        case .accounts:
            #if os(tvOS)
            TVAccountsSettingsView()
            #else
            AccountsSettingsView()
            #endif
        case .changeAccount:
            #if os(tvOS)
            TVChangeAccountView()
            #else
            ChangeAccountView()
            #endif
        case .serverSetup:
            #if os(tvOS)
            TVServerSetupView(router: router)
            #else
            ServerSetupView(router: router)
            #endif
        case .serverNeedsSetup:
            #if os(tvOS)
            TVServerNeedsSetupView(router: router)
            #else
            ServerNeedsSetupView(router: router)
            #endif
        default:
            EmptyStateView(icon: "questionmark.circle", title: AppLanguage.string(.shellRouteUnknown), subtitle: nil)
                .siloPageBackground()
        }
    }
}

func shouldPresentProfileSelectionAfterRecovery(
    isLoggedIn: Bool,
    activeProfileID: String?
) -> Bool {
    isLoggedIn && activeProfileID == nil
}

#if os(iOS)
/// Routes every iOS streaming play through an engaged TV, and asks the
/// prompts a play can raise while no detail is open over the root view. An
/// open detail asks them itself (`ItemDetailRemotePlaybackPresentation`).
private struct RemotePlaybackRoutingModifier: ViewModifier {
    let router: AppRouter
    let siloControl: SiloControlClient

    func body(content: Content) -> some View {
        content
            .onAppear {
                // One routing decision for every streaming play on iOS: an
                // engaged TV (including one mid-reconnect) takes the request;
                // otherwise the local player opens as before.
                router.remotePlaybackInterceptor = { [siloControl] request, replaceConsent in
                    await siloControl.launchOnEngagedTV(request, replaceConsent: replaceConsent)
                }
                router.isRemotePlaybackEngaged = { [siloControl] in siloControl.remotePlaybackEngaged }
                router.remotePlaybackCurrentTitle = { [siloControl] in
                    guard siloControl.remotePlaybackEngaged,
                          let state = siloControl.state,
                          let contentId = state.contentId, !contentId.isEmpty else { return nil }
                    return (
                        title: state.title,
                        contentId: contentId,
                        targetName: siloControl.activeTarget?.name ?? siloControl.lastTarget?.name
                            ?? AppLanguage.string(.shellRemotePlaybackFallbackTarget)
                    )
                }
            }
            .modifier(RemotePlaybackPrompts(
                router: router,
                siloControl: siloControl,
                isActive: router.presentedItemDetail == nil
            ))
    }
}

/// Asks before a play would replace the engaged TV's title or bypass the TV
/// for a download.
///
/// A view can only present over what is on screen, so the root view and an
/// open detail each carry these, and `isActive` picks the one on top. Asked
/// from underneath, a dialog never appears and its request is dropped.
private struct RemotePlaybackPrompts: ViewModifier {
    let router: AppRouter
    let siloControl: SiloControlClient
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                Text(.remoteReplaceTitle),
                isPresented: Binding(
                    get: { isActive && router.pendingReplaceRemotePlayback != nil },
                    // A prompt that closes because a detail opened over it
                    // stays pending for the detail to ask.
                    set: { if !$0, isActive { router.pendingReplaceRemotePlayback = nil } }
                ),
                titleVisibility: .visible,
                presenting: router.pendingReplaceRemotePlayback
            ) { choice in
                Button(.shellRemotePlaybackPlayOn(choice.targetName)) { router.confirmReplaceRemotePlayback() }
                Button(.commonCancel, role: .cancel) { router.pendingReplaceRemotePlayback = nil }
            } message: { choice in
                Text(.shellRemotePlaybackReplaceMessage(choice.targetName, choice.currentTitle))
            }
            .confirmationDialog(
                Text(.shellRemotePlaybackTvConnected),
                isPresented: Binding(
                    get: { isActive && router.pendingOfflinePlayChoice != nil },
                    set: { if !$0, isActive { router.pendingOfflinePlayChoice = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button((siloControl.activeTarget?.name ?? siloControl.lastTarget?.name)
                    .map { LocalizedStringResource.shellRemotePlaybackPlayOn($0) } ?? .shellRemotePlaybackPlayOnTv) {
                    router.sendPendingOfflinePlayToTV()
                }
                Button(.shellRemotePlaybackPlayOnThisDevice(UIDevice.current.model)) {
                    router.confirmOfflinePlayHere()
                }
                Button(.commonCancel, role: .cancel) { router.pendingOfflinePlayChoice = nil }
            } message: {
                Text(.shellRemotePlaybackDownloadsPlayHere)
            }
    }
}

/// The TV remote and the remote-playback prompts over an open detail. Play
/// on a detail page sends the title to the engaged TV, and the remote that
/// reports it has to open over that page; presented from the root view it
/// would wait, unseen, until the detail closed.
private struct ItemDetailRemotePlaybackPresentation: ViewModifier {
    let router: AppRouter

    @Environment(SiloControlClient.self) private var siloControl
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var statusColumn: StatusColumnLayout?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
                StatusColumnLayout(safeArea: proxy.safeAreaInsets)
            } action: { statusColumn = $0 }
            .modifier(RemotePlaybackPrompts(router: router, siloControl: siloControl, isActive: true))
            .siloRemoteControl(
                isPresented: Binding(
                    get: { siloControl.isShowingRemoteControl },
                    set: { if !$0 { siloControl.hideRemoteControl() } }
                ),
                coversWindow: SiloControlRemotePresentation.coversWindow(
                    isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
                    presentsDetailFullWindow: router.presentsItemDetailFullWindow,
                    hasStatusColumn: statusColumn != nil,
                    horizontalSizeClass: horizontalSizeClass,
                    verticalSizeClass: verticalSizeClass
                ),
                controller: siloControl,
                onDismiss: { router.refitItemDetail() }
            )
    }
}
#endif

#if DEBUG
private struct DebugPlayerPresentationModifier: ViewModifier {
    let contentId: String?
    @Binding var isPresented: Bool
    let router: AppRouter
    let overlayPrefs: OverlayPrefsStore

    func body(content: Content) -> some View {
        #if os(macOS)
        content.sheet(isPresented: $isPresented) {
            player
        }
        #else
        content.fullScreenCover(isPresented: $isPresented) {
            player
        }
        #endif
    }

    @ViewBuilder
    private var player: some View {
        if let contentId {
            PlayerView(contentId: contentId)
                .environment(router)
                .environmentObject(overlayPrefs)
        }
    }
}

private enum DebugAutoPlayError: LocalizedError {
    case noPlayableEpisode(seriesTitle: String)
    case noSearchResults(query: String)

    var errorDescription: String? {
        switch self {
        case .noPlayableEpisode(let seriesTitle):
            return "No playable episode found for \(seriesTitle)"
        case .noSearchResults(let query):
            return "No search results found for \(query)"
        }
    }
}
#endif

// MARK: - Main Tab View

#if os(macOS)
/// Root pages have no window title, so the transparent toolbar strip above
/// them is dead space. Let the page rise into it, keeping a page margin.
private struct MacRootPageTopInset: ViewModifier {
    let reclaimsToolbarStrip: Bool

    func body(content: Content) -> some View {
        if reclaimsToolbarStrip {
            content
                .padding(.top, SiloTheme.padding)
                .ignoresSafeArea(.container, edges: .top)
        } else {
            content
        }
    }
}
#endif

enum MainTabDestinationID: Hashable {
    case app(AppTab)
    /// A Mac sidebar library row.
    case library(Int)
}

#if os(iOS)
extension EnvironmentValues {
    /// The `MainTabDestinationID` of the enclosing root tab, used to scope
    /// per-tab scroll-minimization state.
    @Entry var mainTabDestinationID: MainTabDestinationID? = nil
}
#endif

struct MainTabDestination: Identifiable, Equatable {
    let id: MainTabDestinationID
    let title: String
    let icon: String
    let selectedIcon: String

    static func app(_ tab: AppTab) -> MainTabDestination {
        .init(id: .app(tab), title: tab.title, icon: tab.icon, selectedIcon: tab.selectedIcon)
    }

    static func library(
        id: Int,
        label: String,
        icon: String = "rectangle.stack",
        selectedIcon: String = "rectangle.stack.fill"
    ) -> MainTabDestination {
        .init(
            id: .library(id),
            title: label,
            icon: icon,
            selectedIcon: selectedIcon
        )
    }
}

/// The iPhone, iPad and Mac roots, in a fixed order that matches the Android
/// phone bar. Search, Requests and Profile live in each page's header.
func mainTabDestinations(downloadsEnabled: Bool) -> [MainTabDestination] {
    AppTab.visibleCases.map(MainTabDestination.app) + (downloadsEnabled ? [.app(.downloads)] : [])
}

func resolvedVisibleMainTabDestination(
    _ requestedDestination: MainTabDestinationID,
    visibleDestinations: [MainTabDestination]
) -> MainTabDestinationID {
    visibleDestinations.contains { $0.id == requestedDestination }
        ? requestedDestination
        : .app(.home)
}

func resolvedRequestedMainTabDestination(
    _ requestedTab: AppTab,
    visibleDestinations: [MainTabDestination]
) -> MainTabDestinationID {
    if requestedTab == .libraries,
       !visibleDestinations.contains(where: { $0.id == .app(.libraries) }),
       let libraryRoot = visibleDestinations.first(where: {
           if case .library = $0.id { return true }
           return false
       }) {
        return libraryRoot.id
    }
    return resolvedVisibleMainTabDestination(
        .app(requestedTab),
        visibleDestinations: visibleDestinations
    )
}

struct MainTabLibraryAuthority: Hashable {
    let serverId: String
    let profileId: String

    init?(serverId: String?, profileId: String?) {
        guard let serverId, !serverId.isEmpty,
              let profileId, !profileId.isEmpty else { return nil }
        self.serverId = serverId
        self.profileId = profileId
    }
}

struct MainTabLibrarySnapshot: Equatable {
    let authority: MainTabLibraryAuthority?
    let libraries: [Library]

    func availableLibraries(
        for currentAuthority: MainTabLibraryAuthority?
    ) -> [Library] {
        guard let currentAuthority, authority == currentAuthority else { return [] }
        return libraries
    }

    @MainActor
    static func cachedForCurrentAuthority() -> Self {
        let registry = ServerRegistry.shared
        let authority = MainTabLibraryAuthority(
            serverId: registry.activeServerId,
            profileId: registry.activeProfileId
        )
        let libraries = ResponseCache.shared.get(
            CacheKey.userLibraries,
            as: LibrariesResponse.self
        )?.libraries ?? []
        return .init(authority: authority, libraries: libraries)
    }
}

/// Closes open Requests screens once the server says Requests are off.
/// Its own modifier, so opening or closing a detail or a page updates only
/// this check and not the whole app under `ContentView`.
private struct RequestsScreensCloser: ViewModifier {
    let router: AppRouter

    /// What decides whether open Requests screens must close: the server's
    /// answer, and the pages in view, so a Requests page that comes back into
    /// view (Back from a title opened from Requests) closes too.
    private struct Check: Equatable {
        let requestsUnavailable: Bool
        let pathCount: Int
        let detailCardID: UUID?
        let detailCardPathCount: Int
    }

    private var check: Check {
        // Only an answered probe closes anything: before the first answer,
        // after a reset, and after a failed probe the store is not "off".
        let unavailable = router.authState == .authenticated
            && RequestsFeatureStore.shared.isKnownUnavailable
        #if os(iOS)
        return Check(requestsUnavailable: unavailable, pathCount: router.path.count,
            detailCardID: router.presentedItemDetail?.id, detailCardPathCount: router.itemDetailPath.count)
        #else
        return Check(requestsUnavailable: unavailable, pathCount: router.path.count,
            detailCardID: nil, detailCardPathCount: 0)
        #endif
    }

    func body(content: Content) -> some View {
        content.onChange(of: check, initial: true) { _, check in
            guard check.requestsUnavailable else { return }
            router.closeRequestsScreens()
        }
    }
}

// iOS and macOS only: tvOS builds its shell in `TVMainTabView`.
#if !os(tvOS)
struct MainTabView: View {
    @Bindable var router: AppRouter
    #if !os(iOS)
    @State private var selectedDestinationID: MainTabDestinationID = .app(.home)
    #endif
    #if os(iOS)
    /// Passes the dock of the iPhone tab on screen (Libraries, For You) to
    /// the tab bar's accessory slot.
    @State private var pageDockHost = PageDockHost()
    /// Links each card's artwork to the detail it opens (on iOS versions where
    /// zoom transitions are enabled).
    @Namespace private var detailZoomNamespace
    #endif
    /// The local audiobook opt-in; it hides audiobook libraries.
    @State private var navPrefs = AppNavPreferences.shared
    @State private var serverRegistry = ServerRegistry.shared
    /// Tagged with the server/profile that authorized the library list. A
    /// profile transition fails direct roots closed immediately, even before
    /// its cache invalidation and network refresh finish.
    @State private var librarySnapshot = MainTabLibrarySnapshot.cachedForCurrentAuthority()
    @State private var librariesStaleSinceBackground = false
    #if os(macOS)
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The sidebar's state before the player hid it, restored afterwards.
    @State private var columnVisibilityBeforePlayback: NavigationSplitViewVisibility?
    #endif
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.scenePhase) private var scenePhase
    /// Tab and sidebar labels resolve through `AppLanguage.string`; reading
    /// the locale redraws them when the app language changes.
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(SiloControlClient.self) private var siloControl
    /// For You is normally constructed lazily by TabView. Own its model at the
    /// shell level so the existing startup single-flight can fill it before
    /// the user taps the tab, making the destination paint immediately.
    @State private var recommendationsSlot = LazyModel<RecommendationsViewModel>()
    private var recommendationsViewModel: RecommendationsViewModel {
        recommendationsSlot.value { RecommendationsViewModel() }
    }
    /// Shell-owned Search state so query, results, media-type filter, request
    /// results, and preview selection survive folding, unfolding, rotation,
    /// and iPad sidebar/compact transitions without losing state.
    @State private var searchSessionSlot = LazyModel<SearchSessionState>()
    private var searchSession: SearchSessionState {
        searchSessionSlot.value { SearchSessionState() }
    }
    /// Tracks the last server/profile authority bound to `searchSession` so
    /// first appearance preserves restored sidebar Search state while actual
    /// server or profile switches reset the shared session in place.
    @State private var searchSessionAuthority: MainTabLibraryAuthority?
    /// The Siri request Search fills its field from; Search clears it.
    @State private var siriSearchRequest: AppRouter.SearchRequest?
    /// Tracks whether the iOS window has a side status/vertical-bar safe area,
    /// used only to decide when the TV remote should cover the full window.
    @State private var statusColumn: StatusColumnLayout?
    /// Tracks the shell window size so expanded regular×regular screens (Open
    /// Duo and iPad) supply larger horizontal rail cards across Home, Libraries,
    /// and For You.
    @State private var shellWindowSize: CGSize = .zero
    /// Latest section and media-type scope for each direct iPad sidebar library
    /// root, transferred into the compact Libraries tab when narrowing.
    @State private var sidebarLibraryPresentationById: [Int: LibrariesTabPresentationState] = [:]
    /// Propagates a direct-library selection (plus section and media scope) to
    /// the Libraries tab when an iPad narrows into compact width.
    @State private var requestedLibrariesTabPresentation: LibrariesTabPresentationState?
    @State private var requestedLibrariesTabNonce = 0
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    #endif

    /// Single authoritative selection binding: `router.activeDestinationID` on
    /// iOS (matched with per-tab `NavigationStack` paths in `AppRouter`), and
    /// local state on macOS.
    private var currentDestinationID: MainTabDestinationID {
        get {
            #if os(iOS)
            router.activeDestinationID
            #else
            selectedDestinationID
            #endif
        }
        nonmutating set {
            #if os(iOS)
            router.activeDestinationID = newValue
            #else
            selectedDestinationID = newValue
            #endif
        }
    }

    var body: some View {
        Group {
            #if os(iOS)
            iOSTabLayout
            #elseif os(macOS)
            macSidebarLayout
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    NowPlayingShelf(style: .card)
                }
                .sheet(
                    isPresented: Binding(
                        get: { audioStore.isShowingFullPlayer },
                        set: { if !$0 { audioStore.dismissFullPlayer() } }
                    )
                ) {
                    AudioFullPlayerView()
                        .frame(minWidth: 440, minHeight: 620)
                }
            #else
            EmptyView()
            #endif
        }
        #if os(iOS)
        .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets)
        } action: { statusColumn = $0 }
        #endif
        .tint(.siloOnSurface)
        #if os(iOS)
        .environment(\.detailZoomNamespace, DetailTransitionPolicy.usesZoomTransition ? detailZoomNamespace : nil)
        #endif
        .task(id: currentLibraryAuthority) {
            #if os(iOS)
            if let previous = searchSessionAuthority, previous != currentLibraryAuthority {
                searchSession.reset()
                sidebarLibraryPresentationById.removeAll()
                requestedLibrariesTabPresentation = nil
            }
            searchSessionAuthority = currentLibraryAuthority
            #endif
            await loadVisibleLibraries(for: currentLibraryAuthority)
        }
        .onChange(of: scenePhase) { _, phase in
            // Only a real return from background, not an `.inactive` blip.
            if phase == .background { librariesStaleSinceBackground = true }
            guard phase == .active, librariesStaleSinceBackground else { return }
            librariesStaleSinceBackground = false
            let authority = currentLibraryAuthority
            Task { await loadVisibleLibraries(for: authority) }
        }
        #if !os(tvOS)
        // Load the saved downloads scope while the splash is up: its cached
        // capability decides whether Downloads is a tab, so the tab bar is
        // final at reveal. This is disk-only and idempotent; onAppActive()
        // runs after reveal behind network work and skips the reload.
        //
        // Then mirror Android's offline start-destination: launching with no
        // network but playable local downloads lands on Downloads instead of
        // a Home screen that can't load anything.
        .task {
            _ = await DownloadManager.shared.activateScopeIfNeeded()
            await ConnectionMonitor.shared.waitForInitialPath()
            guard !ConnectionMonitor.shared.isDeviceOnline,
                  DownloadManager.shared.downloadsEnabled,
                  DownloadManager.shared.records.contains(where: { $0.isPlayableOffline }),
                  // Don't clobber a tab the user (or a deep link) already
                  // selected while this task was waiting.
                  currentDestinationID == .app(.home), router.requestedTab == nil
            else { return }
            currentDestinationID = .app(.downloads)
        }
        #endif
        #if os(iOS)
        // Cold-launch path for silent remote-control resume: scenePhase may
        // already be .active when the authenticated UI first appears, so the
        // scenePhase onChange alone would miss it. Idempotent — the controller
        // guards against duplicate probes.
        .task { siloControl.attemptAutoResumeIfIdle() }
        // Join the authenticated startup prefetch immediately and retain its
        // decoded rows in the model TabView will later display.
        .task { await recommendationsViewModel.loadRecommendations() }
        #endif
        .onChange(of: router.requestedTab) { _, tab in
            guard let tab else { return }
            currentDestinationID = resolvedRequestedMainTabDestination(
                tab,
                visibleDestinations: visibleDestinations
            )
            router.requestedTab = nil
        }
        #if os(iOS)
        .onChange(of: router.activeDestinationID, initial: true) { _, destination in
            pageDockHost.setActiveDestination(destination)
        }
        .onChange(of: router.requestedSearch) { _, _ in
            openRequestedSearch()
        }
        .task { openRequestedSearch() }
        .onChange(of: hSize, initial: true) { _, newSize in
            if newSize == .compact {
                reconcileCompactDestinationIfNeeded()
            }
        }
        #endif
        .onChange(of: navPrefs.showAudiobooks) { _, _ in
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onChange(of: RequestsFeatureStore.shared.isEnabled) { _, _ in
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onChange(of: librarySnapshot) { _, _ in
            #if os(macOS)
            // The fallback Libraries row gives way to the real library rows
            // once the list loads; stay in libraries instead of going Home.
            if selectedDestinationID == .app(.libraries) {
                selectedDestinationID = resolvedRequestedMainTabDestination(
                    .libraries,
                    visibleDestinations: visibleDestinations
                )
                return
            }
            #endif
            currentDestinationID = resolvedVisibleMainTabDestination(
                currentDestinationID,
                visibleDestinations: visibleDestinations
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) {
            notification in
            guard let authority = currentLibraryAuthority,
                  let response = notification.object as? LibrariesResponse
            else { return }
            librarySnapshot = .init(authority: authority, libraries: response.libraries)
        }
        #if os(iOS)
        .modifier(AudioPlayerPresentationModifier(router: router))
        .modifier(PlayerPresentationModifier(router: router))
        .modifier(ItemDetailPresentationModifier(router: router, zoomNamespace: detailZoomNamespace))
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(width: proxy.size.width.rounded(), height: proxy.size.height.rounded())
        } action: { newSize in
            if newSize != shellWindowSize {
                shellWindowSize = newSize
            }
            let splitsDetail = PhoneDetailHeroLayout.usesSplitLayout(pageSize: newSize, verticalSizeClass: vSize)
            if router.presentsItemDetailFullWindow != splitsDetail {
                router.presentsItemDetailFullWindow = splitsDetail
                // A detail opened on the iPhone Duo's folded screen would stay a
                // capped card with black bars beside it once unfolded.
                if !audioStore.isShowingFullPlayer && !siloControl.isShowingRemoteControl {
                    router.refitItemDetail()
                }
            }
        }
        .environment(
            \.homeFeedCardWidths,
            HomeFeedCardWidths.expanded(
                containerSize: shellWindowSize,
                horizontalSizeClass: hSize,
                verticalSizeClass: vSize
            )
        )
        // An open detail presents the remote itself, over its own page
        // (`ItemDetailRemotePlaybackPresentation`).
        .siloRemoteControl(
            isPresented: Binding(
                get: { siloControl.isShowingRemoteControl && router.presentedItemDetail == nil },
                // Closing because a detail took the remote over is not the
                // user closing it.
                set: { if !$0, router.presentedItemDetail == nil { siloControl.hideRemoteControl() } }
            ),
            coversWindow: SiloControlRemotePresentation.coversWindow(
                isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
                presentsDetailFullWindow: router.presentsItemDetailFullWindow,
                hasStatusColumn: statusColumn != nil,
                horizontalSizeClass: hSize,
                verticalSizeClass: vSize
            ),
            controller: siloControl
        )
        #endif
        // Outside the presentation modifiers so presented covers (audio
        // player, video player) inherit the router — ErrorView requires
        // it and traps when it's absent.
        .environment(router)
    }

    #if os(iOS)
    /// Opens Search for a Siri request: the iPad sidebar Search tab when
    /// regular width on iPad, else Search pushed onto the active tab's stack.
    private func openRequestedSearch() {
        guard let request = router.requestedSearch else { return }
        router.requestedSearch = nil
        siriSearchRequest = request
        router.pendingReplaceRemotePlayback = nil
        router.pendingOfflinePlayChoice = nil
        router.presentedPlayer = nil
        audioStore.dismissFullPlayer()
        siloControl.hideRemoteControl()
        router.dismissItemDetail()
        Self.routeRequestedSearch(
            on: router,
            usesSidebarSearchTab: usesSidebarCapableIdiom && hSize != .compact
        )
    }

    static func routeRequestedSearch(on router: AppRouter, usesSidebarSearchTab: Bool) {
        if usesSidebarSearchTab {
            router.popToRoot(for: .app(.search))
            router.activeDestinationID = .app(.search)
        } else {
            router.popToRoot()
            router.navigate(to: .search)
        }
    }

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// Only iPad and iOS-app-on-Mac expose a sidebar in `TabView(.sidebarAdaptable)`.
    /// Regular iPhones and iPhone Duo (across all poses: closed, open portrait,
    /// open landscape, and half-folded) use native adaptive tabs and dynamic
    /// vertical/horizontal toolbars with no sidebar.
    private var usesSidebarCapableIdiom: Bool {
        Self.allowsSidebarPlacement(
            isPad: isPad,
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac
        )
    }

    static func allowsSidebarPlacement(isPad: Bool, isiOSAppOnMac: Bool) -> Bool {
        isPad || isiOSAppOnMac
    }

    /// Direct library destinations shown inside the iPad sidebar's Libraries
    /// section. Filtered by the profile's audiobook preference.
    private var iPadSidebarLibraryDestinations: [MainTabDestination] {
        librarySnapshot
            .availableLibraries(for: currentLibraryAuthority)
            .filter { navPrefs.showAudiobooks || !$0.isAudiobookLibrary }
            .map { library in
                let icon = macSidebarIcon(for: library)
                return MainTabDestination.library(
                    id: library.id,
                    label: library.name,
                    icon: icon.icon,
                    selectedIcon: icon.selectedIcon
                )
            }
    }

    /// Fallback destination when an iPad sidebar-only tab adapts into a compact
    /// presentation (Split View / Slide Over) where only core tabs exist.
    enum CompactFallbackDestination: Equatable {
        case librariesTab(showing: Int)
        case home(opening: Route)
        case unchanged
    }

    static func compactFallbackDestination(
        from current: MainTabDestinationID
    ) -> CompactFallbackDestination {
        switch current {
        case .library(let libraryId):
            return .librariesTab(showing: libraryId)
        case .app(.search):
            return .home(opening: .search)
        case .app(.requests):
            return .home(opening: .requestsHub)
        default:
            return .unchanged
        }
    }

    /// Preserves the user's current screen and pushed routes when an iPad
    /// window narrows to compact width while a sidebar-only destination is open.
    private func reconcileCompactDestinationIfNeeded() {
        let current = router.activeDestinationID
        switch Self.compactFallbackDestination(from: current) {
        case .librariesTab(let libraryId):
            let presentation = sidebarLibraryPresentationById[libraryId]
                ?? LibrariesTabPresentationState(libraryId: libraryId, tab: .recommended, videoScope: .movie)
            if let key = librarySelectionStorageKey(fixedLibraryId: nil) {
                UserDefaults.standard.set(presentation.libraryId, forKey: key)
            }
            requestedLibrariesTabPresentation = presentation
            requestedLibrariesTabNonce &+= 1
            router.transferStack(from: current, to: .app(.libraries))
            router.activeDestinationID = .app(.libraries)
        case .home(let route):
            router.transferStack(
                from: current,
                to: .app(.home),
                prepending: route,
                preservingDestination: true
            )
            router.activeDestinationID = .app(.home)
        case .unchanged:
            break
        }
    }
    #endif

    private var projectedDestinations: [MainTabDestination] {
        mainTabDestinations(downloadsEnabled: DownloadManager.shared.downloadsEnabled)
    }

    /// Every destination reachable in the current shell.
    private var visibleDestinations: [MainTabDestination] {
        #if os(macOS)
        macSidebarSectionList.flatMap(\.items)
        #elseif os(iOS)
        if usesSidebarCapableIdiom {
            var all = projectedDestinations + iPadSidebarLibraryDestinations + [.app(.search)]
            if RequestsFeatureStore.shared.isEnabled {
                all.append(.app(.requests))
            }
            return all
        }
        return projectedDestinations
        #else
        projectedDestinations
        #endif
    }

    #if os(macOS)
    /// The Mac sidebar's groups. Every library the profile can open gets its
    /// own row.
    private var macSidebarSectionList: [MacSidebarSection] {
        macSidebarSections(
            destinations: projectedDestinations,
            libraries: librarySnapshot.availableLibraries(for: currentLibraryAuthority),
            showAudiobooks: navPrefs.showAudiobooks,
            requestsEnabled: RequestsFeatureStore.shared.isEnabled
        )
    }
    #endif

    private var currentLibraryAuthority: MainTabLibraryAuthority? {
        MainTabLibraryAuthority(
            serverId: serverRegistry.activeServerId,
            profileId: serverRegistry.activeProfileId
        )
    }

    private func loadVisibleLibraries(for authority: MainTabLibraryAuthority?) async {
        let retainedLibraries = librarySnapshot.authority == authority
            ? librarySnapshot.libraries
            : []
        librarySnapshot = .init(authority: authority, libraries: retainedLibraries)
        guard let authority else { return }
        do {
            let response = try await StartupContentPrefetcher.fetchUserLibraries()
            guard !Task.isCancelled, currentLibraryAuthority == authority else { return }
            librarySnapshot = .init(authority: authority, libraries: response.libraries)
        } catch {
            // Keep the active-profile cache, or fail closed with no direct
            // library roots when there is no safe offline routing metadata.
        }
    }

    private var selectedDestination: MainTabDestination {
        visibleDestinations.first(where: { $0.id == currentDestinationID })
            ?? .app(.home)
    }

    private var sidebarTitle: String {
        serverRegistry.activeServer?.displayName ?? "Silo"
    }

    #if os(iOS)
    /// Single unified adaptive navigation shell across Regular iPhone, Closed
    /// iPhone Duo, Open iPhone Duo (Portrait & Landscape), Partially Folded
    /// iPhone Duo (Book & Tabletop), and iPad (Sidebar, Top Tabs, Split View,
    /// Slide Over).
    ///
    /// Putting each tab's `NavigationStack` inside its `Tab` lets iOS 27.1+
    /// place navigation bars, toolbars, and tabs natively along the system's
    /// preferred edge on iPhone Duo (trailing vertical bar when closed or open
    /// landscape; bottom tabs + top bar when open portrait or on standard
    /// iPhone) with zero shell teardown on fold/rotate, while iPad gets a
    /// native collapsible sidebar with direct library sections.
    private var iOSTabLayout: some View {
        let directLibraries = usesSidebarCapableIdiom ? iPadSidebarLibraryDestinations : []
        return TabView(selection: $router.activeDestinationID) {
            tabItem(for: .app(.home))

            if usesSidebarCapableIdiom && !directLibraries.isEmpty {
                tabItem(for: .app(.libraries))
                    .defaultVisibility(.hidden, for: .sidebar)
            } else {
                tabItem(for: .app(.libraries))
            }

            tabItem(for: .app(.recommendations))
            tabItem(for: .app(.calendar))

            if DownloadManager.shared.downloadsEnabled {
                tabItem(for: .app(.downloads))
            }

            if usesSidebarCapableIdiom {
                if !directLibraries.isEmpty {
                    TabSection(AppLanguage.string(.shellSidebarSectionLibraries, locale: locale)) {
                        ForEach(directLibraries) { destination in
                            tabItem(for: destination)
                                .tabPlacement(.sidebarOnly)
                        }
                    }
                }

                TabSection(AppLanguage.string(.shellSidebarSectionDiscover, locale: locale)) {
                    tabItem(for: .app(.search))
                        .tabPlacement(.sidebarOnly)
                    if RequestsFeatureStore.shared.isEnabled {
                        tabItem(for: .app(.requests))
                            .tabPlacement(.sidebarOnly)
                    }
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .modifier(AdaptiveTabBarPlacementModifier(prefersSidebar: usesSidebarCapableIdiom))
        .tabViewSidebarHeader {
            if usesSidebarCapableIdiom {
                HStack(spacing: 10) {
                    SiloWordmarkView(width: 68)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }
        }
        .siloTabBarMinimizeOnScroll(isEnabled: pageDockHost.tabBarMinimizesOnScroll)
        .modifier(NowPlayingShelfAttachment(showsCard: false))
        .environment(pageDockHost)
    }

    private func tabItem(for destination: MainTabDestination) -> some TabContent<MainTabDestinationID> {
        Tab(destination.title, systemImage: destination.icon, value: destination.id) {
            NavigationStack(path: router.pathBinding(for: destination.id)) {
                destinationContent(for: destination)
                    .navigationDestination(for: Route.self) { route in
                        routeContent(for: route)
                    }
            }
            .environment(\.mainTabDestinationID, destination.id)
        }
    }
    #endif

    #if os(macOS)
    private var macSidebarLayout: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacSidebar(
                sections: macSidebarSectionList,
                highlight: macSidebarHighlight(
                    selected: selectedDestinationID,
                    pushedRoutes: router.visiblePushedRoutes
                ),
                onSelect: selectSidebarDestination
            )
                .navigationTitle(sidebarTitle)
                .navigationSplitViewColumnWidth(
                    min: SiloTheme.macSidebarMinWidth,
                    ideal: SiloTheme.macSidebarIdealWidth,
                    max: SiloTheme.macSidebarMaxWidth
                )
        } detail: {
            sidebarDetailContent
        }
        // One canvas for the window, title bar and page, so no separate
        // strip sits beside the sidebar.
        .containerBackground(Color.siloPageCanvas, for: .window)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .focusedSceneValue(\.macShellActions, macShellActions)
        .background(MacBackNavigationMonitor(
            isPlayerOnScreen: isPlayerOnScreen,
            canGoBack: !router.path.isEmpty,
            goBack: { router.goBack() }
        ))
        .onChange(of: isPlayerOnScreen) { _, isPlaying in
            // The player gets the whole window; the sidebar comes back as it
            // was when playback ends.
            withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) {
                if isPlaying {
                    columnVisibilityBeforePlayback = columnVisibility
                    columnVisibility = .detailOnly
                } else if let previous = columnVisibilityBeforePlayback {
                    columnVisibility = previous
                    columnVisibilityBeforePlayback = nil
                }
            }
        }
    }

    private var isPlayerOnScreen: Bool {
        switch router.visiblePushedRoutes.last {
        case .player, .playerWithFile, .offlinePlayer: return true
        default: return false
        }
    }

    /// The menu bar's commands for this window.
    private var macShellActions: MacShellActions {
        MacShellActions(
            canGoBack: !router.path.isEmpty,
            isPlayerOnScreen: isPlayerOnScreen,
            destinationGroups: macSidebarSectionList.map { section in
                section.items.map { MacShellActions.Destination(id: $0.id, title: $0.title) }
            },
            goBack: { router.goBack() },
            select: { selectSidebarDestination($0) },
            openSettings: {
                // Settings already on the stack stays where it is.
                guard !router.visiblePushedRoutes.contains(.settings) else { return }
                router.navigate(to: .settings)
            }
        )
    }

    private var sidebarDetailContent: some View {
        NavigationStack(path: $router.path) {
            destinationContent(for: selectedDestination)
                .id(selectedDestination.id)
                // The sidebar shows the logo and the selected row; a window
                // title on root pages would repeat them.
                .toolbar(removing: .title)
                .modifier(MacRootPageTopInset(
                    // Search and Requests keep the toolbar strip: their
                    // fields live there.
                    reclaimsToolbarStrip: selectedDestination.id != .app(.search)
                        && selectedDestination.id != .app(.requests)
                ))
                .navigationDestination(for: Route.self) { route in
                    routeContent(for: route)
                }
        }
    }

    /// Sidebar rows are root destinations, even when the same row is already
    /// selected beneath a pushed screen. Clear the detail stack first so, for
    /// example, tapping Home while Search is open actually returns to Home.
    private func selectSidebarDestination(_ destinationID: MainTabDestinationID) {
        router.popToRoot()
        selectedDestinationID = destinationID
    }
    #endif

    @ViewBuilder
    private func destinationContent(for destination: MainTabDestination) -> some View {
        switch destination.id {
        case .app(let tab):
            tabContent(for: tab)
        case .library(let libraryId):
            #if os(iOS)
            LibrariesTabView(
                fixedLibraryId: libraryId,
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries,
                onPresentationStateChange: { presentation in
                    if sidebarLibraryPresentationById[libraryId] != presentation {
                        sidebarLibraryPresentationById[libraryId] = presentation
                    }
                }
            )
            #else
            LibrariesTabView(
                fixedLibraryId: libraryId,
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries
            )
            #endif
        }
    }

    private func acceptLoadedLibraries(
        authority: MainTabLibraryAuthority?,
        libraries: [Library]
    ) {
        guard let authority, authority == currentLibraryAuthority else { return }
        librarySnapshot = .init(authority: authority, libraries: libraries)
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .home:
            HomeView()

        case .libraries:
            #if os(iOS)
            LibrariesTabView(
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries,
                requestedPresentation: requestedLibrariesTabPresentation,
                requestedPresentationNonce: requestedLibrariesTabNonce
            )
            #else
            LibrariesTabView(
                libraryAuthority: currentLibraryAuthority,
                onLibrariesLoaded: acceptLoadedLibraries
            )
            #endif

        case .search:
            #if os(iOS)
            SearchView(session: searchSession, seededQuery: $siriSearchRequest)
            #else
            SearchView()
            #endif

        case .recommendations:
            #if os(iOS)
            RecommendationsView(viewModel: recommendationsViewModel)
            #else
            RecommendationsView()
            #endif

        case .calendar:
            CalendarView()

        case .downloads:
            DownloadsView()

        case .requests:
            RequestsHubView()

        case .settings:
            SettingsView()

        case .switchProfile, .switchServer:
            // tvOS-only sidebar shortcuts; filtered out of iOS visibleCases.
            EmptyView()
        }
    }

    @ViewBuilder
    private func routeContent(for route: Route) -> some View {
        switch route {
        case .libraryCollection(let libraryId, let collectionId, let title, let kind, let mediaScope):
            LibraryCollectionDetailView(
                libraryId: libraryId,
                collectionId: collectionId,
                title: title,
                kind: kind,
                mediaScope: mediaScope
            )
        case .itemDetail(let contentId, _, let libraryId, let context):
            ItemDetailView(contentId: contentId, libraryId: libraryId, resumeContext: context)
        case .personDetail(let personId):
            PersonDetailView(personId: personId)
        case .sectionCatalog(let target):
            SectionCatalogView(target: target)
        case .boxSet(let id, let libraryId):
            BoxSetDetailView(id: id, libraryId: libraryId)
        case .player(let contentId, let startFromBeginning, let resumePosition, let prefersLastUsedVersion, let libraryId):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                libraryId: libraryId,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition,
                prefersLastUsedVersion: prefersLastUsedVersion
            )
            #else
            // Player is presented as a full-screen cover (see MainTabView)
            // so it isn't boxed into the iPad detail pane. This route arm
            // exists only so switch exhaustiveness holds.
            EmptyView()
            #endif
        case .playerWithFile(
            let contentId,
            let fileId,
            let pinsVersion,
            let audioTrackIndex,
            let subtitleTrackIndex,
            let startFromBeginning,
            let resumePosition,
            let libraryId
        ):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                libraryId: libraryId,
                preferredFileId: fileId,
                pinsVersion: pinsVersion,
                preferredAudioTrackIndex: audioTrackIndex,
                preferredSubtitleTrackIndex: subtitleTrackIndex,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition
            )
            #else
            EmptyView()
            #endif
        case .favorites:
            FavoritesView()
        case .watchlist:
            WatchlistView()
        case .history:
            HistoryView()
        case .collections:
            CollectionsView()
        case .collectionDetail(let id, let title):
            CollectionDetailView(collectionId: id, title: title)
        case .watchParty:
            #if os(iOS)
            WatchPartyHubView(session: .shared)
            #else
            EmptyView()
            #endif
        case .requestsHub:
            RequestsHubView()
        case .requestDetail(let mediaType, let tmdbId):
            RequestDetailView(mediaType: mediaType, tmdbId: tmdbId)
        case .myRequests:
            MyRequestsView()
        case .requestDiscoverRow(let key, let title):
            RequestDiscoverRowView(rowKey: key, title: title)
        case .search:
            #if os(iOS)
            SearchView(session: searchSession, seededQuery: $siriSearchRequest)
            #else
            SearchView()
            #endif
        case .settings:
            SettingsView()
        case .serverList:
            ServerListView()
        case .accounts:
            #if os(tvOS)
            TVAccountsSettingsView()
            #else
            AccountsSettingsView()
            #endif
        case .changeAccount:
            #if os(tvOS)
            TVChangeAccountView()
            #else
            ChangeAccountView()
            #endif
        case .offlinePlayer(let downloadId, let contentId, let startFromBeginning, let resumePosition):
            #if os(macOS)
            PlayerView(
                contentId: contentId,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition,
                offlineDownloadId: downloadId
            )
            #else
            // Presented as a full-screen cover (see MainTabView). This arm
            // exists only for switch exhaustiveness.
            EmptyView()
            #endif
        case .offlineSeriesBrowse(let seriesId):
            OfflineSeriesBrowseView(seriesId: seriesId)
        case .offlineDownloadDetail(let downloadId):
            OfflineDownloadDetailView(downloadId: downloadId)
        case .autoDownloads:
            AutoDownloadsView()
        default:
            EmptyStateView(icon: "questionmark.circle", title: AppLanguage.string(.shellRouteUnknown), subtitle: nil)
                .siloPageBackground()
        }
    }
}
#endif

#if os(iOS)
/// Applies the default tab bar placement for `TabView(.sidebarAdaptable)`:
/// `.sidebar` on iPad / iOS-app-on-Mac, and `.automatic` on iPhone / iPhone Duo
/// so iPhone Duo uses native dynamic vertical/horizontal bars with no sidebar.
private struct AdaptiveTabBarPlacementModifier: ViewModifier {
    let prefersSidebar: Bool

    func body(content: Content) -> some View {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.0, *) {
            content.defaultTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        } else {
            content.defaultAdaptableTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        }
        #else
        content.defaultAdaptableTabBarPlacement(prefersSidebar ? .sidebar : .automatic)
        #endif
    }
}

/// Controls whether catalog details use the card-originating `.zoom` full-screen
/// transition. On iOS 27.1+, `.navigationTransition(.zoom(...))` dismissal
/// restores stale horizontal bar traits after folding (`open Details → unfold
/// Duo → close Duo → dismiss Details`), breaking native vertical bars on Home.
enum DetailTransitionPolicy {
    static var usesZoomTransition: Bool {
        if #available(iOS 27.1, *) {
            return false
        }
        return true
    }
}
#endif

#if os(iOS)
/// Presents the open detail over the tabs. Its own modifier, so opening or
/// closing a detail updates these presentations and not the tab view, which
/// would refresh every tab's title and icon in the frame the detail opens in.
private struct ItemDetailPresentationModifier: ViewModifier {
    let router: AppRouter
    /// Links each card's artwork to the detail it opens.
    let zoomNamespace: Namespace.ID

    @Environment(AudioPlaybackStore.self) private var audioStore

    func body(content: Content) -> some View {
        content
            .sheet(
                item: itemDetailBinding(coversWindow: false),
                onDismiss: { router.itemDetailPresentationDidDismiss() }
            ) { presentation in
                itemDetail(presentation, zooms: false)
            }
            .fullScreenCover(
                item: itemDetailBinding(coversWindow: true),
                onDismiss: { router.itemDetailPresentationDidDismiss() }
            ) { presentation in
                itemDetail(presentation, zooms: true)
            }
    }

    /// The open detail, routed to its presentation. Catalog details cover the
    /// full window on both iPhone and iPad, so the system's zoom transition
    /// owns the drag that closes the detail and iPad portrait never leaves the
    /// underlying poster grid peeking around a centered card. Request details
    /// keep the sheet: their one-column page would stretch across wide displays.
    private func itemDetailBinding(coversWindow: Bool) -> Binding<AppRouter.ItemDetailPresentation?> {
        func belongsHere(_ presentation: AppRouter.ItemDetailPresentation) -> Bool {
            (presentation.request == nil) == coversWindow
        }
        return Binding(
            get: { router.presentedItemDetail.flatMap { belongsHere($0) ? $0 : nil } },
            set: { newValue in
                // The host the detail just left must not close it as it
                // moves to the other one (see `refitItemDetail`).
                if newValue == nil, let current = router.presentedItemDetail, !belongsHere(current) {
                    return
                }
                router.presentedItemDetail = newValue
            }
        )
    }

    /// Passes the audio store in explicitly. When the iPad app runs on a Mac,
    /// presented content doesn't inherit it, and the detail's audio player
    /// modifier traps reading it as the sheet appears.
    private func itemDetail(_ presentation: AppRouter.ItemDetailPresentation, zooms: Bool) -> some View {
        let activeNamespace = (zooms && DetailTransitionPolicy.usesZoomTransition) ? zoomNamespace : nil
        return ItemDetailSheet(presentation: presentation, router: router, zoomNamespace: activeNamespace)
            .environment(audioStore)
    }
}
#endif

#if os(iOS)
/// The catalog detail: a full-screen cover on iPhone and iPad (Request
/// details stay a sheet). It owns a small nested navigation stack for episode
/// and Cast & Crew hops, while the tab/sidebar navigation underneath remains
/// exactly where the user left it.
private struct ItemDetailSheet: View {
    let presentation: AppRouter.ItemDetailPresentation
    @Bindable var router: AppRouter
    /// Set for the iPhone's full-screen cover, nil for a sheet.
    let zoomNamespace: Namespace.ID?

    var body: some View {
        sheetContent
            .modifier(DetailZoomTransition(
                // With no card to grow from, as for a deep link, the zoom
                // starts from the centre and the drag still closes it.
                sourceID: presentation.zoomSourceID ?? presentation.id,
                namespace: zoomNamespace
            ))
    }

    private var sheetContent: some View {
        NavigationStack(path: $router.itemDetailPath) {
            GeometryReader { geometry in
                let size = pageSize(geometry)
                // Equatable, so the frame settling over the presentation's
                // first passes re-places the page without rebuilding it.
                ItemDetailSheetRoot(presentation: presentation, router: router)
                    .equatable()
                    .frame(width: size.width, height: size.height)
                    .environment(\.detailPageWidthHint, size.width)
                    .detailSwipeBack(
                        allowsFullScreenCover: zoomNamespace == nil,
                        onDismiss: router.dismissItemDetail
                    )
            }
                .navigationDestination(for: Route.self) { route in
                    destination(for: route)
                        .environment(\.detailPullBackAction, {
                            withAnimation { router.goBackInItemDetail() }
                        })
                }
                .toolbarBackground(.hidden, for: .navigationBar)
        }
        // The sheet host reserves a bottom safe-area strip for the home
        // indicator. Let the detail surface paint through that strip; the
        // scroll content already owns its own bottom breathing room.
        .ignoresSafeArea(.container, edges: .bottom)
        // A page-sized sheet avoids the narrow form-card treatment on iPad,
        // while the large detent raises the rounded card to the top safe area.
        // A wide, short iPad window gets a sheet as large as the window
        // instead, so the split page has room. These apply to a sheet; an
        // iPhone presents catalog details in a full-screen cover (see
        // `itemDetailBinding`). Nothing is drawn over the source page, so it
        // stays in view behind the card as it is pulled away.
        .presentationSizing(ItemDetailSheetSizing(fillsWindow: presentation.fillsWindow))
        .presentationDetents([.large])
        // Nested pages handle a top pull as Back. The sheet's native dismiss
        // remains available only at the root, preserving the source page.
        .interactiveDismissDisabled(!router.itemDetailPath.isEmpty)
        .modifier(PlayerPresentationModifier(router: router, detailPresentationID: presentation.id))
        .modifier(AudioPlayerPresentationModifier(router: router, detailPresentationID: presentation.id))
        .modifier(ItemDetailRemotePlaybackPresentation(router: router))
    }

    /// The page's frame: the sheet's container, down through the home
    /// indicator strip. The full-screen cover first lays the page out with
    /// no size at all, as its zoom transition sets up; the page would build
    /// every section at a sliver's width and again a moment later. That
    /// pass gets the size the cover settles at, the window below its top
    /// safe area, so the page lays out once at the size it is drawn.
    private func pageSize(_ geometry: GeometryProxy) -> CGSize {
        let measured = CGSize(
            width: geometry.size.width,
            height: geometry.size.height + geometry.safeAreaInsets.bottom
        )
        guard zoomNamespace != nil, measured.width <= 0 || geometry.size.height <= 0,
              let window = UIApplication.shared.connectedScenes
                  .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return measured }
        return CGSize(
            width: window.bounds.width,
            height: window.bounds.height - window.safeAreaInsets.top
        )
    }

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .itemDetail(let contentId, _, let libraryId, let context):
            ItemDetailView(contentId: contentId, libraryId: libraryId, resumeContext: context)
        case .personDetail(let personId):
            PersonDetailView(personId: personId)
        case .boxSet(let id, let libraryId):
            BoxSetDetailView(id: id, libraryId: libraryId)
        case .requestDetail(let mediaType, let tmdbId):
            RequestDetailView(mediaType: mediaType, tmdbId: tmdbId)
        case .sectionCatalog(let target):
            SectionCatalogView(target: target)
        case .libraryCollection(let libraryId, let collectionId, let title, let kind, let mediaScope):
            LibraryCollectionDetailView(
                libraryId: libraryId,
                collectionId: collectionId,
                title: title,
                kind: kind,
                mediaScope: mediaScope
            )
        case .collectionDetail(let id, let title):
            CollectionDetailView(collectionId: id, title: title)
        default:
            EmptyView()
        }
    }
}

/// The page `ItemDetailSheet` opens on. Its closures all lead to `router`,
/// so two values with the same presentation and router draw the same page.
private struct ItemDetailSheetRoot: View, Equatable {
    let presentation: AppRouter.ItemDetailPresentation
    let router: AppRouter

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.presentation == rhs.presentation && lhs.router === rhs.router
    }

    var body: some View {
        if let request = presentation.request {
            RequestDetailView(
                mediaType: request.mediaType,
                tmdbId: request.tmdbId,
                onClose: router.dismissItemDetail
            )
        } else if let section = presentation.section {
            SectionCatalogView(target: section, onClose: router.dismissItemDetail)
        } else if let boxSet = presentation.boxSet {
            BoxSetDetailView(id: boxSet.id, libraryId: boxSet.libraryId, onClose: router.dismissItemDetail)
        } else {
            ItemDetailView(
                contentId: presentation.contentId,
                libraryId: presentation.libraryId,
                onClose: router.dismissItemDetail,
                resumeContext: presentation.resumeContext,
                // Unfolding the iPhone Duo rebuilds the detail (see
                // `refitItemDetail`); it reopens on this selection.
                onSeriesSelection: router.itemDetailSeriesSelectionDidChange
            )
        }
    }
}

/// Grows the detail out of the card that opened it. The same transition
/// lets a drag carry it away and back into that card.
private struct DetailZoomTransition: ViewModifier {
    let sourceID: UUID
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if DetailTransitionPolicy.usesZoomTransition, let namespace {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

/// `.page` normally; the whole window when `fillsWindow`. iPadOS keeps the
/// sheet inside the window, so an unbounded proposal fills it.
private struct ItemDetailSheetSizing: PresentationSizing {
    let fillsWindow: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        fillsWindow ? .infinity : PagePresentationSizing.page.proposedSize(for: root, context: context)
    }
}
#endif
