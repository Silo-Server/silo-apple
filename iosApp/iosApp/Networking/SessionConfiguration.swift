import Foundation
import SwiftUI
import OSLog

/// Lives across changes of screen. Stores retain their own write and recovery policies.
@MainActor
@Observable
final class SessionConfiguration {
    static let shared = SessionConfiguration()
    private(set) var generation: UInt64 = 0
    private(set) var owner: HTTPRequestIdentity?

    /// Display-only decisions. No artwork URLs, credentials, quotas or room data.
    struct Layout: Codable, Equatable {
        var requests: Bool?
        var shuffle: [String]?
        var metadataSettings: Bool?
        var collectionGroups: Bool?
        var ratings: Set<String>?
        var downloads: DownloadCapability.Access?
        var subtitleSearch: Bool?
        var themeSettings: Bool?
        var watchParty: Bool?
        var advisorySettings: Bool?
    }
    private(set) var layout = Layout()

    static func key(for owner: HTTPRequestIdentity) -> String {
        owner.accountScopedKey("silo.layout.v1", suffix: owner.clientFamily)
    }

    func record(_ change: (inout Layout) -> Void) {
        guard let owner, AccountLocalData.permitsWrite(owner), owner == HTTPRequestIdentity.activeProfile(),
              TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
        var next = layout
        change(&next)
        guard next != layout else { return }
        layout = next
        if let data = try? JSONEncoder().encode(next) {
            SharedDefaults.shared.set(data, forKey: Self.key(for: owner))
        }
    }

    private(set) var switchingAccounts = false
    @ObservationIgnored private var flight: Task<Void, Never>?
    @ObservationIgnored private var followUpReason: String?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var began = ContinuousClock.now
    @ObservationIgnored private var consumers: Set<UUID> = []
    @ObservationIgnored private var socket: Task<Void, Never>?
    @ObservationIgnored private var pending: Set<SettingKey> = []
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var needsCatchup = false
    @ObservationIgnored private var needsAccessCheck = false
    @ObservationIgnored private var overrides: [String: SettingJSONValue]?
    @ObservationIgnored private var overrideRevision: UInt64 = 0
    @ObservationIgnored private var pendingRewatch = false
    @ObservationIgnored private var rewatchEnabled: Bool?
    @ObservationIgnored private var rewatchRead: UInt64 = 0
    private(set) var playTargetRevision: UInt64 = 0
    nonisolated private static let logger = Logger(subsystem: "org.siloserver.silo", category: "Configuration")

    nonisolated static func trace(_ event: String) {
        #if DEBUG
        logger.debug("\(event, privacy: .public)")
        #endif
    }

    func mark(_ event: String) {
        let elapsed = ContinuousClock.now - began
        Self.logger.debug("\(event, privacy: .public) after \(elapsed.description, privacy: .public)")
    }

    func leaveProfile() {
        if owner != nil { invalidate() }
        RequestsFeatureStore.shared.select(nil)
    }

    func beginAccountSwitch() {
        switchingAccounts = true
        invalidate()
    }

    func finishAccountSwitch() {
        switchingAccounts = false
        seed()
    }

    #if os(iOS)
    private(set) var metadataAccess: MetadataAccess?
    let metadataJobs = MetadataRefreshCenter()
    @ObservationIgnored private var metadataRevision = 0

    private func refreshMetadataAccess() async {
        guard let owner else { return }
        metadataRevision &+= 1
        let revision = metadataRevision
        let client = SiloAPI.shared.apiV2Client
        guard let auth = try? await TokenStore.shared.captureRequestAuth(expected: owner).ordinaryIdentity,
              auth.credentialOwner != .temporary, let account = try? await client.currentUser() else {
            if revision == metadataRevision { metadataAccess = nil }
            return
        }
        // Foreground profile hydration may already be in flight. Join it
        // before deciding whether this owner can read admin capabilities.
        if account.role == .admin, auth.profileId != nil {
            await CurrentProfileStore.shared.refresh()
        }
        guard revision == metadataRevision, self.owner == owner, !Task.isCancelled else { return }
        let capabilities = account.role == .admin && CurrentProfileStore.shared.freshProfile?.isPrimary == true
            ? try? await client.metadataCatalogCapabilities(auth: auth) : nil
        guard await client.isCurrentOwner(auth), revision == metadataRevision, self.owner == owner else { return }
        metadataAccess = MetadataAccess(auth: auth, account: account, capabilities: capabilities)
    }
    #endif

    func invalidate() {
        #if os(iOS)
        metadataRevision &+= 1
        metadataAccess = nil
        metadataJobs.reset()
        #endif
        generation &+= 1
        mark("owner invalidated")
        socket?.cancel()
        socket = nil
        eventTask?.cancel()
        eventTask = nil
        pending.removeAll()
        needsCatchup = false
        needsAccessCheck = false
        flight?.cancel()
        flight = nil
        followUpReason = nil
        overrides = nil
        pendingRewatch = false
        rewatchEnabled = nil
        overrideRevision &+= 1
        suspended = false
        lastRefresh = nil
        owner = nil
        layout = Layout()
        RequestsFeatureStore.shared.suspend()
        #if !os(tvOS)
        DownloadManager.shared.resetCapabilitySession()
        #endif
        DirectConnections.shared.accountChanged()
    }

    /// The remote playback receiver never reads the household's layout hints.
    func seed() {
        guard !switchingAccounts else { return }
        let selected = TokenStore.shared.temporaryOwnerSnapshot == nil ? HTTPRequestIdentity.activeProfile() : nil
        if selected != owner {
            if owner != nil { invalidate() }
            owner = selected
            began = .now
            let cached = selected.flatMap { SharedDefaults.shared.data(forKey: Self.key(for: $0)) }
                .flatMap { try? JSONDecoder().decode(Layout.self, from: $0) }
            layout = cached ?? Layout()
            mark(cached == nil ? "layout miss" : "layout restored")
        }
        RequestsFeatureStore.shared.select(selected, hint: layout.requests)
        OverlayPrefsStore.shared.seed(selected)
        if selected != nil { AppNavPreferences.shared.refresh() }
        mark("local seed")
        startEventsIfNeeded()
    }

    func refresh(reason: String, force: Bool = false) async {
        guard !switchingAccounts, let owner, owner == HTTPRequestIdentity.activeProfile(),
              TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
        let stamp = generation
        guard await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled,
              let auth = await TokenStore.shared.captureOrdinaryRequestAuth(),
              auth.credentialOwner != .temporary, auth.account.serverId == owner.serverId,
              auth.account.localAccountId == owner.localAccountId, auth.profileId == owner.profileId,
              ServerRegistry.normalize(url: auth.account.serverURL) == ServerRegistry.normalize(url: owner.serverURL),
              stamp == generation, owner == HTTPRequestIdentity.activeProfile() else { return }
        startEventsIfNeeded()
        if let flight {
            if force { followUpReason = reason }
            await flight.value
            return
        }
        if !force, let lastRefresh, ContinuousClock.now - lastRefresh < .seconds(30),
           RequestsFeatureStore.shared.isResolved, LiveTVFeatureStore.shared.isResolved { return }
        let task = Task { @MainActor in
            var phase = reason
            repeat {
                guard stamp == generation, !Task.isCancelled, self.owner == owner else { return }
                followUpReason = nil
                lastRefresh = .now
                #if os(iOS) || os(tvOS)
                let started = LaunchTimeline.mark()
                #endif
                mark("refresh started")
                await refreshStores(overlayPhase: phase)
                guard stamp == generation else { return }
                mark("refresh finished")
                #if os(iOS) || os(tvOS)
                LaunchTimeline.recordRefreshOutcome(
                    phase: "configuration_requests", since: started,
                    failureReason: RequestsFeatureStore.shared.isResolved ? nil : "requests_unresolved"
                )
                #endif
                guard let next = followUpReason else { break }
                phase = next
            } while true
            flight = nil
        }
        flight = task
        await task.value
    }

    func setVisible(_ visible: Bool, id: UUID) {
        if visible {
            consumers.insert(id)
            startEventsIfNeeded()
            if suspended {
                suspended = false
                let stamp = generation
                Task {
                    guard generation == stamp, !consumers.isEmpty else { return }
                    await refresh(reason: "foreground_refresh", force: true)
                }
            }
        } else {
            guard consumers.remove(id) != nil else { return }
            if consumers.isEmpty {
                if owner != nil {
                    suspended = true
                    RequestsFeatureStore.shared.requireFreshCheck()
                    StartupContentPrefetcher.invalidateLibraries(keepSnapshot: true)
                    StartupContentPrefetcher.invalidateProfiles()
                    OverlayPrefsStore.shared.markStale()
                    PlayerSettings.shared.invalidateRemoteSettings()
                }
                socket?.cancel()
                socket = nil
            }
        }
    }

    private func startEventsIfNeeded() {
        guard !consumers.isEmpty, socket == nil, !switchingAccounts, owner != nil else { return }
        let stamp = generation
        socket = Task {
            await HomeWatchStateRealtime.run(configuration: self, generation: stamp)
            guard !Task.isCancelled, stamp == generation else { return }
            socket = nil
        }
    }

    /// Fence obsolete replies immediately. The short delay combines a series
    /// of writes from one editor without delaying the invalidation itself.
    func invalidateSettings(
        keys: Set<SettingKey> = [], afterGap: Bool = false, accessChanged: Bool = false,
        rewatch: Bool = false
    ) {
        guard owner != nil else { return }
        pending.formUnion(keys)
        needsCatchup = needsCatchup || afterGap
        needsAccessCheck = needsAccessCheck || accessChanged
        let changes = Changes(keys: keys, all: afterGap)
        if changes.libraries { StartupContentPrefetcher.invalidateLibraries(keepSnapshot: afterGap) }
        if changes.profile || accessChanged { StartupContentPrefetcher.invalidateProfiles() }
        if changes.contains(.catalogMetadataLanguageOverrides) { overrideRevision &+= 1 }
        pendingRewatch = pendingRewatch || rewatch
        if rewatch || afterGap { rewatchRead &+= 1 }
        if changes.player { PlayerSettings.shared.invalidateRemoteSettings() }
        if changes.overlays { OverlayPrefsStore.shared.markStale() }
        if changes.contains(.uiTitleArt) { TitleArtPreferences.shared.invalidateRead() }
        if changes.spoilers { EpisodeSpoilerPreferences.shared.invalidateRead() }
        if changes.seek { SeekIntervalPreferences.shared.invalidateRead() }
        if changes.theme { ThemeMusicPreferences.shared.invalidateRead() }
        if changes.contains(.uiAppLanguage) { AppLanguagePreferences.shared.invalidateRead() }
        if changes.contains(.uiCardPresentation) { UICustomizationPreferences.shared.invalidateRead() }
        if changes.contains(.catalogShowAdvisoryAge) { AdvisoryAgePreferenceStore.shared.invalidateRead() }
        if accessChanged {
            LiveTVFeatureStore.shared.invalidateRead()
            RequestsFeatureStore.shared.requireFreshCheck()
            #if !os(tvOS)
            DownloadManager.shared.invalidateCapabilityRead()
            #endif
        }
        guard eventTask == nil else { return }
        let stamp = generation
        eventTask = Task {
            // Keep the task cancellable throughout application. Events that
            // arrive during an await retire old reads and queue one more pass.
            defer { if stamp == generation { eventTask = nil } }
            repeat {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard stamp == generation else { return }
                let changes = Changes(keys: pending, all: needsCatchup, rewatch: pendingRewatch)
                pendingRewatch = false
                let check = needsAccessCheck
                pending.removeAll()
                needsCatchup = false
                needsAccessCheck = false
                await apply(changes, stamp: stamp, checkAccess: check)
            } while stamp == generation && (!pending.isEmpty || pendingRewatch || needsCatchup || needsAccessCheck)
        }
    }

    struct Changes {
        let keys: Set<SettingKey>
        let all: Bool
        var rewatch = false
        func contains(_ key: SettingKey) -> Bool { all || keys.contains(key) }
        var libraries: Bool { contains(.uiDisabledLibraryIds) }
        var metadata: Bool { contains(.catalogMetadataLanguage) || contains(.catalogMetadataLanguageOverrides) }
        var profile: Bool { metadata || contains(.playbackSubtitleLanguage) || contains(.playbackSubtitleMode)
            || contains(.playbackShowForcedSubtitles) || contains(.playbackAudioLanguage) }
        // A gap alone calls for comparison. An explicit edit always invalidates Home.
        var home: Bool {
            !keys.isDisjoint(with: [.uiDisabledLibraryIds, .catalogMetadataLanguage, .catalogMetadataLanguageOverrides,
                                    .homeHideWatchedItems, .uiNextUpMode, .uiNextUpNewReleasesFirst])
        }
        var overlays: Bool { contains(.uiCardOverlays) || contains(.uiCardOverlaysEnabled) }
        var theme: Bool { contains(.uiThemeMusicEnabled) || contains(.uiThemeMusicLoop) }
        var spoilers: Bool { contains(.catalogHideUnwatchedEpisodeImages) || contains(.catalogHideUnwatchedEpisodeOverviews) }
        var seek: Bool { contains(.playerVideoSkipForwardSeconds) || contains(.playerVideoSkipBackSeconds)
            || contains(.playerAudiobookSkipForwardSeconds) || contains(.playerAudiobookSkipBackSeconds) }
        var player: Bool { all || keys.contains { $0.rawValue.hasPrefix("playback.") || $0.rawValue.hasPrefix("player.") } }
    }

    private func apply(_ changes: Changes, stamp: UInt64, checkAccess: Bool) async {
        guard let owner, AccountLocalData.permitsWrite(owner), owner == HTTPRequestIdentity.activeProfile(),
              TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
        // Explicit edits invalidate immediately, even if the next read fails.
        // A gap alone is only a reason to compare fresh language values.
        if changes.keys.contains(.catalogMetadataLanguageOverrides) {
            overrides = nil
            invalidateMetadata()
        }
        if changes.home { PersonalStateSync.invalidateDerivedLists() }
        await withTaskGroup(of: Void.self) { group in
            func schedule(_ enabled: Bool, _ work: @escaping @MainActor @Sendable () async -> Void) {
                guard enabled else { return }
                group.addTask { @MainActor in
                    guard !Task.isCancelled, self.generation == stamp, self.owner == owner else { return }
                    await work()
                }
            }
            schedule(changes.all || changes.rewatch) {
                await self.refreshRewatch(stamp: stamp, explicit: changes.rewatch)
            }
            schedule(changes.libraries) { _ = try? await StartupContentPrefetcher.fetchUserLibraries(reusingRecent: false) }
            schedule(changes.contains(.catalogMetadataLanguageOverrides)) {
                await self.refreshOverrides(stamp: stamp)
            }
            schedule(changes.profile || checkAccess) {
                await self.refreshProfile(stamp: stamp)
                #if os(iOS)
                // A forced profile read clears freshProfile until it finishes.
                if checkAccess, !Task.isCancelled, self.generation == stamp, self.owner == owner {
                    await self.refreshMetadataAccess()
                }
                #endif
            }
            schedule(changes.player) { await PlayerSettings.shared.refreshFromServer() }
            schedule(changes.overlays) { await OverlayPrefsStore.shared.refresh() }
            schedule(changes.spoilers) { await EpisodeSpoilerPreferences.shared.refresh() }
            schedule(changes.seek) { await SeekIntervalPreferences.shared.refresh() }
            schedule(changes.theme) { await ThemeMusicPreferences.shared.refresh() }
            schedule(changes.contains(.uiTitleArt)) { await TitleArtPreferences.shared.refresh() }
            schedule(changes.contains(.uiAppLanguage)) { await AppLanguagePreferences.shared.refresh() }
            schedule(changes.contains(.uiCardPresentation)) { await UICustomizationPreferences.shared.refresh(force: true) }
            schedule(changes.contains(.catalogShowAdvisoryAge)) { await AdvisoryAgePreferenceStore.shared.refresh() }
            schedule(checkAccess) { await LiveTVFeatureStore.shared.refresh() }
            schedule(checkAccess) {
                async let requests: Void = RequestsFeatureStore.shared.ensureAccess(force: true)
                async let shuffle: Void = ShuffleFeatureStore.shared.refresh()
                async let ai: Void = AICapabilities.shared.refresh()
                async let subtitles: Void = SubtitleProvidersStore.shared.refresh()
                _ = await (requests, shuffle, ai, subtitles)
            }
            #if !os(tvOS)
            schedule(checkAccess) { await DownloadManager.shared.refreshCapability() }
            #endif
        }
        // The server sends no event for one capability document; a change of
        // the account's access is the one that can change this one.
        if checkAccess { Task { await DirectConnections.shared.refresh(reason: "access_changed") } }
    }

    /// A rewatch edit affects series targets and Next Up, not every saved
    /// browse page. Memory pressure and account changes never advance this revision.
    func rewatchChanged(_ enabled: Bool?, since writeStarted: UInt64? = nil) {
        rewatchRead &+= 1
        // Skip a matching echo only if it already refreshed this write.
        // A previously observed value alone says nothing about cached pages.
        if let writeStarted, writeStarted != playTargetRevision, let enabled, enabled == rewatchEnabled { return }
        rewatchEnabled = enabled
        ResponseCache.shared.removeAll(withPrefix: "item:")
        #if os(tvOS)
        ItemDetailCache.shared.clearAll()
        #endif
        playTargetRevision &+= 1
        StartupContentPrefetcher.invalidateAllLibrarySectionsInFlight()
        ResponseCache.shared.removeAll(withPrefix: "library:")
        HomeSectionsEditorModel.refreshScope(.home)
    }

    /// A settings event names the key but not the value. Compare with the
    /// confirmed local write to avoid refreshing twice for our own echo.
    private func refreshRewatch(stamp: UInt64, explicit: Bool = false, baseline: Bool = false) async {
        guard let owner, generation == stamp else { return }
        rewatchRead &+= 1
        let read = rewatchRead
        let fresh: Bool?
        if explicit {
            // The scoped event itself names the key.
            fresh = try? await SiloAPI.shared.apiV2Client.nextUpRewatch(identity: owner)
        } else {
            guard case .available(let capabilities) = await SiloAPI.shared.getContractCapabilities(requestIdentity: owner),
                  read == rewatchRead, generation == stamp else { return }
            fresh = try? await SiloAPI.shared.nextUpRewatch(capabilities: capabilities, identity: owner)
        }
        guard !Task.isCancelled, generation == stamp, read == rewatchRead,
              self.owner == owner, owner == HTTPRequestIdentity.activeProfile() else { return }
        guard let fresh else {
            if explicit { rewatchChanged(nil) }
            return
        }
        if baseline && rewatchEnabled == nil {
            rewatchEnabled = fresh
        } else if rewatchEnabled != fresh {
            rewatchChanged(fresh)
        }
    }

    private func invalidateMetadata() {
        ResponseCache.shared.invalidateAllItemMetadata()
        CardDescriptionTranslation.shared.reset()
        #if os(tvOS)
        ItemDetailCache.shared.clearAll()
        #endif
    }

    /// A missed settings event can affect language exceptions independently
    /// of the profile's primary language. Ignore older replies and keep the
    /// last known map through transient failures.
    private func refreshOverrides(stamp: UInt64) async {
        guard let owner, stamp == generation else { return }
        overrideRevision &+= 1
        let revision = overrideRevision
        let key = SettingKey.catalogMetadataLanguageOverrides
        guard let response = try? await SiloAPI.shared.getEffectiveValues(keys: [key], requestIdentity: owner),
              !Task.isCancelled, stamp == generation, revision == overrideRevision,
              owner == HTTPRequestIdentity.activeProfile(),
              let fresh = response.value(for: key)?.value.objectValue else { return }
        let changed = overrides.map { $0 != fresh } ?? false
        overrides = fresh
        if changed {
            invalidateMetadata()
            PersonalStateSync.invalidateDerivedLists()
        }
    }

    func refreshProfile(stamp: UInt64, foreground: StartupContentPrefetcher.ForegroundProfiles? = nil) async {
        guard stamp == generation, owner != nil, !switchingAccounts else { return }
        let previous = CurrentProfileStore.shared.profile
        await ProfilePrefsStore.shared.refresh(force: true, foreground: foreground)
        guard stamp == generation, !Task.isCancelled,
              let current = CurrentProfileStore.shared.profile,
              previous?.preferredMetadataLanguage != current.preferredMetadataLanguage else { return }
        invalidateMetadata()
        PersonalStateSync.invalidateDerivedLists()
    }

    private func refreshSessionProfile(phase: String, stamp: UInt64) async {
        guard phase == "foreground_refresh" || phase == "reconnect" else {
            async let baseline: Void = refreshOverrides(stamp: stamp)
            async let rewatch: Void = refreshRewatch(stamp: stamp, baseline: true)
            await CurrentProfileStore.shared.refresh()
            _ = await (baseline, rewatch)
            return
        }
        // iOS and tvOS start the warm-return profile read alongside diagnostics.
        #if os(iOS) || os(tvOS)
        let readProfile = phase != "foreground_refresh"
        #else
        let readProfile = true
        #endif
        async let profile: Void = readProfile ? refreshProfile(stamp: stamp) : ()
        async let exceptions: Void = refreshOverrides(stamp: stamp)
        async let rewatch: Void = refreshRewatch(stamp: stamp)
        _ = await PlayerSettings.shared.refreshFromServerIfStale()
        _ = await (profile, exceptions, rewatch)
    }

    private func refreshStores(overlayPhase: String) async {
        async let overlay: Void = hydrateOverlayPrefs(phase: overlayPhase)
        async let ai: Void = AICapabilities.shared.refresh()
        async let imageSize: Void = ImageSizeCapability.shared.refresh()
        async let liveTV: Void = LiveTVFeatureStore.shared.refresh()
        async let requests: Void = RequestsFeatureStore.shared.ensureAccess(force: true)
        async let shuffle: Void = ShuffleFeatureStore.shared.refresh()
        async let ratingSources: Void = RatingSourcesStore.shared.refresh()
        async let subtitles: Void = SubtitleProvidersStore.shared.refresh()
        async let sectionItemLimit: Void = SectionItemLimitSupport.shared.refresh()
        async let profile: Void = refreshSessionProfile(phase: overlayPhase, stamp: generation)
        async let customization: Void = UICustomizationPreferences.shared.refresh()
        async let seek: Void = SeekIntervalPreferences.shared.refresh()
        async let titleArt: Void = TitleArtPreferences.shared.refresh()
        async let spoilers: Void = EpisodeSpoilerPreferences.shared.refresh()
        async let themeMusic: Void = ThemeMusicPreferences.shared.refresh()
        async let appLanguage: Void = AppLanguagePreferences.shared.refresh()
        // The Direct connections capability is read at the moments the server
        // contract names: after a profile is selected and on foregrounding.
        // Nothing in this refresh waits on it.
        Task { await DirectConnections.shared.refresh(reason: overlayPhase) }
        _ = await (overlay, ai, imageSize, requests, liveTV, shuffle, ratingSources, subtitles, sectionItemLimit,
                   profile, customization, seek, titleArt, spoilers, themeMusic, appLanguage)
        #if os(iOS)
        if !Task.isCancelled { await refreshMetadataAccess() }
        #endif
    }

    @MainActor
    private func hydrateOverlayPrefs(phase: String) async {
        #if os(iOS) || os(tvOS)
        let mark = LaunchTimeline.mark()
        guard await OverlayPrefsStore.shared.hydrateIfNeeded() else { return }
        LaunchTimeline.recordRefreshOutcome(
            phase: phase,
            since: mark,
            failureReason: OverlayPrefsStore.shared.lastError == nil ? nil : "overlay_prefs_unavailable"
        )
        #else
        await OverlayPrefsStore.shared.hydrateIfNeeded()
        #endif
    }

}

/// The main window and Mac Settings can be visible independently.
struct ConfigurationVisibility: ViewModifier {
    let authenticated: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var id = UUID()

    // Inactive can be a transient interruption or an app-switcher peek.
    // Keep a registered window, but only register a new one once active.
    static func visibility(authenticated: Bool, scenePhase: ScenePhase) -> Bool? {
        guard authenticated, scenePhase != .background else { return false }
        return scenePhase == .active ? true : nil
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: Self.visibility(authenticated: authenticated, scenePhase: scenePhase), initial: true) { _, current in
                if let current { SessionConfiguration.shared.setVisible(current, id: id) }
            }
            .onDisappear { SessionConfiguration.shared.setVisible(false, id: id) }
    }
}
