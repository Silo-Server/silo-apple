import Foundation

/// State container for the Apple settings screens.
///
/// Two scopes meet here. Playback choices that belong to *this device* (quality,
/// skip behaviour, sync offsets) go through ``PlayerSettings`` at
/// `profile_device`. The subtitle-language / behavior / forced trio and the
/// metadata language are the *profile's* choices and go through
/// ``ProfileSettingsWriter`` at `profile` — the same keys, scope and wire
/// values the web and Android clients use, so an edit made on any of them reads
/// back the same on the others.
@Observable
final class SettingsViewModel {
    var userInfo: UserInfo?
    /// The server lists the titles the profile marked Not interested.
    private(set) var offersNotInterested = false
    var activeProfile: UserProfile?

    /// Active server URL. Reads through the registry so a server switch
    /// reflects here without a reload.
    var serverUrl: String { ServerRegistry.shared.activeServerUrl }

    /// Friendly label for the active server, shown in the Settings
    /// `Server` row. User override → server-advertised name → URL.
    var serverDisplayName: String {
        #if os(tvOS)
        ServerRegistry.shared.activeServer?.displayName ?? ""
        #else
        ServerRegistry.shared.activeServer?.displayName ?? AppLanguage.string(.settingsActiveServerNotConfigured)
        #endif
    }

    // Playback preferences (server-backed for this device/profile). Each one
    // reads and writes ``PlayerSettings`` directly. It is observable, so the
    // screens follow a reset, a refresh or an in-player change without a copy.

    /// A summary of the quality pair, for the Playback row on the overview.
    var preferredQualityLabel: LocalizedStringResource { PlayerSettings.shared.preferredQualityLabel }

    /// The Resolution picker's value.
    var qualityResolutionLabel: LocalizedStringResource {
        SiloQualityPresets.resolutionLabel(PlayerSettings.shared.preferredQualityResolution)
    }

    /// The Maximum Bitrate picker's value.
    var maxBitrateLabel: LocalizedStringResource {
        SiloQualityPresets.bitrateLabel(PlayerSettings.shared.maxBitrateKbps)
    }

    /// The Maximum Bitrate picker's caps, including a stored cap no choice
    /// covers so it stays visible and selected.
    var maxBitrateChoicesKbps: [Int] {
        SiloQualityPresets.bitrateChoices(including: PlayerSettings.shared.maxBitrateKbps)
    }

    /// What the two quality pickers mean for playback.
    var qualityFooterText: String {
        let resolution = PlayerSettings.shared.preferredQualityResolution
        var text = AppLanguage.string(
            resolution == SiloQualityPresets.resolutionAuto
                ? .settingsQualityFooterOriginal
                : .settingsQualityFooterUpTo(AppLanguage.string(SiloQualityPresets.resolutionLabel(resolution)))
        )
        if PlayerSettings.shared.maxBitrateKbps != nil {
            text += " " + AppLanguage.string(.settingsQualityFooterBitrate)
        }
        return text
    }

    /// The selected cellular preset's id, or nil for a stored pair no preset
    /// covers; the picker then lists ``cellularQualityLabel`` on its own.
    var cellularQualityPresetId: String? { PlayerSettings.shared.currentCellularQualityPreset?.id }
    var cellularQualityLabel: LocalizedStringResource { PlayerSettings.shared.cellularQualityLabel }
    static let cellularQualityFooterText: LocalizedStringResource = .settingsQualityCellularFooter

    var bufferingQualityMode: BufferingQualityMode {
        get { PlayerSettings.shared.bufferingQualityMode }
        set { PlayerSettings.shared.setBufferingQualityMode(newValue) }
    }

    /// Hidden where the server's settings don't define
    /// `playback.buffering_quality_mode`; the player then plays `always`.
    var showsBufferingQualityMode: Bool { !PlayerSettings.shared.serverLacksBufferingQualityMode }

    /// The manifest's label for `playback.buffering_quality_mode`.
    static let bufferingQualityTitle: LocalizedStringResource = .settingsBufferingQualityTitle

    /// Where live channels play and the server has the setting.
    @MainActor
    var showsLiveBuffer: Bool {
        #if os(macOS)
        false
        #else
        LiveTVFeatureStore.shared.bufferDefaultSeconds != nil
        #endif
    }

    @MainActor
    var liveBufferLabel: LocalizedStringResource {
        usesProfileSetting(.liveBuffer) && !playerSettings.liveBufferFollowsProfile
            ? liveBufferInheritedLabel : Self.liveBufferLabel(playerSettings.liveBufferSeconds)
    }

    /// The choice that removes this device's value. It names the server's
    /// default only while that applies: the server does not say what is stored
    /// beneath a value of this device's own, and the profile can have one.
    @MainActor
    var liveBufferInheritedLabel: LocalizedStringResource {
        guard usesProfileSetting(.liveBuffer), !playerSettings.liveBufferFollowsProfile else {
            return Self.useProfileSettingLabel
        }
        let seconds = LiveTVFeatureStore.shared.bufferDefaultSeconds ?? 0
        return .settingsLiveBufferServerDefault(AppLanguage.string(Self.liveBufferLabel(seconds)))
    }

    /// A number another client stored stays on the list while it applies.
    var liveBufferChoices: [Int] {
        Set([0, 5, 10] + (usesProfileSetting(.liveBuffer) ? [] : [PlayerSettings.shared.liveBufferSeconds])).sorted()
    }

    static func liveBufferLabel(_ seconds: Int) -> LocalizedStringResource {
        seconds == 0 ? .settingsLiveBufferAutomatic : .settingsLiveBufferExtra(seconds)
    }

    var preferredAudioLanguage: String {
        get { PlayerSettings.shared.audioLanguage }
        set { PlayerSettings.shared.setAudioLanguage(newValue) }
    }

    var autoPlayNext: Bool {
        get { PlayerSettings.shared.autoPlayNextEpisode }
        set { PlayerSettings.shared.setAutoPlayNextEpisode(newValue) }
    }

    /// Curated thresholds (`Off`, `2–5 episodes`), plus any stored off-list value
    /// in `0...20` so values authored on another client stay lossless.
    static func stillWatchingChoices(including current: Int) -> [(id: String, label: LocalizedStringResource)] {
        var values = [0, 2, 3, 4, 5]
        if PlayerSettings.stillWatchingThresholdRange.contains(current), !values.contains(current) {
            values.append(current)
            values.sort()
        }
        return values.map { (String($0), stillWatchingLabel($0)) }
    }

    /// The threshold as a picker tag.
    var stillWatchingSelection: String {
        get { String(stillWatchingThreshold) }
        set { if let threshold = Int(newValue) { stillWatchingThreshold = threshold } }
    }

    static func stillWatchingLabel(_ count: Int) -> LocalizedStringResource {
        count == 0 ? .settingsOff : .detailEpisodeCount(count: count, LocaleFormat.integer(count))
    }

    /// Local: the streak it limits exists only on this device.
    var stillWatchingThreshold: Int {
        get { PlayerSettings.shared.stillWatchingThreshold }
        set { PlayerSettings.shared.setStillWatchingThreshold(newValue) }
    }

    var nextUpPromptSeconds: Int {
        get { PlayerSettings.shared.nextUpPromptSeconds }
        set { PlayerSettings.shared.setNextUpPromptSeconds(newValue) }
    }

    /// Show Next Up offers Off first, where the server stores it.
    var offersNextUpOff: Bool { PlayerSettings.shared.offersNextUpOff }

    /// The Show Next Up choice: ``offTag`` for Off, otherwise the seconds.
    var nextUpChoiceTag: String {
        let settings = PlayerSettings.shared
        return settings.showsNextUp ? String(settings.nextUpPromptSeconds) : Self.offTag
    }

    var introSkipMode: IntroSkipMode {
        get { PlayerSettings.shared.introSkipMode }
        set { PlayerSettings.shared.setIntroSkipMode(newValue) }
    }

    var skipRecaps: Bool {
        get { PlayerSettings.shared.autoSkipRecap }
        set { PlayerSettings.shared.setAutoSkipRecap(newValue) }
    }

    var showsChannelLogos: Bool {
        get { playerSettings.showsChannelLogos }
        set { playerSettings.setShowsChannelLogos(newValue) }
    }

    /// The picker tag: the percentage, 0 for Off.
    var channelLogoHDRBrightnessTag: String {
        get { String(playerSettings.channelLogoHDRBrightness) }
        set {
            guard let percent = Int(newValue) else { return }
            playerSettings.channelLogoHDRBrightness = percent
        }
    }

    static func channelLogoHDRBrightnessLabel(_ percent: Int) -> LocalizedStringResource {
        percent == 0 ? .settingsOff : .verbatim(LocaleFormat.percent(percent))
    }

    var skipCredits: Bool {
        get { PlayerSettings.shared.autoSkipCredits }
        set { PlayerSettings.shared.setAutoSkipCredits(newValue) }
    }

    var availableNextEpisodeModes: [NextEpisodeMode] {
        PlayerSettings.shared.availableNextEpisodeModes
    }

    var nextEpisodeMode: NextEpisodeMode {
        get { PlayerSettings.shared.nextEpisodeMode }
        set { PlayerSettings.shared.setNextEpisodeMode(newValue) }
    }

    var hasNextEpisodeDeviceOverride: Bool {
        PlayerSettings.shared.hasNextEpisodeDeviceOverride
    }

    var hasPlaybackDeviceOverrides: Bool {
        PlayerSettings.shared.hasPlaybackDeviceOverrides
    }

    /// The player settings the HDR rows edit. Injectable so a test can drive
    /// the screen's bindings against an isolated instance.
    let playerSettings: PlayerSettings

    @MainActor
    init(playerSettings: PlayerSettings = .shared, prefs: ProfilePrefsEditor = ProfilePrefsEditor()) {
        self.playerSettings = playerSettings
        self.prefs = prefs
        showCachedAccount()
    }

    var hdrEnabled: Bool {
        get { playerSettings.hdrEnabled }
        set { playerSettings.setHDREnabled(newValue) }
    }

    /// What turning HDR off does, stated as narrowly as it is true. The
    /// setting only changes what this device tells the server its screen can
    /// show: a video the server converts is then sent as SDR, but an original
    /// file the player opens itself still plays in its own dynamic range, and
    /// on Apple TV the pinned engine still switches the TV to HDR for it when
    /// Match Content is on (it reads the system flag, not this setting).
    /// Dolby Vision is never offered to the server while HDR is off.
    static var hdrFooterText: String {
        #if os(tvOS)
        let original = AppLanguage.string(.settingsPlaybackHdrFooterOriginalAppleTv)
        #else
        let original = AppLanguage.string(.settingsPlaybackHdrFooterOriginal)
        #endif
        return AppLanguage.string(.settingsPlaybackHdrFooter) + " " + original
    }

    /// Dolby Vision is only offered while HDR is on, so its row reads Off and
    /// cannot be changed while HDR is off. The stored choice is kept.
    var dolbyVisionEnabled: Bool {
        get { playerSettings.hdrEnabled && playerSettings.dolbyVisionEnabled }
        set { playerSettings.setDolbyVisionEnabled(newValue) }
    }

    /// Local — it describes this device's audio sink, not the profile.
    var losslessAudioEnabled: Bool {
        get { PlayerSettings.shared.losslessAudioEnabled }
        set { PlayerSettings.shared.setLosslessAudioEnabled(newValue) }
    }

    #if !os(tvOS)
    /// Local — it is a habit of this device, not of the profile.
    var backgroundPlaybackEnabled: Bool {
        get { PlayerSettings.shared.backgroundPlaybackEnabled }
        set { PlayerSettings.shared.setBackgroundPlaybackEnabled(newValue) }
    }
    #endif

    /// Local — it spends this device's temporary storage, not the profile's.
    var bufferAhead: BufferAheadMode {
        get { PlayerSettings.shared.bufferAhead }
        set { PlayerSettings.shared.setBufferAhead(newValue) }
    }

    /// Local — it describes this device's GPU, not the profile.
    var deinterlaceMode: DeinterlacePreference {
        get { PlayerSettings.shared.deinterlaceMode }
        set { PlayerSettings.shared.setDeinterlaceMode(newValue) }
    }

    /// Local, for the same reason as ``deinterlaceMode``.
    var deinterlaceFieldRate: DeinterlaceFieldRatePreference {
        get { PlayerSettings.shared.deinterlaceFieldRate }
        set { PlayerSettings.shared.setDeinterlaceFieldRate(newValue) }
    }

    /// Local — what this device plays into is a fact about its room.
    var trueHDAtmosEnabled: Bool {
        get { PlayerSettings.shared.trueHDAtmosEnabled }
        set { PlayerSettings.shared.setTrueHDAtmosEnabled(newValue) }
    }

    // Subtitle styling (local — applies to renderer overrides, not the
    // language/behavior selection that lives server-side). Changed through
    // the subtitle setters below.
    var subtitleAppearance: SubtitleAppearance { PlayerSettings.shared.subtitleAppearance }
    var subtitleMatchesSystemAppearance: Bool {
        PlayerSettings.shared.subtitleMatchesSystemAppearance
    }

    /// What the player will actually render with: system captions, the
    /// device override, or the inherited server appearance.
    var effectiveSubtitleAppearance: SubtitleAppearance {
        PlayerSettings.shared.effectiveSubtitleAppearance
    }

    /// False only when the server is known to predate subtitle text opacity.
    var offersSubtitleTextOpacity: Bool {
        PlayerSettings.shared.offersSubtitleTextOpacity
    }

    var subtitleBrightness: SubtitleBrightness { PlayerSettings.shared.subtitleBrightness }
    var subtitleUsesDeviceOverride: Bool {
        PlayerSettings.shared.subtitleUsesDeviceOverride
    }

    func effectiveSubtitleBrightness(for range: SubtitleDynamicRange) -> Int {
        PlayerSettings.shared.effectiveSubtitleBrightness(for: range)
    }

    /// False only when the server is known to predate manifest revision 32.
    var offersSubtitleBrightness: Bool {
        PlayerSettings.shared.offersSubtitleBrightness
    }

    /// Profile-scoped preferences written through the canonical settings API.
    let prefs: ProfilePrefsEditor

    var audioLanguageOptions: [PlaybackLanguageOption] {
        PlaybackLanguageOption.options(
            for: .playbackAudioLanguage,
            currentValue: preferredAudioLanguage,
            runtimeValues: PlayerSettings.shared.audioLanguageSuggestions
        )
    }

    /// Asks for a subtitle language while none applies. Off needs none, and Use
    /// Device Settings picks its own languages.
    var subtitleLanguageNote: LocalizedStringResource? {
        guard prefs.lacksSubtitleLanguage, prefs.subtitleMode != SubtitleMode.off.rawValue,
              !subtitleMatchesSystemAppearance else { return nil }
        return .settingsSubtitlesChooseLanguageNote
    }

    var subtitleLanguageOptions: [PlaybackLanguageOption] {
        PlaybackLanguageOption.options(
            for: .playbackSubtitleLanguage,
            currentValue: prefs.subtitleLanguage,
            runtimeValues: prefs.subtitleLanguageSuggestions
        )
    }

    var subtitleFallbackLanguageOptions: [PlaybackLanguageOption] {
        PlaybackLanguageOption.options(
            for: .playbackSubtitleFallbackLanguage,
            currentValue: prefs.subtitleFallbackLanguage,
            runtimeValues: prefs.subtitleFallbackLanguageSuggestions
        )
    }

    var metadataLanguageOptions: [PlaybackLanguageOption] {
        PlaybackLanguageOption.options(
            for: .catalogMetadataLanguage,
            currentValue: prefs.preferredMetadataLanguage,
            runtimeValues: prefs.metadataLanguageSuggestions
        )
    }

    #if os(tvOS)
    var isAdmin: Bool { userInfo?.isAdmin == true }

    var displayName: String {
        if let profileName = activeProfile?.name, !profileName.isEmpty {
            return profileName
        }
        return userInfo?.username ?? "Silo"
    }

    var accountSubtitle: String {
        if isAdmin { return AppLanguage.string(.settingsAccountAdministrator) }
        if let username = userInfo?.username, !username.isEmpty {
            return username
        }
        return AppLanguage.string(.settingsAccountSignedIn)
    }

    var profileAvatar: String? {
        activeProfile?.avatarEmoji
    }

    /// Server-resolved avatar image URL, preferred over ``profileAvatar``.
    var profileAvatarImageUrl: String? {
        activeProfile?.avatarImageUrl
    }
    #else
    /// Account card title. Tapping the card switches profiles, so with no
    /// name to show it says that instead.
    var displayName: String {
        if let name = activeProfile?.name, !name.isEmpty {
            return name
        }
        if let username = userInfo?.username, !username.isEmpty {
            return username
        }
        return AppLanguage.string(.settingsProfile)
    }

    /// Account card subtitle: the username when the title is not already
    /// showing it, and the server.
    var accountSubtitleLine: String {
        let server = accountServerName
        let username = userInfo?.username
        switch (username, server) {
        case let (user?, server?) where !user.isEmpty && user != displayName:
            return "\(user) · \(server)"
        case let (_, server?):
            return server
        case let (user?, _) where !user.isEmpty && user != displayName:
            return user
        default:
            return AppLanguage.string(.settingsAccountTapToSwitch)
        }
    }

    /// The server's name, as on the other screens. Without one, its host: the
    /// full address `serverDisplayName` falls back to is too long for the card.
    private var accountServerName: String? {
        if let name = ServerRegistry.shared.activeServer?.fetchedName, !name.isEmpty { return name }
        guard let host = URL(string: serverUrl)?.host else {
            return serverUrl.isEmpty ? nil : serverUrl
        }
        return host
    }

    /// The Subtitles row's value: the profile's subtitle language.
    var subtitleLanguageName: String {
        let tag = prefs.subtitleLanguage
        if tag == PlaybackPrefSentinel.none || tag.isEmpty {
            return AppLanguage.string(.settingsManifestPlaybackSubtitleLanguageUnsetLabel)
        }
        return PlaybackLanguageOption.label(forCode: tag)
    }
    #endif

    /// The app version, with the build number when it adds anything.
    static let versionString: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        guard let build = info?["CFBundleVersion"] as? String,
              !build.isEmpty,
              build != version else {
            return version
        }
        return "\(version) (\(build))"
    }()

    /// Main-actor isolated: it publishes into observable state the settings
    /// views are already rendering, and seeds the profile editor, which is
    /// itself main-actor bound.
    @MainActor
    func loadSettings() async {
        let accountKey = Self.accountCacheKey
        loadGeneration &+= 1
        let generation = loadGeneration
        prefs.bindProfile(id: AuthService.shared.profileId)
        showCachedAccount()

        // Independent reads, so none waits behind another.
        async let deviceSettings = PlayerSettings.shared.refreshFromServer()
        async let user: UserInfo? = try? SiloAPI.shared.currentUser()
        async let profiles: [UserProfile]? = try? AuthService.shared.getProfiles()
        let (_, loadedUser, loadedProfiles) = await (deviceSettings, user, profiles)

        // A newer load, a server or profile switch, or leaving the screen
        // while the reads ran made them stale. A cancelled read can still
        // return a value, so cancellation is checked as well.
        guard !Task.isCancelled, generation == loadGeneration,
              accountKey == Self.accountCacheKey else { return }

        // A failed read keeps the account the card is already showing.
        if let loadedUser {
            userInfo = loadedUser
            if let accountKey {
                Self.lastUserInfo = (accountKey, loadedUser)
            }
        }

        // The fresh profile carries edits made since the session loaded it.
        // The store keeps its avatar URL while the avatar is unchanged, so the
        // card and the top bar do not download the same image again.
        let activeProfileId = AuthService.shared.profileId
        let store = CurrentProfileStore.shared
        if let fresh = loadedProfiles?.first(where: { $0.id == activeProfileId }) {
            store.adopt(fresh)
        }
        activeProfile = store.profile?.id == activeProfileId ? store.profile : nil

        // Paint the profile's own values first, then let the batched effective
        // read replace them: it is the only source that accounts for a library,
        // series or device override winning over the profile row.
        prefs.bindProfile(id: activeProfileId)
        prefs.seed(from: activeProfile)
        await prefs.load()
    }

    /// Asks until the server says yes. Kept out of `loadSettings()`, which
    /// Diagnostics waits for. General asks too, since opening it on iPhone
    /// cancels the overview's read.
    @MainActor
    func loadNotInterestedOffer() async {
        guard !offersNotInterested, let offered = try? await SiloAPI.shared.offersNotInterested() else { return }
        offersNotInterested = offered
    }

    // MARK: Account card

    /// The account details the last Settings visit read, so the next visit
    /// draws the card at once instead of after `/api/v2/account/me` answers.
    /// Keyed by server and profile so it never shows under another sign-in.
    @MainActor private static var lastUserInfo: (key: String, user: UserInfo)?

    /// Bumped by every `loadSettings()` so an older load that finishes last
    /// does not publish over a newer one.
    @ObservationIgnored private var loadGeneration: UInt64 = 0

    @MainActor private static var accountCacheKey: String? {
        guard let profileId = AuthService.shared.profileId else { return nil }
        return "\(ServerRegistry.shared.activeServerUrl)|\(profileId)"
    }

    /// Fill the account card from what this session already loaded, so it
    /// does not open empty and fill in a moment later.
    @MainActor
    private func showCachedAccount() {
        let profileId = AuthService.shared.profileId
        if activeProfile == nil, let cached = CurrentProfileStore.shared.profile, cached.id == profileId {
            activeProfile = cached
        }
        if userInfo == nil, let key = Self.accountCacheKey, let last = Self.lastUserInfo, last.key == key {
            userInfo = last.user
        }
    }

    /// Apply a shared preset to the cellular pair.
    func setCellularQualityPreset(_ presetId: String) {
        guard let preset = SiloQualityPresets.preset(id: presetId) else { return }
        PlayerSettings.shared.setCellularQualityPreset(preset)
    }

    // MARK: Held and refused playback changes

    /// A device playback change ran out of automatic retries and is held on
    /// this device.
    var hasHeldPlaybackChanges: Bool { !PlayerSettings.shared.heldDeviceSettingKeys.isEmpty }

    /// The server definitively refused a device playback change.
    var playbackChangeWasRejected: Bool { PlayerSettings.shared.rejectedDeviceSettingChange }

    static let rejectedPlaybackChangeMessage: LocalizedStringResource = .settingsPlaybackRejectedChange

    /// The held keys a "Discard Held Change" could not discard because the
    /// server was unreachable. The footer says so only while exactly these
    /// keys are still held.
    private var undiscardedHeldPlaybackKeys: [SettingKey]?

    /// The footer for the held playback change rows.
    var heldPlaybackChangesMessage: String {
        let held = PlayerSettings.shared.heldDeviceSettingKeys
        guard !held.isEmpty, undiscardedHeldPlaybackKeys == held else {
            return HeldSettingChange.message
        }
        return HeldSettingChange.discardNeedsServerMessage
    }

    @MainActor
    func retryHeldPlaybackChanges() async {
        undiscardedHeldPlaybackKeys = nil
        await PlayerSettings.shared.retryHeldDeviceSettingChanges()
    }

    @MainActor
    func discardHeldPlaybackChanges() async {
        let held = PlayerSettings.shared.heldDeviceSettingKeys
        let discarded = await PlayerSettings.shared.discardHeldDeviceSettingChanges()
        undiscardedHeldPlaybackKeys = discarded ? nil : held
    }

    /// Clears the notice and repaints what the server holds.
    @MainActor
    func acknowledgeRejectedPlaybackChange() async {
        PlayerSettings.shared.dismissDeviceSettingRejection()
        await PlayerSettings.shared.refreshFromServer()
    }

    @MainActor
    func resetPlaybackDeviceSettings() async {
        await PlayerSettings.shared.resetPlaybackDeviceOverrides()
    }

    // MARK: Learned connection limit

    /// The limit the server learned for this device on its current
    /// connection, shown under the buffering row with a Reset action. Nil
    /// hides the row: a server without `buffering_quality_v1`, no limit, or a
    /// failed read.
    private(set) var learnedConnectionLimit: APIv2PlaybackConnection.LearnedLimit?

    /// Set when Reset failed, until the next Reset or load.
    private(set) var learnedLimitResetError: LocalizedStringResource?
    @ObservationIgnored private var connectionReadGeneration: UInt64 = 0

    static let learnedLimitResetFailedMessage: LocalizedStringResource = .settingsLearnedLimitResetFailed

    /// Nil in `never`, whose starts ignore the limit.
    var learnedConnectionLimitText: String? {
        guard bufferingQualityMode != .never else { return nil }
        return learnedConnectionLimit.map { Self.learnedLimitText($0) }
    }

    /// "Limited to 44 Mbps after buffering on Oct 17": the rate as Settings
    /// shows rates, and the date of the most recent lowering, as month and
    /// day in the viewer's locale.
    static func learnedLimitText(
        _ limit: APIv2PlaybackConnection.LearnedLimit,
        locale: Locale = AppLanguage.displayedLocale,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day().locale(locale)
        style.timeZone = timeZone
        return AppLanguage.string(.settingsLearnedLimit(connectionRateText(kbps: limit.kbps), limit.observedAt.formatted(style)))
    }

    /// Reads `GET /api/v2/playback/connection` for the learned-limit row and,
    /// with `connection_speed_v1`, the Connection group.
    @MainActor
    func loadPlaybackConnection() async {
        clearStaleDirectRetry(for: BandwidthProbeScheduler.shared.connectionRevision)
        learnedLimitResetError = nil
        // Only the latest read publishes: a cancelled one, or one a newer
        // read overtook, changes nothing.
        connectionReadGeneration &+= 1
        let generation = connectionReadGeneration
        func isLatest() -> Bool { generation == connectionReadGeneration && !Task.isCancelled }
        // Fresh, so a feature the server adds or withdraws while the app runs
        // shows or hides its rows on the next visit.
        let capability = try? await PlaybackV3CapabilityGate.shared.requireNeutralProtocolV3(fresh: true)
        guard isLatest() else { return }
        let showsLearnedLimit = capability?.bufferingQuality ?? false
        showsConnectionGroup = capability?.connectionSpeed ?? false
        let auth = showsLearnedLimit || showsConnectionGroup
            ? await TokenStore.shared.captureOrdinaryRequestAuth()
            : nil
        // A plan summary on its way can change what the server answers.
        if auth != nil { await PlanSummaryJournal.shared.waitForSends() }
        let connection: APIv2PlaybackConnection? = if let auth {
            try? await SiloAPI.shared.apiV2Client.playbackConnection(auth: auth)
        } else {
            nil
        }
        guard isLatest() else { return }
        guard let connection else {
            learnedConnectionLimit = nil
            connectionProbe = nil
            connectionSample = nil
            autoBudgetKbps = nil
            return
        }
        learnedConnectionLimit = showsLearnedLimit ? connection.learnedLimit : nil
        connectionProbe = showsConnectionGroup ? connection.probe : nil
        connectionSample = showsConnectionGroup ? connection.playbackSample : nil
        autoBudgetKbps = showsConnectionGroup ? connection.autoBudgetKbps : nil
    }

    @MainActor
    func resetLearnedConnectionLimit() async {
        learnedLimitResetError = nil
        do {
            guard let auth = await TokenStore.shared.captureOrdinaryRequestAuth() else {
                throw HTTPError.requestIdentityChanged
            }
            try await SiloAPI.shared.apiV2Client.resetPlaybackLearnedLimit(auth: auth)
            learnedConnectionLimit = nil
            // The server's Auto budget counted the limit. Not awaited, so the
            // caller can move focus off the Reset row before it can vanish.
            if showsConnectionGroup { Task { await loadPlaybackConnection() } }
        } catch {
            learnedLimitResetError = Self.learnedLimitResetFailedMessage
        }
    }

    // MARK: Direct connections

    static let directDeviceLimitMessage: LocalizedStringResource = .errorDirectDeviceLimit

    /// The server refused to enroll this device for Direct connections
    /// because the account holds the most devices it may.
    @MainActor
    var directDeviceLimitReached: Bool { DirectConnections.shared.deviceLimitReached }

    // MARK: Connection speed

    /// The server advertises `connection_speed_v1`: Playback settings show a
    /// Connection group with the measured speed, **Test speed**, and the Auto
    /// budget.
    private(set) var showsConnectionGroup = false
    /// The server's latest probe for this device on this connection.
    private(set) var connectionProbe: APIv2PlaybackConnection.Probe?
    /// The server's playback sample for this device on this connection.
    private(set) var connectionSample: APIv2PlaybackConnection.PlaybackSample?
    /// `auto_budget_kbps`, computed by the server; nil hides the line.
    private(set) var autoBudgetKbps: Int?
    private(set) var isTestingConnectionSpeed = false
    /// The answer to the last **Test speed**, until the next one. "Try again
    /// in N seconds" clears itself once the N seconds have passed.
    private(set) var connectionSpeedMessage: LocalizedStringResource?
    @ObservationIgnored private var connectionSpeedMessageExpiry: Task<Void, Never>?
    @ObservationIgnored private var directRetryRevision: UInt64?
    /// When the measurement the server didn't save was taken. Settings keeps
    /// showing the server's reading rather than that one.
    @ObservationIgnored private var unsavedMeasurementAt: Date?

    static let connectionSpeedTitle: LocalizedStringResource = .settingsConnectionSpeed
    static let directSpeedTitle: LocalizedStringResource = .settingsConnectionDirectSpeed
    static let directSpeedUnavailableText: LocalizedStringResource = .settingsConnectionDirectUnavailable
    static let testSpeedAction: LocalizedStringResource = .settingsConnectionTest
    static let testingSpeedLabel: LocalizedStringResource = .settingsConnectionTesting
    static let notMeasuredText: LocalizedStringResource = .settingsConnectionNotMeasured
    static let stopPlaybackToTestMessage: LocalizedStringResource = .settingsConnectionStopPlayback
    static let speedTestFailedMessage: LocalizedStringResource = .settingsConnectionMeasureFailed
    /// The test measured, but the server did not store the result.
    static let speedTestNotSavedMessage: LocalizedStringResource = .settingsConnectionNotSaved

    /// The Connection speed row's line as of `now`: why speed tests are
    /// skipped on this network, which replaces the speed, or the speed.
    @MainActor
    func connectionSpeedLine(at now: Date) -> String {
        connectionSpeedSkippedText ?? connectionSpeedText(at: now)
    }

    /// "48 Mbps · measured 3 minutes ago on Wi-Fi", or "Faster than 115 Mbps
    /// · …" for a lower bound: the newer of the server's speed test and this
    /// device's own, unless the server didn't save this device's. Without
    /// one, the playback sample: "Faster than 51 Mbps · seen during playback
    /// 2 hours ago". Else "Not measured yet".
    @MainActor
    func connectionSpeedText(at now: Date) -> String {
        let own = BandwidthProbeScheduler.shared.probeReading
        let server = connectionProbe
        if let own, case .probe(let transport) = own.source, own.measuredAt != unsavedMeasurementAt,
           server.map({ own.measuredAt >= $0.measuredAt }) ?? true {
            return Self.connectionSpeedText(
                kbps: own.kbps, lowerBound: own.lowerBound, measuredAt: own.measuredAt, transport: transport, now: now
            )
        }
        if let server {
            return Self.connectionSpeedText(
                kbps: server.kbps, lowerBound: server.lowerBound, measuredAt: server.measuredAt,
                transport: server.transport, now: now
            )
        }
        if let sample = connectionSample {
            return Self.playbackSampleText(kbps: sample.kbps, measuredAt: sample.measuredAt, now: now)
        }
        return AppLanguage.string(Self.notMeasuredText)
    }

    /// The Direct connection speed row's line as of `now`: that the last
    /// **Test speed** found no direct path, or the direct path's speed. Nil
    /// hides the row: the account has no direct path to measure, or no test
    /// has tried on this connection since the app started.
    @MainActor
    func directSpeedLine(at now: Date) -> String? {
        guard connectionSpeedSkippedText == nil, DirectConnections.shared.measuresDirectSpeed else { return nil }
        return Self.directSpeedText(
            reading: BandwidthProbeScheduler.shared.directReading,
            unavailable: BandwidthProbeScheduler.shared.directSpeedUnavailable, now: now)
    }

    /// "Direct unavailable" after a test that found no direct path, else the
    /// direct path's speed, worded as the regular path's is.
    static func directSpeedText(reading: BandwidthReading?, unavailable: Bool, now: Date) -> String? {
        if unavailable { return AppLanguage.string(directSpeedUnavailableText) }
        guard let reading, case .probe(let transport) = reading.source else { return nil }
        return connectionSpeedText(
            kbps: reading.kbps, lowerBound: reading.lowerBound, measuredAt: reading.measuredAt,
            transport: transport, now: now)
    }

    /// Why speed tests are skipped on the network in use, or nil when they
    /// run. With a note, neither **Test speed** nor the budget shows.
    @MainActor
    var connectionSpeedSkippedText: String? {
        Self.connectionSpeedSkippedText(
            network: BandwidthProbeScheduler.shared.network,
            cellularQualityApplies: PlayerSettings.offersCellularQuality
        )
    }

    /// "Auto plays videos up to 35 Mbps without converting them." Nil in
    /// `never` while a limit is learned: the server's budget counts the
    /// limit, which that mode's starts ignore.
    @MainActor
    var autoBudgetText: String? {
        guard connectionSpeedSkippedText == nil, let autoBudgetKbps,
              bufferingQualityMode != .never || learnedConnectionLimit == nil else { return nil }
        return AppLanguage.string(.settingsConnectionBudget(Self.connectionRateText(kbps: autoBudgetKbps)))
    }

    /// **Test speed**: runs the probe now, reports it, then reads the
    /// connection again for the server's budget.
    @MainActor
    func testConnectionSpeed() async {
        await testConnectionSpeed(using: .shared, reload: loadPlaybackConnection)
    }

    @MainActor
    func testConnectionSpeed(using scheduler: BandwidthProbeScheduler, reload: () async -> Void) async {
        guard !isTestingConnectionSpeed else { return }
        isTestingConnectionSpeed = true
        setConnectionSpeedMessage(nil)
        defer { isTestingConnectionSpeed = false }
        switch await scheduler.runNow() {
        case .measured:
            unsavedMeasurementAt = nil
            // The direct leg alone was refused: the Direct line keeps its
            // earlier reading, and this says why it did not move.
            if let remaining = scheduler.directRetryAfterSeconds,
               let seconds = Int(exactly: remaining.rounded(.up)) {
                // Round up only for the label. Expire at the original deadline.
                setConnectionSpeedMessage(Self.tryAgainMessage(seconds: seconds), for: .seconds(remaining))
                directRetryRevision = scheduler.connectionRevision
            }
            await reload()
        case .notSaved(let measurement):
            unsavedMeasurementAt = measurement.reading.measuredAt
            setConnectionSpeedMessage(Self.speedTestNotSavedMessage)
            await reload()
        case .rateLimited(let seconds):
            setConnectionSpeedMessage(Self.tryAgainMessage(seconds: seconds), for: .seconds(seconds))
        case .playbackActive:
            setConnectionSpeedMessage(Self.stopPlaybackToTestMessage)
        case .metered:
            // The row already says speed tests are skipped here.
            break
        case .unavailable, .tooLittleData, .networkError, .offline, .notSupported, .interrupted:
            setConnectionSpeedMessage(Self.speedTestFailedMessage)
        }
    }

    /// "Try again in 12 seconds", "1 second" at one.
    static func tryAgainMessage(seconds: Int) -> LocalizedStringResource {
        .settingsConnectionRetry(seconds)
    }

    /// The same connection reloads after each successful measurement. Only
    /// a different connection invalidates the message about its Direct row.
    @MainActor
    func clearStaleDirectRetry(for revision: UInt64) {
        guard let directRetryRevision, directRetryRevision != revision else { return }
        setConnectionSpeedMessage(nil)
    }

    /// Shows `message`, for `lifetime` when one is given.
    @MainActor
    private func setConnectionSpeedMessage(_ message: LocalizedStringResource?, for lifetime: Duration? = nil) {
        connectionSpeedMessageExpiry?.cancel()
        connectionSpeedMessageExpiry = nil
        directRetryRevision = nil
        connectionSpeedMessage = message
        guard let lifetime else { return }
        let deadline = ContinuousClock.now.advanced(by: lifetime)
        connectionSpeedMessageExpiry = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.setConnectionSpeedMessage(nil)
        }
    }

    /// "48 Mbps · measured 3 minutes ago on Wi-Fi", or "Faster than 115 Mbps ·
    /// measured …" for a lower bound.
    static func connectionSpeedText(
        kbps: Int, lowerBound: Bool = false, measuredAt: Date, transport: String, now: Date = Date()
    ) -> String {
        // `transport` is the server's wire value (D44); only the name shown is text.
        let network: LocalizedStringResource = switch transport {
        case "wifi": .settingsConnectionTransportWifi
        case "ethernet": .settingsConnectionTransportEthernet
        case "cellular": .settingsConnectionTransportCellular
        default: .settingsConnectionTransportOtherNetwork
        }
        let rate = connectionRateText(kbps: kbps)
        let age = ageText(since: measuredAt, now: now)
        let networkName = AppLanguage.string(network)
        return AppLanguage.string(
            lowerBound
                ? .settingsConnectionLowerBound(rate, age, networkName)
                : .settingsConnectionMeasured(rate, age, networkName)
        )
    }

    /// "Faster than 51 Mbps · seen during playback 2 hours ago": a playback
    /// sample, always a lower bound.
    static func playbackSampleText(kbps: Int, measuredAt: Date, now: Date = Date()) -> String {
        AppLanguage.string(.settingsConnectionDuringPlayback(connectionRateText(kbps: kbps), ageText(since: measuredAt, now: now)))
    }

    /// Under a minute is "just now"; then whole minutes, hours and days,
    /// rounded down. A clock that reads before `date` counts as just now.
    private static func ageText(since date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        switch minutes {
        case ..<1:
            return AppLanguage.string(.settingsConnectionAgeJustNow)
        case ..<60:
            return AppLanguage.string(.settingsConnectionAgeMinutes(minutes))
        case ..<(24 * 60):
            return AppLanguage.string(.settingsConnectionAgeHours(minutes / 60))
        default:
            return AppLanguage.string(.settingsConnectionAgeDays(minutes / (24 * 60)))
        }
    }

    /// A rate as Settings shows it, rounded down so a lower bound or the
    /// budget never overstates the link: kbps below 1 Mbps, one decimal
    /// below 10 Mbps ("4.5 Mbps", "4 Mbps" for a whole one), whole Mbps from
    /// 10, with no digit grouping.
    static func connectionRateText(kbps: Int) -> String {
        let kbps = max(kbps, 0)
        let text: String
        if kbps < 1_000 {
            text = "\(kbps) kbps"
        } else if kbps >= 10_000 {
            text = "\(kbps / 1_000) Mbps"
        } else {
            let tenths = kbps / 100
            text = tenths % 10 == 0 ? "\(tenths / 10) Mbps" : "\(tenths / 10).\(tenths % 10) Mbps"
        }
        // The locale's digits and decimal separator ("4,5 Mbps").
        return LocaleFormat.localized(text)
    }

    static func connectionSpeedSkippedText(network: BandwidthProbeNetwork, cellularQualityApplies: Bool) -> String? {
        guard network.isConnected, network.isMetered else { return nil }
        if network.usesCellular {
            return AppLanguage.string(.settingsConnectionSkippedCellular)
        }
        return AppLanguage.string(
            cellularQualityApplies ? .settingsConnectionSkippedMeteredCellularQuality : .settingsConnectionSkippedMetered
        )
    }

    // MARK: Device value or profile value

    /// Picker tag for "Use Profile Setting": selected while this device has
    /// no value of its own for the row, and choosing it clears that value.
    static let useProfileSettingTag = "__profile__"
    static let useProfileSettingLabel: LocalizedStringResource = .settingsProfileSettingsUseRow
    /// Tag for a stored cellular pair no preset covers. Not a preset id, so
    /// selecting it is a no-op rather than a write.
    static let customQualityTag = "__custom__"
    /// The Maximum Bitrate picker's "No limit".
    static let noBitrateLimitTag = "none"
    static let onTag = "on"
    static let offTag = "off"

    /// Whether the row shows the profile's value rather than this device's.
    func usesProfileSetting(_ setting: ProfileBackedPlaybackSetting) -> Bool {
        !playerSettings.hasDeviceOverride(setting)
    }

    /// The selected picker tag for a profile-backed Playback row. Resolution
    /// tags are the contract's members; Maximum Bitrate tags are the cap in
    /// kbps or ``noBitrateLimitTag``.
    func playbackSelectionTag(_ setting: ProfileBackedPlaybackSetting) -> String {
        guard !usesProfileSetting(setting) else { return Self.useProfileSettingTag }
        switch setting {
        case .resolution: return PlayerSettings.shared.preferredQualityResolution
        case .maxBitrate: return PlayerSettings.shared.maxBitrateKbps.map(String.init) ?? Self.noBitrateLimitTag
        case .cellularQuality: return cellularQualityPresetId ?? Self.customQualityTag
        case .bufferingQualityMode: return bufferingQualityMode.wireValue
        case .liveBuffer: return String(PlayerSettings.shared.liveBufferSeconds)
        case .channelLogos: return showsChannelLogos ? Self.onTag : Self.offTag
        case .audioLanguage: return audioLanguageChoiceID
        case .introSkipMode: return introSkipMode.wireValue
        case .autoSkipRecap: return skipRecaps ? Self.onTag : Self.offTag
        case .autoSkipCredits: return skipCredits ? Self.onTag : Self.offTag
        case .autoPlayNext: return autoPlayNext ? Self.onTag : Self.offTag
        case .nextUpPrompt: return nextUpChoiceTag
        }
    }

    /// Apply a picker choice for a profile-backed Playback row.
    func selectPlayback(_ tag: String, for setting: ProfileBackedPlaybackSetting) {
        // Choosing what is already checked changes nothing — in particular a
        // stored "Original language" re-chosen must not fall back to the profile.
        // A device null row from an earlier build also shows as "Original
        // language", but a server before manifest revision 35 reads it as no
        // preference, so choosing the row then stores the sentinel.
        let storesNull = setting == .audioLanguage && !usesProfileSetting(setting) && preferredAudioLanguage.isEmpty
        guard storesNull || tag != playbackSelectionTag(setting) else { return }
        if tag == Self.useProfileSettingTag {
            useProfileSetting(setting)
            return
        }
        switch setting {
        case .resolution:
            guard SiloQualityPresets.resolutionChoices.contains(tag) else { return }
            PlayerSettings.shared.setQualityResolution(tag)
        case .maxBitrate:
            if tag == Self.noBitrateLimitTag {
                PlayerSettings.shared.setMaxBitrateKbps(nil)
            } else if let kbps = Int(tag), kbps > 0 {
                PlayerSettings.shared.setMaxBitrateKbps(kbps)
            }
        case .cellularQuality:
            guard tag != Self.customQualityTag else { return }
            setCellularQualityPreset(tag)
        case .bufferingQualityMode:
            guard let mode = BufferingQualityMode(wireValue: tag) else { return }
            bufferingQualityMode = mode
        case .liveBuffer:
            guard let seconds = Int(tag) else { return }
            PlayerSettings.shared.setLiveBufferSeconds(seconds)
        case .channelLogos:
            showsChannelLogos = tag == Self.onTag
        case .audioLanguage:
            // "Original language" is stored as the contract's sentinel, not
            // as null: a null device row is also "Original language" from
            // revision 35, but an older server reads it as no preference.
            preferredAudioLanguage = tag
        case .introSkipMode:
            guard let mode = IntroSkipMode(wireValue: tag) else { return }
            introSkipMode = mode
        case .autoSkipRecap:
            skipRecaps = tag == Self.onTag
        case .autoSkipCredits:
            skipCredits = tag == Self.onTag
        case .autoPlayNext:
            autoPlayNext = tag == Self.onTag
        case .nextUpPrompt:
            // Off leaves the timing alone. Where the server stores Off, a time
            // writes both keys, so the row's choice is this device's whole
            // choice and a later profile Off does not override half of it.
            let settings = PlayerSettings.shared
            if tag == Self.offTag {
                settings.setNextUpEnabled(false)
                return
            }
            guard let seconds = Int(tag) else { return }
            if settings.offersNextUpOff { settings.setNextUpEnabled(true) }
            nextUpPromptSeconds = seconds
        }
    }

    /// Clear this device's own value for one row so the profile's applies.
    func useProfileSetting(_ setting: ProfileBackedPlaybackSetting) {
        guard !usesProfileSetting(setting) else { return }
        Task { @MainActor in
            await PlayerSettings.shared.useProfileSetting(setting)
        }
    }

    /// The audio language picker's row for the resolved value. Unset and the
    /// original-language sentinel are one row, "Original language", whose id
    /// is the sentinel, whether this device stores it or the profile does.
    var audioLanguageChoiceID: String {
        let code = preferredAudioLanguage
        return code.isEmpty ? PlaybackPrefSentinel.originalLanguage : PlaybackPrefSentinel.canonical(code)
    }

    @MainActor
    func setSubtitleAppearance(_ appearance: SubtitleAppearance) async {
        await PlayerSettings.shared.setSubtitleAppearance(appearance)
    }

    /// Stages a subtitle brightness edit synchronously so consecutive edits
    /// across dynamic-range buckets compose before flushing asynchronously.
    @MainActor
    func updateSubtitleBrightness(_ mutate: (inout SubtitleBrightness) -> Void) {
        var next = PlayerSettings.shared.subtitleBrightness
        mutate(&next)
        guard next != PlayerSettings.shared.subtitleBrightness || PlayerSettings.shared.subtitleMatchesSystemAppearance else {
            return
        }
        PlayerSettings.shared.stageSubtitleBrightness(next)
        Task { await PlayerSettings.shared.flushPendingDeviceSettings() }
    }

    @MainActor
    func setUnifiedSubtitleDeviceOverrideEnabled(_ enabled: Bool) async {
        await PlayerSettings.shared.setUnifiedSubtitleDeviceOverrideEnabled(enabled)
    }

    @MainActor
    func resetSubtitleStyle() async {
        await PlayerSettings.shared.resetSubtitleStyle()
    }

    func setSubtitleMatchesSystemAppearance(_ enabled: Bool) {
        PlayerSettings.shared.setSubtitleMatchesSystemAppearance(enabled)
    }
}
