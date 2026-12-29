import AVFoundation
import Foundation
import Synchronization
import SwiftUI

/// How the iOS player should manage screen orientation while playback is
/// visible. This is persisted so the next session reuses the user's choice.
enum PlayerOrientationMode: String {
    case landscapeLocked = "landscapeLocked"
    case rotateFreely = "rotateFreely"

    var isLandscapeLocked: Bool {
        self == .landscapeLocked
    }
}

/// How the video frame fills the player bounds. Maps directly to
/// `AVLayerVideoGravity` values on the display layer.
enum VideoGravity: String, CaseIterable {
    case fit = "fit"
    case fill = "fill"
    case stretch = "stretch"

    var avGravity: AVLayerVideoGravity {
        switch self {
        case .fit:     return .resizeAspect
        case .fill:    return .resizeAspectFill
        case .stretch: return .resize
        }
    }

    var label: String {
        switch self {
        case .fit:     return AppLanguage.string(.playerAspectFit)
        case .fill:    return AppLanguage.string(.playerAspectFill)
        case .stretch: return AppLanguage.string(.playerAspectStretch)
        }
    }
}

/// How much of the source Aether may buffer ahead of the playhead.
///
/// Maps to `LoadOptions.forwardBufferSegments`, whose unit is one ~4 s HLS
/// segment. The engine clamps to 4...2700; beyond roughly 150 segments the real
/// bound is the session's disk retention budget rather than the count, and 4K
/// HEVC runs about 10 MB per segment — which is why the rungs below stop at a
/// five-minute window before jumping to "as much as safely fits".
///
/// Device-local, and deliberately not a contract key: how much temporary
/// storage a buffer may take is a fact about *this* device's free space, not a
/// preference that should follow the profile onto a phone.
enum BufferAheadMode: String, CaseIterable {
    /// Preserves the historical mapping, which is derived from the synced Seek
    /// Cache toggle rather than chosen here.
    case automatic = "automatic"
    /// Minimal 4-segment buffer (~16 s), preserving the former Seek Cache Off behavior.
    case minimal = "minimal"
    /// The engine's own default window, ~40 s.
    case standard = "standard"
    /// ~5 minutes, for links that drop out for longer than a few seconds.
    case extended = "extended"
    /// Buffer until the session retention budget is full.
    case unlimited = "unlimited"

    /// The segment count to send, or nil for ``automatic`` — which has no count
    /// of its own and defers to the Seek Cache preference at load time.
    var forwardBufferSegments: Int? {
        switch self {
        case .automatic: return nil
        case .minimal:   return 4
        case .standard:  return 10
        case .extended:  return 75
        case .unlimited: return Int.max
        }
    }

    var label: String {
        switch self {
        case .automatic: return AppLanguage.string(.playerSettingsAutomatic)
        case .minimal:   return AppLanguage.string(.settingsPlaybackBufferAheadMinimal)
        case .standard:  return AppLanguage.string(.playerSettingsBufferAheadStandard(40))
        case .extended:  return AppLanguage.string(.playerSettingsBufferAheadExtended(5))
        case .unlimited: return AppLanguage.string(.playerSettingsBufferAheadUnlimited)
        }
    }
}

/// Combined Next Episode behavior replacing separate Auto-play and Next Up timing pickers.
enum NextEpisodeMode: String, CaseIterable, Identifiable, Sendable {
    case autoPlay
    case ask
    case off

    var id: String { rawValue }

    var label: LocalizedStringResource {
        switch self {
        case .autoPlay: return .settingsPlaybackNextEpisodeAutoPlay
        case .ask:      return .settingsPlaybackNextEpisodeAsk
        case .off:      return .settingsPlaybackNextEpisodeOff
        }
    }
}

/// Which deinterlacer Aether uses on the software-decode path.
///
/// Maps to `LoadOptions.deinterlaceMode`. Interlaced MPEG-2, VC-1 and H.264
/// route through software decode because AVPlayer will not deinterlace them, so
/// this is the only place the choice can be made.
///
/// Device-local, and deliberately not a contract key: whether the Metal /
/// VideoToolbox graph is the better deinterlacer is a fact about *this*
/// device's GPU, not a preference that should follow the profile onto another
/// one.
enum DeinterlacePreference: String, CaseIterable {
    /// The engine's own default: try the hardware graph, fall back to CPU bwdif
    /// when the linked FFmpeg build or the runtime has no Metal device.
    case automatic = "auto"
    /// Force the CPU bwdif/yadif path.
    case software = "software"

    var label: String {
        switch self {
        case .automatic: return AppLanguage.string(.playerSettingsAutomatic)
        case .software:  return AppLanguage.string(.playerSettingsDeinterlaceSoftware)
        }
    }
}

/// The output cadence of the hardware deinterlacer.
///
/// Maps to `LoadOptions.deinterlaceFieldRate`. Only the hardware path honours
/// it; the software fallback always emits frame rate, because doubling a CPU
/// bwdif is the wrong trade. Device-local for the same reason as
/// ``DeinterlacePreference``.
enum DeinterlaceFieldRatePreference: String, CaseIterable {
    /// One output frame per field (25i to 50p, 29.97i to 59.94p).
    case fullMotion = "field"
    /// One output frame per field pair (25i to 25p).
    case film = "frame"

    /// Doubling the output rate starves the HD's video queue even for
    /// 1080i at 4.8 Mbps. A saved choice takes precedence on every model.
    static let deviceDefault: Self = AppleDecodeCapabilities.isAppleTVHD ? .film : .fullMotion

    var label: String {
        switch self {
        case .fullMotion: return AppLanguage.string(.playerSettingsDeinterlaceFullMotion)
        case .film:       return AppLanguage.string(.playerSettingsDeinterlaceFilm)
        }
    }
}

extension SettingKey {
    /// The settings this client syncs. Generated contract keys, so every key
    /// this client sends is one the server's manifest declares. Most are
    /// saved for this device; subtitle appearance and timing are saved for
    /// the profile unless this device keeps its own.
    ///
    /// Also the order a flush sends them in: `playback.preferred_quality`
    /// precedes `playback.max_bitrate_kbps` so the two axes of one compound
    /// tier always land resolution-first.
    static let playerDeviceSettings: [SettingKey] = [
        .playbackPreferredQuality,
        .playbackMaxBitrateKbps,
        .playbackAudioLanguage,
        .playbackIntroSkipMode,
        .playbackAutoSkipCredits,
        .playbackAutoPlayNext,
        .playbackNextUpPromptSeconds,
        .playbackSubtitleAppearance,
        .playerHdrEnabled,
        .playerDolbyVisionEnabled,
        .playerSeekCacheEnabled,
        .playerPlaybackSpeed,
        .playerSubtitleSyncMs,
        .playerVideoGravity,
        .playerOrientationMode,
    ]

    /// Read alongside migrated preferences. Recap has no legacy value to import.
    static let playerFollowedSettings: [SettingKey] = [.playbackAutoSkipRecap]

    /// What a player refresh reads: the synced keys plus the followed ones.
    static let playerReadSettings: [SettingKey] = playerDeviceSettings + playerFollowedSettings

    /// The cellular quality pair (iPhone and iPad), resolution first like the
    /// main pair. Kept out of ``playerReadSettings``: the pair arrived in
    /// manifest revision 20, and a batch fails as a whole on a key the server
    /// does not define, so it is read apart from it, in the revision-gated
    /// batch, once the server reports that revision. Written at the same
    /// scope as the main pair.
    static let playerCellularQualitySettings: [SettingKey] = [
        .playbackCellularPreferredQuality,
        .playbackCellularMaxBitrateKbps,
    ]

    /// `playback.buffering_quality_mode`, read in a batch of its own: it
    /// arrived in manifest revision 23.
    static let playerBufferingQualitySettings: [SettingKey] = [.playbackBufferingQualityMode]

    /// `playback.subtitle_brightness`, read in a rev-32 gated batch of its own
    /// so servers older than revision 32 never reject `playerReadSettings`.
    static let playerSubtitleBrightnessSettings: [SettingKey] = [.playbackSubtitleBrightness]

    /// `playback.next_up_enabled` (Show Next Up Off), read in the
    /// revision-gated batch with the cellular pair once the server reports
    /// ``SettingKey/nextUpEnabledRevision``.
    static let playerNextUpSettings: [SettingKey] = [.playbackNextUpEnabled]

    /// `player.subtitle_place`, read in the revision-gated batch once the
    /// server reports ``SettingKey/subtitlePlaceRevision``.
    static let playerSubtitlePlaceSettings: [SettingKey] = [.playerSubtitlePlace]

    /// The TV channel settings, read in a batch of their own, so that a server
    /// that does not define them cannot refuse another read over them.
    static let playerChannelSettings: [SettingKey] = [.tvLiveBufferSeconds, .tvOnScreenLogos]

    /// The Playback keys cleared by "Reset playback for this device".
    /// Strictly scoped to Playback overrides — never clears subtitle appearance,
    /// subtitle brightness, subtitle timing (`player.subtitle_sync_ms`),
    /// playback speed, video gravity, orientation, or hardware/local toggles.
    static var playbackResetKeys: [SettingKey] {
        var keys: [SettingKey] = [
            .playbackPreferredQuality,
            .playbackMaxBitrateKbps,
            .playbackAudioLanguage,
            .playbackIntroSkipMode,
            .playbackAutoSkipRecap,
            .playbackAutoSkipCredits,
            .playbackAutoPlayNext,
            .playbackNextUpPromptSeconds,
            .playbackNextUpEnabled,
            .playbackBufferingQualityMode,
            .tvLiveBufferSeconds,
            .tvOnScreenLogos,
        ]
        if PlayerSettings.offersCellularQuality {
            keys.append(contentsOf: playerCellularQualitySettings)
        }
        return keys
    }
}

/// A Playback setting the profile can hold as well as this device, so the
/// device can either keep its own value or go back to the profile's.
///
/// The main quality is two settings, one per picker, as on the web: a device
/// can keep its own resolution and still follow the profile's bitrate cap.
/// The cellular quality is one preset stored as two keys, written and cleared
/// together.
enum ProfileBackedPlaybackSetting: CaseIterable {
    case resolution
    case maxBitrate
    /// iPhone and iPad only; see ``PlayerSettings/offersCellularQuality``.
    case cellularQuality
    case audioLanguage
    case introSkipMode
    case autoSkipRecap
    case autoSkipCredits
    case autoPlayNext
    case nextUpPrompt
    case bufferingQualityMode
    case liveBuffer
    case channelLogos

    var keys: [SettingKey] {
        switch self {
        case .resolution: return [.playbackPreferredQuality]
        case .maxBitrate: return [.playbackMaxBitrateKbps]
        case .cellularQuality: return SettingKey.playerCellularQualitySettings
        case .bufferingQualityMode: return SettingKey.playerBufferingQualitySettings
        case .liveBuffer: return [.tvLiveBufferSeconds]
        case .channelLogos: return [.tvOnScreenLogos]
        case .audioLanguage: return [.playbackAudioLanguage]
        case .introSkipMode: return [.playbackIntroSkipMode]
        case .autoSkipRecap: return [.playbackAutoSkipRecap]
        case .autoSkipCredits: return [.playbackAutoSkipCredits]
        case .autoPlayNext: return [.playbackAutoPlayNext]
        // One picker: the timing and Off are written and cleared together.
        case .nextUpPrompt: return [.playbackNextUpPromptSeconds] + SettingKey.playerNextUpSettings
        }
    }
}

private extension SettingKey {
    // Short names for the keys this file uses. The generated cases are named
    // after the full dotted key (playbackAutoSkipIntro); these aliases keep the
    // call sites readable without reintroducing a second list of raw strings —
    // each one still resolves to a generated case, so a key removed from the
    // contract fails to compile here.
    static var preferredQuality: SettingKey { .playbackPreferredQuality }
    static var maxBitrateKbps: SettingKey { .playbackMaxBitrateKbps }
    static var cellularPreferredQuality: SettingKey { .playbackCellularPreferredQuality }
    static var cellularMaxBitrateKbps: SettingKey { .playbackCellularMaxBitrateKbps }
    static var audioLanguage: SettingKey { .playbackAudioLanguage }
    static var introSkipMode: SettingKey { .playbackIntroSkipMode }
    static var bufferingQualityMode: SettingKey { .playbackBufferingQualityMode }
    static var liveBuffer: SettingKey { .tvLiveBufferSeconds }
    static var channelLogos: SettingKey { .tvOnScreenLogos }
    static var autoSkipCredits: SettingKey { .playbackAutoSkipCredits }
    static var autoSkipRecap: SettingKey { .playbackAutoSkipRecap }
    static var autoPlayNext: SettingKey { .playbackAutoPlayNext }
    static var nextUpPromptSeconds: SettingKey { .playbackNextUpPromptSeconds }
    static var nextUpEnabled: SettingKey { .playbackNextUpEnabled }
    static var subtitleAppearance: SettingKey { .playbackSubtitleAppearance }
    static var subtitleBrightness: SettingKey { .playbackSubtitleBrightness }
    static var subtitlePlace: SettingKey { .playerSubtitlePlace }
    static var hdrEnabled: SettingKey { .playerHdrEnabled }
    static var dolbyVisionEnabled: SettingKey { .playerDolbyVisionEnabled }
    static var seekCacheEnabled: SettingKey { .playerSeekCacheEnabled }
    static var playbackSpeed: SettingKey { .playerPlaybackSpeed }
    static var subtitleSyncMs: SettingKey { .playerSubtitleSyncMs }
    static var videoGravity: SettingKey { .playerVideoGravity }
    static var orientationMode: SettingKey { .playerOrientationMode }
}

@Observable
final class PlayerSettings {
    enum RefreshResult: Equatable {
        case refreshed
        case serverUpgradeRequired
        case unavailable
    }

    static let shared = PlayerSettings()

    // Local to this display, scoped like the other hardware preferences.
    var channelMatchFrameRate = true {
        didSet { cache(channelMatchFrameRate, for: Keys.channelMatchFrameRate) }
    }
    var channelMatchDynamicRange = true {
        didSet { cache(channelMatchDynamicRange, for: Keys.channelMatchDynamicRange) }
    }
    /// How bright a channel's logo is over HDR and Dolby Vision, in percent.
    /// 0 is Off: no logo there.
    var channelLogoHDRBrightness = defaultChannelLogoHDRBrightness {
        didSet { cache(channelLogoHDRBrightness, for: Keys.channelLogoHDRBrightness) }
    }
    static let defaultChannelLogoHDRBrightness = 60
    static let channelLogoHDRBrightnessChoices = [0, 20, 40, 60, 80, 100]

    /// How bright to draw a channel's logo over `range`, up to 1, or nil for
    /// no logo. SDR shows it as the administrator set it.
    func channelLogoBrightness(for range: SubtitleDynamicRange) -> Double? {
        guard range != .sdr else { return 1 }
        return channelLogoHDRBrightness > 0 ? min(Double(channelLogoHDRBrightness) / 100, 1) : nil
    }

    /// The resolution half of the quality preference: a member of the
    /// contract's `playback.preferred_quality` enum.
    ///
    /// The stored *pair* — this and ``maxBitrateKbps`` — is the local source of
    /// truth. Storing a compound tier id was safe while this client had one
    /// quality table; it stopped being safe when the settings picker adopted
    /// the cross-client presets, because both tables spell a rung `1080p-high`
    /// and mean different bitrates by it (10 Mbps in ``SiloQualityPresets``,
    /// 20 Mbps in ``ApplePlaybackQuality``). A stored id would silently change
    /// meaning depending on which table read it back; a stored pair says what
    /// it means and each table interprets it rather than owning it.
    private(set) var preferredQualityResolution: String = "auto" {
        didSet { cache(preferredQualityResolution, for: Keys.preferredQuality) }
    }

    /// The bandwidth half of the quality preference; nil is uncapped.
    private(set) var maxBitrateKbps: Int? {
        didSet {
            guard !isLoadingCache else { return }
            let key = Self.cacheKey(Keys.maxBitrateKbps)
            // Removed rather than stored as a sentinel, so "uncapped" is the
            // absence of a value locally exactly as it is on the wire.
            if let maxBitrateKbps {
                defaults.set(maxBitrateKbps, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// The stored pair as an id from this client's in-player ladder.
    ///
    /// Read-only, and derived rather than stored: playback's ~12 call sites ask
    /// "which transcode rung" and have always been answered with an
    /// ``ApplePlaybackQuality`` id, so they keep working unchanged. The
    /// derivation honours both caps, which is why a pair authored on web or
    /// Android — whose ladders differ from this one — still resolves to a rung
    /// this client can actually request. See AppleQualityAxes.swift.
    var preferredQuality: String {
        AppleQualityAxes.join(
            resolution: preferredQualityResolution,
            bitrateKbps: maxBitrateKbps
        )
    }

    /// The pair playback asks for on the current connection, as an id: what
    /// a detail page's Auto ranks files with, so Play starts the file the
    /// page shows on mobile data too. Observable through
    /// ``PlaybackConnection``, so the page follows a change of connection.
    var connectionPreferredQuality: String {
        preferredQuality(for: PlaybackConnection.shared.tier)
    }

    /// The pair playback asks for on a connection tier, as an id.
    func preferredQuality(for tier: PlaybackNetworkTier) -> String {
        let axes = playbackQualityAxes(for: tier)
        return AppleQualityAxes.join(resolution: axes.resolution, bitrateKbps: axes.bitrateKbps)
    }

    /// The shared preset the stored pair corresponds to, or nil when the pair
    /// is a combination no preset covers — set through the API, or written by a
    /// client whose ladder has a rung this table does not. The settings picker
    /// shows the pair's own description in that case rather than snapping to a
    /// nearby preset, which would misreport what is stored.
    var currentQualityPreset: SiloQualityPreset? {
        SiloQualityPresets.preset(
            resolution: preferredQualityResolution,
            bitrateKbps: maxBitrateKbps
        )
    }

    /// A user-facing label for the stored pair, in the terms of the two
    /// pickers that set it ("1080p at 10 Mbps") rather than a preset name.
    var preferredQualityLabel: LocalizedStringResource {
        SiloQualityPresets.describeAxes(
            resolution: preferredQualityResolution,
            bitrateKbps: maxBitrateKbps
        )
    }

    /// Whether this platform offers the cellular quality pair. iPhone and
    /// iPad only: an Apple TV or a Mac is not on mobile data, and the
    /// contract lists only the phone platforms for the two keys.
    static var offersCellularQuality: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    /// The contract default for the cellular pair: Auto, up to 10 Mbps.
    /// `SettingsConformanceTests` pins it to the vendored manifest.
    static let defaultCellularQuality = AppleQualityAxes(resolution: "auto", bitrateKbps: 10_000)

    /// Bitrate ceiling applied on top of the cellular pair when Low Data Mode is on.
    static let lowDataMaxBitrateKbps = 2_000

    /// The resolution half of the cellular pair, a member of
    /// `playback.cellular_preferred_quality`.
    ///
    /// Playback uses this pair instead of the main one on mobile data, a
    /// hotspot, or in Low Data Mode (where ``lowDataMaxBitrateKbps`` caps the
    /// bitrate further). On a server older than manifest revision 20 the pair
    /// is kept on this device only, and still applied.
    private(set) var cellularQualityResolution: String = "auto" {
        didSet { cache(cellularQualityResolution, for: Keys.cellularPreferredQuality) }
    }

    /// The bandwidth half of the cellular pair; nil is uncapped.
    private(set) var cellularMaxBitrateKbps: Int? {
        didSet {
            guard !isLoadingCache else { return }
            // Unlike the main cap, an absent value is the contract default
            // (10000 kbps), so uncapped is stored as 0.
            defaults.set(cellularMaxBitrateKbps ?? 0, forKey: Self.cacheKey(Keys.cellularMaxBitrateKbps))
        }
    }

    var cellularQualityAxes: AppleQualityAxes {
        AppleQualityAxes(resolution: cellularQualityResolution, bitrateKbps: cellularMaxBitrateKbps)
    }

    /// The shared preset the cellular pair corresponds to, or nil for a pair
    /// no preset covers (set through the API or by another client).
    var currentCellularQualityPreset: SiloQualityPreset? {
        SiloQualityPresets.preset(resolution: cellularQualityResolution, bitrateKbps: cellularMaxBitrateKbps)
    }

    /// A user-facing label for the cellular pair, preset or not.
    var cellularQualityLabel: LocalizedStringResource {
        SiloQualityPresets.describe(resolution: cellularQualityResolution, bitrateKbps: cellularMaxBitrateKbps)
    }

    /// The pair playback asks for on the given connection tier: the main pair
    /// when unmetered, the cellular pair when metered, and the cellular pair
    /// capped to ``lowDataMaxBitrateKbps`` in Low Data Mode.
    func playbackQualityAxes(for tier: PlaybackNetworkTier) -> AppleQualityAxes {
        guard Self.offersCellularQuality else {
            return AppleQualityAxes(resolution: preferredQualityResolution, bitrateKbps: maxBitrateKbps)
        }
        switch tier {
        case .unmetered:
            return AppleQualityAxes(resolution: preferredQualityResolution, bitrateKbps: maxBitrateKbps)
        case .metered:
            return cellularQualityAxes
        case .lowData:
            let base = cellularQualityAxes
            let capped = base.bitrateKbps.flatMap { $0 > 0 ? min($0, Self.lowDataMaxBitrateKbps) : nil }
                ?? Self.lowDataMaxBitrateKbps
            return AppleQualityAxes(resolution: base.resolution, bitrateKbps: capped)
        }
    }

    private(set) var audioLanguage: String = "" {
        didSet { cache(audioLanguage, for: Keys.audioLanguage) }
    }

    /// Deployment-observed choices returned with the effective audio setting.
    /// The UI unions these with the generated contract floor and current value.
    private(set) var audioLanguageSuggestions: [String] = []

    /// What the player does when an intro starts — `playback.intro_skip_mode`.
    private(set) var introSkipMode: IntroSkipMode = .default {
        didSet { cache(introSkipMode.wireValue, for: Keys.introSkipMode) }
    }

    /// The deprecated `playback.auto_skip_intro`, projected from
    /// ``introSkipMode`` so the two can never disagree locally.
    var autoSkipIntro: Bool { introSkipMode.legacyAutoSkip }

    /// What the player does on Auto when playback keeps buffering —
    /// `playback.buffering_quality_mode`. On a server without the setting it
    /// is the contract default (see ``serverLacksBufferingQualityMode``).
    private(set) var bufferingQualityMode: BufferingQualityMode = .default {
        didSet { cache(bufferingQualityMode.wireValue, for: Keys.bufferingQualityMode) }
    }

    private(set) var autoSkipCredits: Bool = false {
        didSet { cache(autoSkipCredits, for: Keys.autoSkipCredits) }
    }

    /// `playback.auto_skip_recap`, synced for this device or inherited from the profile.
    private(set) var autoSkipRecap: Bool = false {
        didSet { cache(autoSkipRecap, for: Keys.autoSkipRecap) }
    }

    private(set) var hdrEnabled: Bool = true {
        didSet { cache(hdrEnabled, for: Keys.hdrEnabled) }
    }

    /// When off, Dolby Vision sources with a compatible base layer play as
    /// plain HDR10/HLG instead. Profile 5 has no such base layer and always
    /// plays in Dolby Vision.
    private(set) var dolbyVisionEnabled: Bool = true {
        didSet { cache(dolbyVisionEnabled, for: Keys.dolbyVisionEnabled) }
    }

    /// Retained as the cross-client buffering preference. Aether owns the
    /// cache implementation; the adapter maps this preference without
    /// constructing a Silo source cache.
    private(set) var seekCacheEnabled: Bool = true {
        didSet { cache(seekCacheEnabled, for: Keys.seekCacheEnabled) }
    }

    /// Device-local: when true, codecs Aether cannot stream-copy (TrueHD,
    /// DTS-HD MA, and friends) are bridged as FLAC up to 7.1 and decoded to
    /// multichannel LPCM instead of a lossy E-AC-3 rendition capped at 5.1.
    ///
    /// Never synced to the server, and deliberately not a contract key: it
    /// describes what *this* device's audio sink accepts over eARC, which is a
    /// fact about the room rather than a preference that should follow the
    /// profile onto a phone. Default on, which is the bridge the previous
    /// engine always used.
    private(set) var losslessAudioEnabled: Bool = true {
        didSet { cache(losslessAudioEnabled, for: Keys.losslessAudioEnabled) }
    }

    /// Device-local: when true, video playback keeps running as the app leaves
    /// the foreground — Picture in Picture and background audio on iOS, the
    /// PiP keepalive on tvOS. When false the engine tears the session down as
    /// soon as the app is backgrounded, so audio stops with the app.
    ///
    /// Never synced to the server, and deliberately not a contract key: whether
    /// leaving the app should keep a video's audio going is a habit of *this*
    /// device, not a preference that should follow the profile onto a TV.
    /// Default on, which is Aether's own default. Audiobooks are unaffected —
    /// their controller never reads this and always keeps playing.
    private(set) var backgroundPlaybackEnabled: Bool = true {
        didSet { cache(backgroundPlaybackEnabled, for: Keys.backgroundPlaybackEnabled) }
    }

    /// Device-local: how far ahead of the playhead Aether may buffer.
    ///
    /// Never synced to the server, and deliberately not a contract key — see
    /// ``BufferAheadMode``. Default ``BufferAheadMode/automatic``, which keeps
    /// the historical behaviour of deriving the window from ``seekCacheEnabled``.
    private(set) var bufferAhead: BufferAheadMode = .automatic {
        didSet { cache(bufferAhead.rawValue, for: Keys.bufferAhead) }
    }

    /// Device-local: which deinterlacer runs on interlaced sources.
    ///
    /// Never synced to the server, and deliberately not a contract key — see
    /// ``DeinterlacePreference``. Default ``DeinterlacePreference/automatic``,
    /// which is Aether's own default, so nothing changes until a user picks.
    private(set) var deinterlaceMode: DeinterlacePreference = .automatic {
        didSet { cache(deinterlaceMode.rawValue, for: Keys.deinterlaceMode) }
    }

    /// Device-local: whether TrueHD Atmos and DTS:X tracks keep their heights.
    /// Maps to `LoadOptions.objectAudioRendering` through
    /// ``AetherObjectAudioPolicy``: Aether decodes the Atmos objects exactly,
    /// renders them into a 7.1.4 bed (DTS:X: its four heights one to one) and
    /// delivers Apple Positional Audio, which an Atmos receiver or soundbar
    /// gets as Dolby Atmos and AirPods or the built-in speakers render as
    /// Spatial Audio. The trade is a compressed stream in place of
    /// lossless 7.1, so a setup without Atmos is better with it off.
    ///
    /// Never synced to the server: what this device plays into is a fact about
    /// the room or the headphones, not the profile. Default on. Ignored and
    /// hidden while ``AetherObjectAudioPolicy/isAvailable`` is false.
    private(set) var trueHDAtmosEnabled: Bool = true {
        didSet { cache(trueHDAtmosEnabled, for: Keys.trueHDAtmosEnabled) }
    }

    /// The hardware deinterlacer's output cadence on this device.
    private(set) var deinterlaceFieldRate: DeinterlaceFieldRatePreference = .deviceDefault {
        didSet { cache(deinterlaceFieldRate.rawValue, for: Keys.deinterlaceFieldRate) }
    }

    /// This device's own appearance (`profile_device`), used while
    /// ``subtitleUsesDeviceAppearanceOverride`` is on.
    private(set) var deviceSubtitleAppearance: SubtitleAppearance = .default {
        didSet { cache(deviceSubtitleAppearance.sanitized().jsonString, for: Keys.subtitleAppearance) }
    }

    /// The profile's appearance (or the contract default), which every device
    /// of the profile uses unless it keeps its own.
    private var inheritedSubtitleAppearance: SubtitleAppearance = .default {
        didSet { cache(inheritedSubtitleAppearance.sanitized().jsonString, for: Keys.inheritedSubtitleAppearance) }
    }

    private(set) var subtitleUsesDeviceAppearanceOverride: Bool = false {
        didSet { cache(subtitleUsesDeviceAppearanceOverride, for: Keys.subtitleUsesDeviceAppearanceOverride) }
    }

    /// Device-local: when true, subtitle styling mirrors the system's
    /// Subtitles & Captioning accessibility preferences instead of the
    /// Silo appearance. Never synced to the server — it is inherently
    /// about *this* device's accessibility configuration.
    private(set) var subtitleMatchesSystemAppearance: Bool = false {
        didSet { cache(subtitleMatchesSystemAppearance, for: Keys.subtitleMatchesSystemAppearance) }
    }

    /// Latest mapping of the system caption preferences. Refreshed when
    /// MediaAccessibility posts its settings-changed notification.
    var subtitleSystemAppearance: SubtitleAppearance = SystemCaptionAppearance.current()
    var subtitleSystemSelectionPreferences = SystemCaptionSelectionPreferences.current()

    /// The Silo appearance in effect on this device: its own while the
    /// device override is on, otherwise the profile's. Every appearance editor
    /// starts from this, so an edit never starts from a stale device copy.
    var subtitleAppearance: SubtitleAppearance {
        subtitleUsesDeviceAppearanceOverride ? deviceSubtitleAppearance : inheritedSubtitleAppearance
    }

    /// The appearance the player should actually render with.
    var effectiveSubtitleAppearance: SubtitleAppearance {
        subtitleMatchesSystemAppearance ? subtitleSystemAppearance : subtitleAppearance
    }

    /// Where this device's subtitles were moved to. Kept apart from the
    /// appearance, which other devices of the profile share.
    private(set) var subtitlePlace = SubtitlePlace() {
        didSet { cache(subtitlePlace.jsonString, for: Keys.subtitlePlace) }
    }

    /// The preset with this device's place over it. The device's own caption
    /// style has a place of its own.
    var subtitlePlacement: SubtitlePlacement {
        SubtitlePlacement(
            preset: effectiveSubtitleAppearance.position,
            place: subtitleMatchesSystemAppearance ? SubtitlePlace() : subtitlePlace
        )
    }

    /// Where a subtitle display edit (appearance or timing) is saved: this
    /// device only while its override is on, otherwise the profile.
    var subtitleDisplayWriteScope: PlayerSettingWriteScope {
        subtitleUsesDeviceAppearanceOverride ? .profileDevice : .profile
    }

    /// This device's own subtitle brightness (`profile_device`), used while
    /// ``subtitleUsesDeviceBrightnessOverride`` is on.
    private(set) var deviceSubtitleBrightness: SubtitleBrightness = .default {
        didSet { cache(deviceSubtitleBrightness.sanitized().jsonString, for: Keys.subtitleBrightness) }
    }

    /// The profile's subtitle brightness (or the contract default), which every
    /// device of the profile uses unless it keeps its own.
    private var inheritedSubtitleBrightness: SubtitleBrightness = .default {
        didSet { cache(inheritedSubtitleBrightness.sanitized().jsonString, for: Keys.inheritedSubtitleBrightness) }
    }

    /// Whether this device holds its own `playback.subtitle_brightness` value,
    /// tracked separately to read partial overrides left by earlier clients.
    private(set) var subtitleUsesDeviceBrightnessOverride: Bool = false {
        didSet { cache(subtitleUsesDeviceBrightnessOverride, for: Keys.subtitleUsesDeviceBrightnessOverride) }
    }

    /// The Silo subtitle brightness in effect on this device: its own while
    /// the brightness device override is on, otherwise the profile's.
    var subtitleBrightness: SubtitleBrightness {
        subtitleUsesDeviceBrightnessOverride ? deviceSubtitleBrightness : inheritedSubtitleBrightness
    }

    /// Effective subtitle brightness (10...100) for `range`. Strict "Use Device
    /// Settings": when matching OS caption settings, OS captions stay in full
    /// control at 100%.
    func effectiveSubtitleBrightness(for range: SubtitleDynamicRange) -> Int {
        subtitleMatchesSystemAppearance ? SubtitleBrightness.maxPercent : subtitleBrightness[range]
    }

    /// Where a subtitle brightness edit is saved: this device only while its
    /// brightness override is on, otherwise the profile.
    var subtitleBrightnessWriteScope: PlayerSettingWriteScope {
        subtitleUsesDeviceBrightnessOverride ? .profileDevice : .profile
    }

    private(set) var subtitleSyncMs: Int = 0 {
        didSet { cache(subtitleSyncMs, for: Keys.subtitleSyncMs) }
    }

    private(set) var playbackSpeed: Double = 1 {
        didSet { cache(playbackSpeed, for: Keys.playbackSpeed) }
    }

    private(set) var videoGravity: VideoGravity = .fit {
        didSet { cache(videoGravity.rawValue, for: Keys.videoGravity) }
    }

    private(set) var playerOrientationMode: PlayerOrientationMode = .landscapeLocked {
        didSet { cache(playerOrientationMode.rawValue, for: Keys.playerOrientationMode) }
    }

    private(set) var autoPlayNextEpisode: Bool = true {
        didSet { cache(autoPlayNextEpisode, for: Keys.autoPlayNextEpisode) }
    }

    private(set) var nextUpPromptSeconds: Int = 30 {
        didSet { cache(nextUpPromptSeconds, for: Keys.nextUpPromptSeconds) }
    }

    /// `playback.next_up_enabled` as this device last knew it. The player reads
    /// ``showsNextUp``, which keeps Next Up on where the server predates it.
    private(set) var nextUpEnabled: Bool = true {
        didSet { cache(nextUpEnabled, for: Keys.nextUpEnabled) }
    }

    /// A cached On can describe the picker while offline, but it cannot
    /// authorize unattended playback after a missing or failed read.
    private(set) var nextUpChoiceKnown = false

    /// A countdown can wait for a read in progress, but a failed read ends it.
    var checkingNextUpChoice: Bool {
        !nextUpChoiceKnown && (latestRefreshRunning || discardReadsInFlight > 0)
    }

    private var discardReadsInFlight = 0

    /// Episodes that may auto-play in a row before Next Up waits for the
    /// viewer. Client-local in the settings contract; 0 never waits.
    private(set) var stillWatchingThreshold: Int = PlayerSettings.defaultStillWatchingThreshold {
        didSet { cache(stillWatchingThreshold, for: Keys.stillWatchingThreshold) }
    }

    /// Synced keys this device holds its own `profile_device` value for.
    ///
    /// Read from each resolved row's scope, and kept current by the setters
    /// and clears below so the settings screens can tell "this device's own
    /// value" from "the value it inherits" without waiting for a round trip.
    /// Cached per scope like the values themselves, so an offline launch
    /// shows the same answer the last refresh did.
    private(set) var deviceOverriddenKeys: Set<SettingKey> {
        didSet {
            defaults.set(
                deviceOverriddenKeys.map(\.rawValue).sorted(),
                forKey: Self.cacheKey(Keys.deviceOverriddenKeys)
            )
        }
    }

    private let defaults: UserDefaults

    /// Set while ``applyCachedSettingsForCurrentScope()`` loads the cache.
    ///
    /// Every property above persists itself when set, and loading a key the
    /// store does not hold assigns its fallback default. Written back, that
    /// default would look like a value this device stored, and the one-time
    /// legacy import would push it to the server as a device override that
    /// hides the profile's own value.
    @ObservationIgnored private var isLoadingCache = false

    // Defer encoding subtitle appearance and brightness until a write is needed.
    private func cache(_ value: @autoclosure () -> Any, for key: String) {
        guard !isLoadingCache else { return }
        defaults.set(value(), forKey: Self.cacheKey(key))
    }

    /// Monotonic counter bumped on every local subtitle-brightness write or
    /// override-mode change so an in-flight refresh that started before an
    /// edit settled cannot paint the pre-edit brightness back over it.
    @ObservationIgnored private var subtitleBrightnessMutationGeneration: UInt64 = 0

    /// Debounced writer for the canonical settings API. Owns the queue, the
    /// retry schedule and the held changes; see PlayerSettingsFlusher.swift.
    private let flusher: PlayerSettingsFlusher

    /// The active settings scope, as ``currentScopeIdentifier`` reports it.
    /// Injectable so tests can change scope while a read is in flight.
    @ObservationIgnored private let scopeIdentifier: () -> String?

    /// Device settings whose latest change ran out of automatic retries. The
    /// change stays on this device and is not sent again until the user
    /// retries or discards it (owner decision D4).
    private(set) var heldDeviceSettingKeys: [SettingKey] = []

    /// Set when the server definitively refused a device setting change.
    /// The change was dropped; the settings screen says so once.
    private(set) var rejectedDeviceSettingChange = false

    /// Counts moves, resets and presets of the subtitles that were undone
    /// because the server refused them; the player says so for each.
    private(set) var subtitlePlaceFailures = 0
    private(set) var subtitlePlaceFailureMessage = LocalizedStringResource.playerSubtitlesMoveSaveFailed

    /// Designated initializer, non-private so tests can build an instance with
    /// an isolated `UserDefaults` and a fake transport rather than reaching for
    /// the singleton (which would leak state between tests and hit the
    /// network).
    init(
        defaults: UserDefaults = .standard,
        flusher: PlayerSettingsFlusher = PlayerSettingsFlusher(),
        scopeIdentifier: @escaping () -> String? = { PlayerSettings.currentScopeIdentifier }
    ) {
        self.defaults = defaults
        self.flusher = flusher
        self.scopeIdentifier = scopeIdentifier
        // No `register(defaults:)`: every read below supplies its own
        // fallback, and a registered value is indistinguishable from a stored
        // one. The legacy import must only see values this device stored.

        deviceOverriddenKeys = Self.cachedOverriddenKeys(defaults)
        applyCachedSettingsForCurrentScope(initializing: true)

        flusher.observeHeldKeys { [weak self] keys in
            Task { @MainActor in self?.heldDeviceSettingKeys = keys }
        }
        flusher.observeRejections { [weak self] key in
            Task { @MainActor in
                self?.rejectedDeviceSettingChange = true
                guard key == .subtitlePlace || key == .subtitleAppearance else { return }
                await self?.undoRefusedSubtitlePlacement()
            }
        }

        NotificationCenter.default.addObserver(
            forName: SystemCaptionAppearance.settingsChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshSubtitleSystemAppearance()
        }
    }

    /// Re-read the system caption preferences. Idempotent; also called by
    /// the player when the system posts a settings-changed notification so
    /// re-application never races this class's own observer.
    func refreshSubtitleSystemAppearance() {
        subtitleSystemAppearance = SystemCaptionAppearance.current()
        subtitleSystemSelectionPreferences = SystemCaptionSelectionPreferences.current()
    }

    /// The connected server's manifest revision, as last reported by a batched
    /// effective-values read. `nil` until this scope's refresh succeeds.
    ///
    /// Mirrors ``PlayerSettingsFlusher/knownManifestRevision`` so settings
    /// screens can observe it; the flusher's copy is the one that decides what
    /// a write carries (see ``SettingKey/revisionGatedMembers``).
    private(set) var knownManifestRevision: Int?

    /// The settings scope ``knownManifestRevision`` was read for ("" when no
    /// scope was active), or nil when no revision is known.
    private var manifestRevisionScopeID: String?
    /// Last scope and time of a `refreshFromServer()` whose every read
    /// answered, so repeat playback starts can reuse fresh cached settings
    /// without blocking. Monotonic, so a wall-clock change cannot keep a
    /// stamp fresh.
    private var lastRefreshedScopeID: String?
    private var lastRefreshedAt: ContinuousClock.Instant?
    /// Bumped by every `refreshFromServer()`. Only the newest refresh may
    /// apply what it read or stamp freshness, so an older one that finishes
    /// later cannot overwrite or vouch for a newer one's partial results.
    private var refreshGeneration = 0
    /// The newest refresh and the scope it started in. Kept after it finishes
    /// so a refresh it superseded can return its answer.
    private var latestRefresh: (scopeID: String, task: Task<RefreshResult, Never>)?
    private var latestRefreshRunning = false

    /// Default freshness window for startup settings reads.
    static let startupRefreshFreshnessWindow: TimeInterval = 300

    /// The server's settings answered that `playback.buffering_quality_mode`
    /// is not a key they define. Such a server plays `always`, so the player
    /// uses the default and Settings hides the row. Decided by the key, not
    /// the manifest revision, and kept per scope until a read answers the key,
    /// so a switch back to that server or profile, or a launch offline,
    /// remembers it.
    private(set) var serverLacksBufferingQualityMode = false {
        didSet { cache(serverLacksBufferingQualityMode, for: Keys.bufferingQualityModeUndefined) }
    }

    /// Extra seconds a live channel starts behind live, 0 for none. The server
    /// applies them when a channel starts; nothing here plays by them.
    private(set) var liveBufferSeconds = 0 {
        didSet { cache(liveBufferSeconds, for: Keys.liveBufferSeconds) }
    }
    /// Without a value of its own this device follows the profile's, as last
    /// seen, and not the server's default.
    private(set) var liveBufferFollowsProfile = false {
        didSet { cache(liveBufferFollowsProfile, for: Keys.liveBufferFollowsProfile) }
    }
    /// Whether the player draws a virtual channel's logo over its picture.
    /// Off until this scope's server has said so, and so not cached: a viewer
    /// who turned logos off to spare their screen sees none because the
    /// setting could not be read.
    private(set) var showsChannelLogos = false

    /// Whether to offer the subtitle text opacity control. Hidden only when the
    /// server is known to predate the member: such a server never receives it,
    /// so the choice would not survive the next refresh.
    var offersSubtitleTextOpacity: Bool {
        guard let knownManifestRevision else { return true }
        return knownManifestRevision >= SettingKey.subtitleTextOpacityRevision
    }

    /// The preset to show as chosen, whatever the device's caption style says.
    var chosenSubtitlePreset: SubtitlePositionPreset? {
        subtitlePlace.isMoved ? nil : subtitleAppearance.position
    }

    /// Whether subtitles can be moved: only once the server is known to store
    /// this device's place for them.
    var offersSubtitlePlace: Bool {
        guard let knownManifestRevision else { return false }
        return SettingKey.subtitlePlace.isServed(atRevision: knownManifestRevision)
    }

    /// Whether Show Next Up offers Off: once the server is known to store
    /// `playback.next_up_enabled`, and while this device's last choice is Off
    /// and the revision is not known yet, so that choice can be changed.
    var offersNextUpOff: Bool {
        guard let knownManifestRevision else { return !nextUpEnabled }
        return SettingKey.nextUpEnabled.isServed(atRevision: knownManifestRevision)
    }

    /// Whether the player shows Next Up. Off applies only where the server
    /// stores it; until the revision is known this device's last choice stands.
    var showsNextUp: Bool {
        if nextUpEnabled { return true }
        guard let knownManifestRevision else { return false }
        return !SettingKey.nextUpEnabled.isServed(atRevision: knownManifestRevision)
    }

    /// Whether to offer per-dynamic-range subtitle brightness controls. Hidden
    /// only when the server is known to predate manifest revision 32.
    var offersSubtitleBrightness: Bool {
        guard let knownManifestRevision else { return true }
        return SettingKey.playbackSubtitleBrightness.isServed(atRevision: knownManifestRevision)
    }

    @MainActor
    func invalidateRemoteSettings() {
        lastRefreshedAt = nil
        refreshGeneration &+= 1
        // Until the coalesced reread starts, the only handle here belongs
        // to the obsolete reader. It must never await itself.
        latestRefresh = nil
        latestRefreshRunning = false
    }

    /// Reuses recently fetched settings for the active scope when no local
    /// writes or one-time migrations are owed; otherwise performs a full
    /// server refresh.
    @discardableResult
    @MainActor
    func refreshFromServerIfStale(maxAge: TimeInterval = PlayerSettings.startupRefreshFreshnessWindow) async -> RefreshResult {
        let refreshScopeID = scopeIdentifier() ?? ""
        // A refresh already under way for this scope is the read this Play
        // needs; wait for it rather than starting a second one.
        if latestRefreshRunning, let latestRefresh, latestRefresh.scopeID == refreshScopeID {
            _ = await latestRefresh.task.value
        }
        if !refreshScopeID.isEmpty,
           (scopeIdentifier() ?? "") == refreshScopeID,
           refreshScopeID == lastRefreshedScopeID,
           let lastRefreshedAt,
           ContinuousClock.now - lastRefreshedAt < .seconds(maxAge),
           !flusher.hasPendingWrites,
           !flusher.hasRevisionGatedWrites,
           isMigrationComplete(for: refreshScopeID) {
            return .refreshed
        }
        return await refreshFromServer()
    }

    /// Pull every synced setting from the server and adopt it.
    ///
    /// One batched call: the server resolves every key in
    /// `playerDeviceSettingKeys` in a single store read, and asking per key
    /// would be one round trip per key on every app launch, profile switch and
    /// settings-screen open.
    @discardableResult
    @MainActor
    func refreshFromServer() async -> RefreshResult {
        nextUpChoiceKnown = false
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { @MainActor in
            let result = await self.performRefresh(generation: generation)
            if self.refreshGeneration == generation {
                self.latestRefreshRunning = false
            }
            return result
        }
        latestRefresh = (scopeIdentifier() ?? "", task)
        latestRefreshRunning = true
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @MainActor
    private func performRefresh(generation: Int) async -> RefreshResult {
        // This instance survives server and profile switches, so a revision
        // confirmed for the previous scope must not leak into the next one.
        // Until this scope's read records its own, a write whose payload
        // depends on the revision waits in the queue rather than being sent
        // with a guess — including through the pending-writes flush below.
        // The same scope keeps its revision, so a refresh that fails offline
        // does not hold every later subtitle appearance write.
        let refreshScopeID = scopeIdentifier() ?? ""
        if refreshScopeID != manifestRevisionScopeID {
            flusher.forgetManifestRevision()
            knownManifestRevision = nil
            manifestRevisionScopeID = nil
            showsChannelLogos = false
        }

        // Capture the pre-contract values before applying the normalized cache
        // for this scope. That normalization intentionally turns a compound
        // legacy quality id into a bare resolution and would otherwise erase
        // the bitrate half before migration can preserve it.
        let legacySnapshot = legacySnapshot()
        applyCachedSettingsForCurrentScope()
        // A refresh that starts retires the stamp until it completes: the live
        // values are now this scope's cache, and if any read below fails,
        // neither this scope nor one the device switches back to may count as
        // fresh.
        lastRefreshedScopeID = nil
        lastRefreshedAt = nil
        // Anything a previous run left owed is picked up before the effective
        // read, so an edit that never reached the server is *sent* rather than
        // being overwritten below by the stale value it was meant to replace.
        // Deliberately here rather than only in the flusher's init: the queue
        // is partitioned by (server, profile, device), and the app-wide
        // instance is built long before any of those are known.
        flusher.restorePendingWrites()
        await flushPendingDeviceSettings()

        let scopeID = scopeIdentifier()
        let writesAtStart = flusher.settingsWriteRevision
        let brightnessMutationGenAtStart = subtitleBrightnessMutationGeneration

        do {
            let response = try await flusher.effectiveValues(keys: SettingKey.playerReadSettings)
            guard generation == refreshGeneration else {
                guard let latestRefresh, latestRefresh.scopeID == refreshScopeID else { return .unavailable }
                return await latestRefresh.task.value
            }
            knownManifestRevision = flusher.knownManifestRevision
            // The read goes to whichever scope is active when it is sent. If the
            // scope changed while this refresh awaited, the revision belongs to
            // that other scope, so it is not kept for this one.
            let scopeUnchanged = (scopeIdentifier() ?? "") == refreshScopeID
            manifestRevisionScopeID = knownManifestRevision != nil && scopeUnchanged ? refreshScopeID : nil
            var effectiveByKey = response.byKey
            // A failed gated, buffering, or brightness read keeps this
            // device's values for those keys. Fetch independent follow-ups
            // concurrently.
            async let gatedTask = revisionGatedValues(atRevision: response.revision)
            async let bufferingTask = bufferingQualityValues()
            async let brightnessTask = subtitleBrightnessValues(atRevision: response.revision)
            async let channelTask = channelValues(atRevision: response.revision)
            let gatedRead = try? await gatedTask
            let gated = gatedRead ?? [:]
            let buffering = await bufferingTask
            let brightnessRead = try? await brightnessTask
            let brightness = brightnessRead ?? [:]
            let brightnessReadFresh = brightnessRead != nil
                && subtitleBrightnessMutationGeneration == brightnessMutationGenAtStart
            // Only a refresh whose every read answered cleanly may let the next
            // Play skip its own.
            var readEverything = gatedRead != nil && brightnessReadFresh
            if case .unread = buffering { readEverything = false }
            let channels = await channelTask
            if case .unread = channels { readEverything = false }
            // Applying caches under the scope active now. If it changed while
            // any read awaited, no response belongs to it, so nothing is
            // adopted; that scope's own refresh paints its values.
            guard (scopeIdentifier() ?? "") == refreshScopeID else { return .unavailable }
            // A newer refresh started while this one awaited; its reads are the
            // ones to apply, so this caller gets its answer.
            if generation != refreshGeneration {
                guard let latestRefresh, latestRefresh.scopeID == refreshScopeID else { return .unavailable }
                return await latestRefresh.task.value
            }
            effectiveByKey.merge(gated) { _, value in value }
            effectiveByKey.merge(adopt(buffering) ?? [:]) { _, bufferingValue in bufferingValue }
            effectiveByKey.merge(adoptChannelSettings(channels) ?? [:]) { _, value in value }
            if brightnessReadFresh {
                effectiveByKey.merge(brightness) { _, brightnessValue in brightnessValue }
            }
            if let place = gated[.subtitlePlace] {
                flusher.confirmSubtitlePlace(place.value, ifSettingsWriteRevision: writesAtStart)
            }
            if let style = effectiveByKey[.subtitleAppearance] {
                flusher.confirmSubtitleStyle(style.value, scope: style.scope == .profileDevice ? .profileDevice : .profile,
                                             ifSettingsWriteRevision: writesAtStart)
            }
            let effective = overlaying(flusher.unsettledScopedValues(), on: effectiveByKey)
            // Check after the overlay: a write that settled during the read
            // may be absent from both the old answer and the queue.
            if flusher.settingsWriteRevision != writesAtStart {
                return await refreshFromServer()
            }
            applyEffectiveSettings(
                effective,
                subtitleBrightnessReadSucceeded: brightnessReadFresh
            )

            if let scopeID, !isMigrationComplete(for: scopeID) {
                let imported = await importLegacySettingsIfNeeded(
                    scopeID: scopeID,
                    legacySnapshot: legacySnapshot,
                    effectiveByKey: effective,
                    subtitleBrightnessReadSucceeded: brightnessReadFresh
                )
                if imported {
                    // Migration just pushed this device's legacy values; skip
                    // a second effective read and only drain the queue.
                    await flushPendingDeviceSettings()
                    markMigrationComplete(for: scopeID)
                }
            }
            // A write that waited because it was made while the revision was
            // unknown can go now. Only after the migration, whose "is anything
            // owed" check must still see it as unsettled.
            if flusher.hasRevisionGatedWrites {
                await flushPendingDeviceSettings()
            }
            if await clearLeftoverDeviceSubtitleOffsetIfNeeded(scopeID: refreshScopeID) {
                // Repaint with the offset this device now inherits. The clear
                // is decided once per scope, so this does not recurse again,
                // and the repaint's own reads decide whether it is fresh.
                return await refreshFromServer()
            }
            if readEverything, generation == refreshGeneration,
               !refreshScopeID.isEmpty, (scopeIdentifier() ?? "") == refreshScopeID {
                lastRefreshedScopeID = refreshScopeID
                lastRefreshedAt = ContinuousClock.now
            }
            return .refreshed
        } catch SettingsAPIError.serverUpgradeRequired {
            return .serverUpgradeRequired
        } catch {
            // Keep using the last cached values when offline.
            return .unavailable
        }
    }

    /// The key groups read only once the server reports the revision that
    /// added them: the cellular pair (where this platform offers it), Show Next
    /// Up Off and the subtitle place.
    private static var revisionGatedSettings: [[SettingKey]] {
        (offersCellularQuality ? [SettingKey.playerCellularQualitySettings] : [])
            + [SettingKey.playerNextUpSettings, SettingKey.playerSubtitlePlaceSettings]
    }

    /// The rows of every ``revisionGatedSettings`` group a server at
    /// `revision` serves in full, in one batch kept apart from the main read,
    /// since a server rejects a batch that names a key it does not know. A
    /// missing row keeps this device's own value (see
    /// ``applyEffectiveSettings(_:)``).
    @MainActor
    private func revisionGatedValues(atRevision revision: Int) async throws -> [SettingKey: EffectiveSettingValue] {
        let keys = Self.revisionGatedSettings
            .filter { group in group.allSatisfy { $0.isServed(atRevision: revision) } }
            .flatMap { $0 }
        guard !keys.isEmpty else { return [:] }
        return try await flusher.effectiveValues(keys: keys).byKey.filter { keys.contains($0.key) }
    }

    /// `playback.subtitle_brightness`'s row, read in a rev-32 gated batch so
    /// servers older than revision 32 never reject `playerReadSettings`.
    @MainActor
    private func subtitleBrightnessValues(atRevision revision: Int) async throws -> [SettingKey: EffectiveSettingValue] {
        let keys = SettingKey.playerSubtitleBrightnessSettings
        guard keys.allSatisfy({ $0.isServed(atRevision: revision) }) else {
            return [:]
        }
        return try await flusher.effectiveValues(keys: keys).byKey.filter { keys.contains($0.key) }
    }

    /// What reading a key in a batch of its own found.
    private enum SingleSettingRead {
        /// The server defines the key; its row, if it sent one.
        case served([SettingKey: EffectiveSettingValue])
        /// The server's settings do not define the key.
        case notDefined
        /// The read failed for another reason, which says nothing either way.
        case unread
    }

    /// `playback.buffering_quality_mode`'s row, read in its own batch for the
    /// same reason as the cellular pair. Asked of every server rather than
    /// gated on the manifest revision: whether the server has the setting is
    /// decided by whether it knows the key. A missing row keeps this device's
    /// own value.
    @MainActor
    private func bufferingQualityValues() async -> SingleSettingRead {
        await values(of: SettingKey.playerBufferingQualitySettings)
    }

    @MainActor
    private func channelValues(atRevision revision: Int) async -> SingleSettingRead {
        let keys = SettingKey.playerChannelSettings
        guard keys.allSatisfy({ $0.isServed(atRevision: revision) }) else { return .notDefined }
        return await values(of: keys)
    }

    @MainActor
    private func values(of keys: [SettingKey]) async -> SingleSettingRead {
        do {
            return .served(try await flusher.effectiveValues(keys: keys).byKey.filter { keys.contains($0.key) })
        } catch let error as SettingsAPIError where error.isUnknownKeyAnswer {
            return .notDefined
        } catch {
            return .unread
        }
    }

    /// Records whether the server has the setting, and returns its rows to
    /// apply: none where it has no setting, nil when the read failed.
    @MainActor
    private func adopt(_ read: SingleSettingRead) -> [SettingKey: EffectiveSettingValue]? {
        switch read {
        case .served(let rows):
            serverLacksBufferingQualityMode = false
            return rows
        case .notDefined:
            serverLacksBufferingQualityMode = true
            return [:]
        case .unread:
            return nil
        }
    }

    /// The same for the TV channel settings.
    @MainActor
    private func adoptChannelSettings(_ read: SingleSettingRead) -> [SettingKey: EffectiveSettingValue]? {
        switch read {
        case .served(let rows):
            if let row = rows[.liveBuffer], row.scope != .profileDevice {
                liveBufferFollowsProfile = row.scope == .profile
            }
            return rows
        case .notDefined:
            liveBufferSeconds = 0
            liveBufferFollowsProfile = false
            showsChannelLogos = false
            deviceOverriddenKeys.subtract(SettingKey.playerChannelSettings)
            // Kept, a profile edit would overwrite a newer one once the server
            // is upgraded.
            flusher.forgetPendingWrite(for: .channelLogos)
            return [:]
        case .unread:
            return nil
        }
    }

    /// Set the quality from a shared preset; the settings screens set each
    /// axis on its own. A preset names both axes, so both are written:
    /// leaving a stale cap behind would keep throttling a tier the user just
    /// widened, which is also why uncapped is an explicit JSON null.
    func setQualityPreset(_ preset: SiloQualityPreset) {
        setQualityResolution(preset.resolution)
        setMaxBitrateKbps(preset.bitrateKbps)
    }

    /// The Resolution picker: writes only `playback.preferred_quality`, so the
    /// bitrate cap keeps following wherever it comes from (this device's own
    /// value or the profile's), as on the web.
    func setQualityResolution(_ resolution: String) {
        preferredQualityResolution = SiloQualityPresets.normalizeResolution(resolution)
        enqueueDeviceValue(.preferredQuality, value: .string(preferredQualityResolution))
    }

    /// The Maximum Bitrate picker: writes only `playback.max_bitrate_kbps`.
    /// "No limit" (nil) is an explicit JSON null, so it holds over a cap the
    /// profile sets; "Use Profile Setting" is the way back to that cap.
    func setMaxBitrateKbps(_ bitrateKbps: Int?) {
        maxBitrateKbps = bitrateKbps.flatMap { $0 > 0 ? $0 : nil }
        enqueueDeviceValue(.maxBitrateKbps, value: maxBitrateKbps.map { .int($0) } ?? .null)
    }

    /// Set the cellular pair from a shared preset. Saved at the same scope as
    /// the main pair; against a server older than revision 20 the flusher
    /// keeps it on this device until the server serves the keys.
    func setCellularQualityPreset(_ preset: SiloQualityPreset) {
        cellularQualityResolution = SiloQualityPresets.normalizeResolution(preset.resolution)
        cellularMaxBitrateKbps = preset.bitrateKbps.flatMap { $0 > 0 ? $0 : nil }
        enqueueDeviceValue(.cellularPreferredQuality, value: .string(cellularQualityResolution))
        enqueueDeviceValue(
            .cellularMaxBitrateKbps,
            value: cellularMaxBitrateKbps.map { .int($0) } ?? .null
        )
    }

    /// The empty string is not a value this device stores: it clears the
    /// device's own language so the profile's applies again. Settings stores
    /// "Original language" as `x-silo-original` instead, since a null device
    /// row means no preference to a server before manifest revision 35. The
    /// language the profile resolves to is only known once the clear lands;
    /// ``useProfileSetting(_:)`` reads it.
    func setAudioLanguage(_ value: String) {
        audioLanguage = value
        if value.isEmpty {
            enqueueDeviceClear(.audioLanguage)
        } else {
            enqueueDeviceValue(.audioLanguage, value: .string(value))
        }
    }

    /// Writes only the enum, never the deprecated boolean beside it.
    ///
    /// The server mirrors the pair at write time, and its boolean -> enum
    /// direction is lossy (`false` means `ask`): sending both would let the
    /// boolean's mirror land second and rewrite a `never` the viewer just chose.
    func setIntroSkipMode(_ mode: IntroSkipMode) {
        introSkipMode = mode
        enqueueDeviceValue(.introSkipMode, value: .string(mode.wireValue))
    }

    /// Saved for this device like ``setIntroSkipMode(_:)``. Settings offers it
    /// only where the server has the setting.
    func setBufferingQualityMode(_ mode: BufferingQualityMode) {
        // A picker opened before the read that found no setting stores nothing.
        guard !serverLacksBufferingQualityMode else { return }
        bufferingQualityMode = mode
        enqueueDeviceValue(.bufferingQualityMode, value: .string(mode.wireValue))
    }

    /// Saved for this device. It counts from the next channel start.
    func setLiveBufferSeconds(_ seconds: Int) {
        liveBufferSeconds = seconds
        enqueueDeviceValue(.liveBuffer, value: .int(seconds))
    }

    /// Saved for the profile, so it reaches the viewer's other devices.
    func setShowsChannelLogos(_ enabled: Bool) {
        showsChannelLogos = enabled
        enqueueProfileValue(.channelLogos, value: .bool(enabled))
    }

    func setAutoSkipCredits(_ enabled: Bool) {
        autoSkipCredits = enabled
        enqueueDeviceValue(.autoSkipCredits, value: .bool(enabled))
    }

    func setAutoSkipRecap(_ enabled: Bool) {
        autoSkipRecap = enabled
        enqueueDeviceValue(.autoSkipRecap, value: .bool(enabled))
    }

    func setAutoPlayNextEpisode(_ enabled: Bool) {
        autoPlayNextEpisode = enabled
        enqueueDeviceValue(.autoPlayNext, value: .bool(enabled))
    }

    /// Writes the combined Next Episode control (`Auto-play | Ask | Off`).
    /// Leaves `playback.next_up_prompt_seconds` untouched (keeping 30s default).
    func setNextEpisodeMode(_ mode: NextEpisodeMode) {
        switch mode {
        case .autoPlay:
            if knownManifestRevision == nil || offersNextUpOff { setNextUpEnabled(true) }
            setAutoPlayNextEpisode(true)
        case .ask:
            if knownManifestRevision == nil || offersNextUpOff { setNextUpEnabled(true) }
            setAutoPlayNextEpisode(false)
        case .off:
            guard offersNextUpOff else { return }
            setNextUpEnabled(false)
            setAutoPlayNextEpisode(false)
        }
    }

    func setStillWatchingThreshold(_ threshold: Int) {
        stillWatchingThreshold = Self.clampStillWatchingThreshold(threshold)
    }

    /// Saved for this device with the timing. Settings offers Off only where
    /// the server stores it (``offersNextUpOff``).
    func setNextUpEnabled(_ enabled: Bool) {
        // Turning Next Up back on always goes through; the flusher holds it
        // until the server is known to serve the key.
        guard enabled || offersNextUpOff else { return }
        nextUpEnabled = enabled
        nextUpChoiceKnown = true
        enqueueDeviceValue(.nextUpEnabled, value: .bool(enabled))
    }

    func setNextUpPromptSeconds(_ seconds: Int) {
        let normalized = Self.clampNextUpPromptSeconds(seconds)
        nextUpPromptSeconds = normalized
        enqueueDeviceValue(.nextUpPromptSeconds, value: .int(normalized))
    }

    func setHDREnabled(_ enabled: Bool) {
        hdrEnabled = enabled
        enqueueDeviceValue(.hdrEnabled, value: .bool(enabled))
    }

    func setDolbyVisionEnabled(_ enabled: Bool) {
        dolbyVisionEnabled = enabled
        enqueueDeviceValue(.dolbyVisionEnabled, value: .bool(enabled))
    }

    func setSeekCacheEnabled(_ enabled: Bool) {
        seekCacheEnabled = enabled
        enqueueDeviceValue(.seekCacheEnabled, value: .bool(enabled))
    }

    /// Choose the bridge Aether uses for non-stream-copyable audio codecs.
    /// Purely local — there is no contract key to enqueue.
    func setLosslessAudioEnabled(_ enabled: Bool) {
        losslessAudioEnabled = enabled
    }

    /// Choose whether video playback survives leaving the app. Purely local —
    /// there is no contract key to enqueue.
    func setBackgroundPlaybackEnabled(_ enabled: Bool) {
        backgroundPlaybackEnabled = enabled
    }

    /// Effective forward buffer segments passed to Aether. Preserves the
    /// 4-segment behavior for migrated or explicitly chosen `.minimal` mode.
    var effectiveForwardBufferSegments: Int {
        if let segments = bufferAhead.forwardBufferSegments {
            return segments
        }
        return seekCacheEnabled ? Int.max : 4
    }

    /// True when either subtitle appearance or brightness is currently scoped
    /// to this device only.
    var subtitleUsesDeviceOverride: Bool {
        subtitleUsesDeviceAppearanceOverride || subtitleUsesDeviceBrightnessOverride
    }

    /// The choices offered by the combined Next Episode control.
    var availableNextEpisodeModes: [NextEpisodeMode] {
        offersNextUpOff ? [.autoPlay, .ask, .off] : [.autoPlay, .ask]
    }

    /// Combined Next Episode state derived from `showsNextUp` and `autoPlayNextEpisode`.
    var nextEpisodeMode: NextEpisodeMode {
        if !showsNextUp { return .off }
        return autoPlayNextEpisode ? .autoPlay : .ask
    }

    /// True when this device overrides either `playback.auto_play_next` or Next Up keys.
    var hasNextEpisodeDeviceOverride: Bool {
        hasDeviceOverride(.autoPlayNext) || hasDeviceOverride(.nextUpPrompt)
    }

    /// True when this device holds at least one Playback override that
    /// "Reset playback for this device" will clear.
    var hasPlaybackDeviceOverrides: Bool {
        SettingKey.playbackResetKeys.contains { deviceOverriddenKeys.contains($0) }
    }

    /// Choose how far ahead Aether buffers. Purely local — there is no contract
    /// key to enqueue. Moving away from Minimal also clears a legacy
    /// `seekCacheEnabled == false` so Automatic doesn't stay stuck at 4 segments.
    func setBufferAhead(_ mode: BufferAheadMode) {
        bufferAhead = mode
        if mode != .minimal && !seekCacheEnabled {
            setSeekCacheEnabled(true)
        }
    }

    /// Choose the deinterlacer for interlaced sources. Purely local — there is
    /// no contract key to enqueue.
    func setDeinterlaceMode(_ mode: DeinterlacePreference) {
        deinterlaceMode = mode
    }

    /// Choose whether TrueHD Atmos and DTS:X keep their heights. Purely local —
    /// there is no contract key to enqueue.
    func setTrueHDAtmosEnabled(_ enabled: Bool) {
        trueHDAtmosEnabled = enabled
    }

    /// Choose the hardware deinterlacer's output cadence. Purely local — there
    /// is no contract key to enqueue.
    func setDeinterlaceFieldRate(_ rate: DeinterlaceFieldRatePreference) {
        deinterlaceFieldRate = rate
    }

    func setPlaybackSpeed(_ rate: Double) {
        let normalized = Self.clampPlaybackSpeed(rate)
        playbackSpeed = normalized
        enqueueDeviceValue(.playbackSpeed, value: .double(normalized))
    }

    func setVideoGravity(_ gravity: VideoGravity) {
        videoGravity = gravity
        enqueueDeviceValue(.videoGravity, value: .string(gravity.rawValue))
    }

    func setPlayerOrientationMode(_ mode: PlayerOrientationMode) {
        playerOrientationMode = mode
        enqueueDeviceValue(.orientationMode, value: .string(mode.rawValue))
    }

    /// Saved like the appearance: for the profile, unless this device keeps
    /// its own subtitle display settings. A server older than manifest
    /// revision 19 only stores the offset per device, so there it stays a
    /// device value; while the revision is unknown the flusher decides at send
    /// time.
    func setSubtitleSyncMs(_ milliseconds: Int) {
        ensureUnifiedSubtitleDeviceOverrideIfPartiallyActive()
        subtitleSyncMs = max(-10000, min(milliseconds, 10000))
        let value = SettingJSONValue.int(subtitleSyncMs)
        if subtitleDisplayWriteScope == .profileDevice || !serverAcceptsProfileScope(for: .subtitleSyncMs) {
            enqueueDeviceValue(.subtitleSyncMs, value: value)
        } else {
            enqueueProfileValue(.subtitleSyncMs, value: value)
        }
    }

    /// Applies an appearance edit and queues it for the server; the flusher's
    /// debounce sends it. `setSubtitleAppearance(_:)` is this plus an
    /// immediate flush.
    ///
    /// Saved for the profile, so it follows the profile to every device,
    /// unless this device keeps its own appearance (the device override is
    /// on), in which case only this device's value changes.
    func stageSubtitleAppearance(_ appearance: SubtitleAppearance) {
        stageSubtitleAppearance(appearance, clearingPlace: false)
    }

    private func stageSubtitleAppearance(_ appearance: SubtitleAppearance, clearingPlace: Bool) {
        let shownPreset = subtitleAppearance.position
        prepareSubtitleStyleChange()
        ensureUnifiedSubtitleDeviceOverrideIfPartiallyActive()
        var sanitized = appearance.sanitized()
        // The edit started from what was shown, which may have been refused.
        if sanitized.position == shownPreset { sanitized.position = subtitleAppearance.position }
        // A manual edit takes over from the system-matching source.
        subtitleMatchesSystemAppearance = false
        if subtitleUsesDeviceAppearanceOverride {
            deviceSubtitleAppearance = sanitized
        } else {
            inheritedSubtitleAppearance = sanitized
        }
        enqueueSubtitleAppearance(sanitized, scope: subtitleDisplayWriteScope, clearingPlace: clearingPlace)
    }

    /// Picks a preset, the current one included. It takes the text back from
    /// where this device moved it, unless `keepsPlace`: pictures and live
    /// captions only have presets, so a choice made for them says nothing
    /// about moved text.
    @MainActor
    func stageSubtitlePreset(_ preset: SubtitlePositionPreset, keepsPlace: Bool = false) {
        var next = subtitleAppearance
        next.position = preset
        if keepsPlace {
            if next != subtitleAppearance { stageSubtitleAppearance(next) }
            return
        }
        prepareSubtitlePlaceChange(failure: .playerSubtitlesMoveClearFailed)
        subtitlePlace = SubtitlePlace()
        deviceOverriddenKeys.remove(.subtitlePlace)
        stageSubtitleAppearance(next, clearingPlace: true)
    }

    /// Moves subtitles on this device. The queue saves the last of a run of
    /// moves once it pauses; leaving the control that moves them should flush
    /// at once.
    @MainActor
    func updateSubtitlePlace(_ mutate: (inout SubtitlePlace) -> Void) {
        guard offersSubtitlePlace else { return }
        // Before the read, or the axis left alone would keep a refused place.
        prepareSubtitlePlaceChange()
        var next = subtitlePlace
        mutate(&next)
        guard next != subtitlePlace else { return }
        subtitlePlace = next
        if next.isMoved {
            enqueueDeviceValue(.subtitlePlace, value: next.json)
        } else {
            enqueueDeviceClear(.subtitlePlace)
        }
    }

    /// Takes the text back to the preset. Also clears a place this device
    /// does not know of, such as a stored `null`.
    @MainActor
    func resetSubtitlePlace() {
        prepareSubtitlePlaceChange(failure: .playerSubtitlesMoveResetFailed)
        subtitlePlace = SubtitlePlace()
        enqueueDeviceClear(.subtitlePlace)
    }

    @MainActor
    private func prepareSubtitlePlaceChange(failure: LocalizedStringResource = .playerSubtitlesMoveSaveFailed) {
        // A refusal not yet handled belongs to the change before this one.
        restoreRefusedSubtitlePlacement()
        subtitlePlaceFailureMessage = failure
        flusher.noteSubtitlePlace(subtitlePlace.json)
    }

    /// Puts subtitles back where the server has them, and their preset. A
    /// newer change on its way stands or falls by itself. True when only the
    /// server knows for certain what it holds.
    @discardableResult
    private func restoreRefusedSubtitlePlacement() -> Bool {
        let styles = flusher.takeRefusedSubtitlePreset()
        let place = flusher.takeRefusedSubtitlePlace()
        guard styles != nil || place != nil else { return false }
        if let styles {
            subtitlePlaceFailureMessage = .playerSubtitlesMoveSaveFailed
            let presets = styles.compactMapValues { try? $0.decoded(as: SubtitleAppearance.self).position }
            if let preset = presets[.profile] { inheritedSubtitleAppearance.position = preset }
            if let preset = presets[.profileDevice] ?? presets[.profile] { deviceSubtitleAppearance.position = preset }
        }
        if let place { subtitlePlace = SubtitlePlace(json: place) }
        subtitlePlaceFailures += 1
        return styles != nil
            || subtitlePlaceFailureMessage.key == LocalizedStringResource.playerSubtitlesMoveClearFailed.key
    }

    /// Before a new subtitle style: it must not start from a refused preset.
    private func prepareSubtitleStyleChange() {
        restoreRefusedSubtitlePlacement()
        var styles: [PlayerSettingWriteScope: SubtitleAppearance] = [.profile: inheritedSubtitleAppearance]
        if subtitleUsesDeviceAppearanceOverride { styles[.profileDevice] = deviceSubtitleAppearance }
        flusher.noteSubtitleStyles(styles.compactMapValues { try? SettingJSONValue.encoding($0) })
    }

    @MainActor
    private func undoRefusedSubtitlePlacement() async {
        if restoreRefusedSubtitlePlacement() { await refreshFromServer() }
    }

    @MainActor
    func setSubtitleAppearance(_ appearance: SubtitleAppearance) async {
        stageSubtitleAppearance(appearance)
        await flushPendingDeviceSettings()
    }

    /// Applies a subtitle brightness edit and queues it for the server; the
    /// flusher's debounce sends it. `setSubtitleBrightness(_:)` is this plus
    /// an immediate flush.
    ///
    /// Saved for the profile unless this device keeps its own brightness
    /// override (`subtitleUsesDeviceBrightnessOverride`).
    func stageSubtitleBrightness(_ brightness: SubtitleBrightness) {
        ensureUnifiedSubtitleDeviceOverrideIfPartiallyActive()
        let sanitized = brightness.sanitized()
        subtitleBrightnessMutationGeneration &+= 1
        subtitleMatchesSystemAppearance = false
        if subtitleUsesDeviceBrightnessOverride {
            deviceSubtitleBrightness = sanitized
        } else {
            inheritedSubtitleBrightness = sanitized
        }
        enqueueSubtitleBrightness(sanitized, scope: subtitleBrightnessWriteScope)
    }

    @MainActor
    func setSubtitleBrightness(_ brightness: SubtitleBrightness) async {
        stageSubtitleBrightness(brightness)
        await flushPendingDeviceSettings()
    }

    /// Toggle mirroring the device's Subtitles & Captioning accessibility
    /// preferences. Purely local; the saved Silo appearance is untouched
    /// so switching back restores it.
    func setSubtitleMatchesSystemAppearance(_ enabled: Bool) {
        guard enabled != subtitleMatchesSystemAppearance else { return }
        if enabled {
            subtitleSystemAppearance = SystemCaptionAppearance.current()
            subtitleSystemSelectionPreferences = SystemCaptionSelectionPreferences.current()
        }
        subtitleMatchesSystemAppearance = enabled
    }

    /// Unified "This device only" switch for subtitle style, timing, and
    /// brightness.
    ///
    /// - Turning On seeds `profile_device` from the complete effective
    ///   appearance and timing, plus (when supported at rev 32+) the complete
    ///   `{sdr, hdr, dolbyVision}` brightness object.
    /// - Turning Off deletes `profile_device` rows for appearance, brightness,
    ///   and `player.subtitle_sync_ms`, then reconciles from the server.
    @MainActor
    func setUnifiedSubtitleDeviceOverrideEnabled(_ enabled: Bool) async {
        prepareSubtitleStyleChange()
        if enabled {
            let currentAppearance = subtitleAppearance.sanitized()
            deviceSubtitleAppearance = currentAppearance
            subtitleUsesDeviceAppearanceOverride = true
            enqueueSubtitleAppearance(currentAppearance, scope: .profileDevice)
            if serverAcceptsProfileScope(for: .subtitleSyncMs) {
                enqueueDeviceValue(.subtitleSyncMs, value: .int(subtitleSyncMs))
            }

            if offersSubtitleBrightness {
                let currentBrightness = subtitleBrightness.sanitized()
                subtitleBrightnessMutationGeneration &+= 1
                deviceSubtitleBrightness = currentBrightness
                subtitleUsesDeviceBrightnessOverride = true
                enqueueSubtitleBrightness(currentBrightness, scope: .profileDevice)
            }
            await flushPendingDeviceSettings()
            return
        }

        subtitleUsesDeviceAppearanceOverride = false
        subtitleUsesDeviceBrightnessOverride = false
        subtitleBrightnessMutationGeneration &+= 1

        var cleared: [SettingKey] = [.subtitleAppearance]
        if offersSubtitleBrightness {
            cleared.append(.subtitleBrightness)
        }
        let clearsOffset = serverAcceptsProfileScope(for: .subtitleSyncMs)
        if clearsOffset {
            cleared.append(.subtitleSyncMs)
        }
        if let scopeID = scopeIdentifier() {
            retireMigration(of: cleared, for: scopeID)
        }
        enqueueDeviceClear(.subtitleAppearance)
        if offersSubtitleBrightness {
            enqueueDeviceClear(.subtitleBrightness)
        }
        if clearsOffset {
            deviceOverriddenKeys.remove(.subtitleSyncMs)
            flusher.enqueueDelete(.subtitleSyncMs, onlyWhereProfileScoped: true)
        }
        await flushPendingDeviceSettings()
        await refreshFromServer()
    }

    /// Older clients could override only one part of subtitle display.
    /// A new edit keeps the other fields on this device too.
    private func ensureUnifiedSubtitleDeviceOverrideIfPartiallyActive() {
        guard subtitleUsesDeviceOverride else { return }
        if !deviceOverriddenKeys.contains(.subtitleSyncMs), serverAcceptsProfileScope(for: .subtitleSyncMs) {
            enqueueDeviceValue(.subtitleSyncMs, value: .int(subtitleSyncMs))
        }
        if !subtitleUsesDeviceAppearanceOverride {
            let current = inheritedSubtitleAppearance.sanitized()
            deviceSubtitleAppearance = current
            subtitleUsesDeviceAppearanceOverride = true
            enqueueSubtitleAppearance(current, scope: .profileDevice)
        }
        if offersSubtitleBrightness && !subtitleUsesDeviceBrightnessOverride {
            let current = inheritedSubtitleBrightness.sanitized()
            subtitleBrightnessMutationGeneration &+= 1
            deviceSubtitleBrightness = current
            subtitleUsesDeviceBrightnessOverride = true
            enqueueSubtitleBrightness(current, scope: .profileDevice)
        }
    }

    /// Resets subtitle appearance and (when supported) subtitle brightness
    /// to their contract defaults at the active subtitle write scope.
    @MainActor
    func resetSubtitleStyle() async {
        stageSubtitleAppearance(.default)
        if offersSubtitleBrightness {
            stageSubtitleBrightness(.default)
        }
        await flushPendingDeviceSettings()
    }

    /// Clear a subtitle offset an older build left on this device, once per
    /// settings scope. Those builds saved every Delay change as this device's
    /// own value without turning the device override on, so on a server that
    /// stores the offset per profile it kept hiding the profile's offset while
    /// the screen said the profile's applied. A device that keeps its own
    /// subtitle settings (the override is on) keeps its offset.
    ///
    /// Decided only from a read of a revision 19 or later server for this
    /// scope. The clear goes through the journal like any other, so a failed
    /// request is retried, and a newer offset edit replaces it. Returns true
    /// when the clear reached the server.
    @MainActor
    private func clearLeftoverDeviceSubtitleOffsetIfNeeded(scopeID: String) async -> Bool {
        let doneKey = Self.leftoverSubtitleOffsetClearKey(for: scopeID)
        guard !defaults.bool(forKey: doneKey),
              (scopeIdentifier() ?? "") == scopeID,
              manifestRevisionScopeID == scopeID,
              let knownManifestRevision,
              SettingKey.subtitleSyncMs.acceptsProfileScope(atRevision: knownManifestRevision) else {
            return false
        }
        // The one-time import may still push this device's legacy values;
        // decide after it has run.
        if let currentScope = scopeIdentifier(), !isMigrationComplete(for: currentScope) {
            return false
        }
        // A timing write still owed can be an older build's device offset
        // that lands later; decide once it has settled.
        guard !flusher.unsettledKeys.contains(.subtitleSyncMs) else {
            return false
        }
        defaults.set(true, forKey: doneKey)
        guard !subtitleUsesDeviceOverride,
              deviceOverriddenKeys.contains(.subtitleSyncMs) else {
            return false
        }
        // Gated on the revision when sent, like the override switch's clear:
        // a retry after a relaunch must not delete the only offset a server
        // rolled back below revision 19 keeps.
        deviceOverriddenKeys.remove(.subtitleSyncMs)
        flusher.enqueueDelete(.subtitleSyncMs, onlyWhereProfileScoped: true)
        await flushPendingDeviceSettings()
        return !flusher.unsettledKeys.contains(.subtitleSyncMs)
    }

    private static func leftoverSubtitleOffsetClearKey(for scopeID: String) -> String {
        "player.leftoverDeviceSubtitleOffsetCleared.\(scopeID)"
    }

    /// Whether the server is known to reject `key` at `profile` scope. An
    /// unknown revision counts as accepting: the flusher holds the write until
    /// the revision is known and falls back to the device row then.
    private func serverAcceptsProfileScope(for key: SettingKey) -> Bool {
        guard let knownManifestRevision else { return true }
        return key.acceptsProfileScope(atRevision: knownManifestRevision)
    }

    /// Whether this device holds its own value for `setting`, rather than
    /// inheriting the profile's (or the contract default when the profile has
    /// none).
    func hasDeviceOverride(_ setting: ProfileBackedPlaybackSetting) -> Bool {
        setting.keys.contains { deviceOverriddenKeys.contains($0) }
    }

    /// How many settings "Use Profile Settings" would change: each setting
    /// this device holds its own value for (the cellular pair's two keys
    /// count once), plus each device-only preference away from its default.
    var deviceChangedSettingCount: Int {
        let overridden = Set(deviceOverriddenKeys.map { key -> SettingKey in
            switch key {
            case .cellularMaxBitrateKbps: return .cellularPreferredQuality
            case .nextUpEnabled: return .nextUpPromptSeconds
            default: return key
            }
        })
        return overridden.count + changedDeviceLocalPreferenceCount
    }

    /// Whether "Use Profile Settings" would reset something the profile has
    /// no value for — a device-only synced key or a local preference — which
    /// goes back to its default rather than to a profile value.
    var deviceChangesIncludeDeviceOnlySettings: Bool {
        let profileBacked = Set(
            ProfileBackedPlaybackSetting.allCases.flatMap(\.keys)
                + SettingKey.playerFollowedSettings
                + SettingKey.playerSubtitleBrightnessSettings
        )
        return changedDeviceLocalPreferenceCount > 0
            || deviceOverriddenKeys.contains { !profileBacked.contains($0) }
    }

    private var changedDeviceLocalPreferenceCount: Int {
        [
            !losslessAudioEnabled,
            !backgroundPlaybackEnabled,
            bufferAhead != .automatic,
            !channelMatchFrameRate,
            !channelMatchDynamicRange,
            channelLogoHDRBrightness != Self.defaultChannelLogoHDRBrightness,
            deinterlaceMode != .automatic,
            deinterlaceFieldRate != .deviceDefault,
            // A build without the object-audio components hides this setting.
            AetherObjectAudioPolicy.isAvailable && !trueHDAtmosEnabled,
            stillWatchingThreshold != Self.defaultStillWatchingThreshold,
        ].filter { $0 }.count
    }

    /// Clear this device's own value for one setting so the profile's applies
    /// again, then read back the value it now inherits.
    ///
    /// The clears go through the same scoped queue as every other edit, so
    /// offline they wait in this (server, profile, device) partition and are
    /// sent by the next flush for it — never onto a profile switched to in
    /// the meantime. Until the read succeeds the row keeps showing the last
    /// known value; it no longer counts as this device's own.
    @MainActor
    func useProfileSetting(_ setting: ProfileBackedPlaybackSetting) async {
        // The refresh below may be this scope's first successful one. Its
        // one-time import would then push the cached value of the very key
        // just cleared straight back as a device override, so these keys are
        // retired from it. The rest of the scope's import stays pending.
        if let scopeID = scopeIdentifier() {
            retireMigration(of: setting.keys, for: scopeID)
        }
        for key in setting.keys {
            enqueueDeviceClear(key)
        }
        if setting == .cellularQuality {
            resetCellularQualityWhereNotServed()
        }
        await flushPendingDeviceSettings()
        await refreshFromServer()
    }

    /// A server older than revision 20 has no profile value for the cellular
    /// pair to read back, so clearing this device's value leaves the contract
    /// default. A newer server's refresh paints the profile's value instead.
    private func resetCellularQualityWhereNotServed() {
        guard let knownManifestRevision,
              knownManifestRevision < SettingKey.cellularQualityRevision else { return }
        cellularQualityResolution = Self.defaultCellularQuality.resolution
        cellularMaxBitrateKbps = Self.defaultCellularQuality.bitrateKbps
    }

    /// Queue this device's own value for `key`.
    private func enqueueDeviceValue(_ key: SettingKey, value: SettingJSONValue, clearingSubtitlePlace: Bool = false) {
        deviceOverriddenKeys.insert(key)
        flusher.enqueue(key, value: value, clearingSubtitlePlace: clearingSubtitlePlace)
    }

    /// Queue the profile's value for `key`. A value this device holds for the
    /// key would keep hiding it here, so that is deleted in the same write.
    ///
    /// Always, not only when ``deviceOverriddenKeys`` lists the key: that set
    /// is only as fresh as the last refresh, and an edit made before one (an
    /// offline launch, a reinstall) cannot see a device value already on the
    /// server. The flusher treats "no device value" as success.
    private func enqueueProfileValue(_ key: SettingKey, value: SettingJSONValue, clearingSubtitlePlace: Bool = false) {
        deviceOverriddenKeys.remove(key)
        // An unfinished one-time import must not later bring back this
        // device's older cached value as a device value over this edit.
        if let scopeID = scopeIdentifier() {
            retireMigration(of: [key], for: scopeID)
        }
        flusher.enqueue(key, value: value, scope: .profile, clearingDeviceValue: true,
                        clearingSubtitlePlace: clearingSubtitlePlace)
    }

    /// Queue clearing this device's own value for `key`, so it inherits again.
    private func enqueueDeviceClear(_ key: SettingKey) {
        deviceOverriddenKeys.remove(key)
        flusher.enqueueDelete(key)
    }

    // Adopting a profile write. The onboarding tour stores these at profile
    // scope, so the server already has them; these methods only update the
    // local value and deliberately queue nothing. Enqueueing would write a
    // `profile_device` override that pins this device to the value and shadows
    // later changes to the profile row. An edit this device owns goes through
    // the matching `setX` instead.

    /// Normalizes the pair the same way ``setQualityPreset(_:)`` does.
    func adoptProfileQuality(resolution: String, bitrateKbps: Int?) {
        preferredQualityResolution = SiloQualityPresets.normalizeResolution(resolution)
        maxBitrateKbps = bitrateKbps.flatMap { $0 > 0 ? $0 : nil }
    }

    func adoptProfileIntroSkipMode(_ mode: IntroSkipMode) {
        introSkipMode = mode
    }

    func adoptProfileAutoSkipCredits(_ enabled: Bool) {
        autoSkipCredits = enabled
    }

    /// Clears only this device's Playback overrides (`SettingKey.playbackResetKeys`),
    /// leaving subtitle appearance, subtitle brightness, `player.subtitle_sync_ms`,
    /// playback speed, video gravity, orientation, and hardware/local toggles intact.
    @MainActor
    func resetPlaybackDeviceOverrides() async {
        let resetScopeID = scopeIdentifier()
        let keysToReset = SettingKey.playbackResetKeys
        if let resetScopeID {
            retireMigration(of: keysToReset, for: resetScopeID)
        }
        for key in keysToReset {
            enqueueDeviceClear(key)
        }
        if Self.offersCellularQuality {
            resetCellularQualityWhereNotServed()
        }
        await flushPendingDeviceSettings()
        if await refreshFromServer() == .serverUpgradeRequired {
            cachePlaybackContractDefaults(for: resetScopeID)
            if scopeIdentifier() == resetScopeID {
                applyCachedSettingsForCurrentScope()
            }
        }
    }

    /// Keep showing this device's own values for keys whose change has not
    /// reached the server (queued, failed or held): the server's answer does
    /// not have them yet, and painting it would silently undo the edit.
    private func overlaying(
        _ values: PlayerSettingsFlusher.ScopedValues,
        on effectiveByKey: [SettingKey: EffectiveSettingValue]
    ) -> [SettingKey: EffectiveSettingValue] {
        var merged = effectiveByKey
        for (key, unsettled) in values {
            // Painted at the scope it is being written to, so a pending
            // profile edit does not read as this device's own value.
            let scope = unsettled.scope.settingScope
            merged[key] = EffectiveSettingValue(
                key: key.rawValue,
                value: unsettled.value,
                source: .scope(scope),
                suggestedValues: effectiveByKey[key]?.suggestedValues,
                scope: scope
            )
        }
        return merged
    }

    /// "Discard held change": forget the held device setting changes and
    /// repaint what the server holds.
    ///
    /// Reads the server before dropping anything. Offline, the only copy of
    /// a held key on this device is the discarded value itself, so dropping
    /// the hold would leave playback using that value with nothing saying it
    /// is unsaved. The hold stays until the server can be reached. Returns
    /// false when the discard did not happen for that reason. The
    /// revision-gated keys (such as the cellular pair) are read
    /// too, where the server has them, so a discarded edit to one is
    /// repainted like any other; if only that read fails, the holds stay too.
    ///
    /// Each read answers for the scope (server and profile) active when it is
    /// sent, so a scope change while either awaits also returns false:
    /// nothing is discarded or applied under the new scope.
    @discardableResult
    @MainActor
    func discardHeldDeviceSettingChanges() async -> Bool {
        nextUpChoiceKnown = false
        discardReadsInFlight += 1
        defer { discardReadsInFlight -= 1 }
        let discardScopeID = scopeIdentifier()
        let writesAtStart = flusher.settingsWriteRevision
        let brightnessMutationGenAtStart = subtitleBrightnessMutationGeneration
        let response: EffectiveSettingValuesResponse
        do {
            response = try await flusher.effectiveValues(keys: SettingKey.playerReadSettings)
        } catch SettingsAPIError.serverUpgradeRequired {
            guard scopeIdentifier() == discardScopeID else { return false }
            // The server stores no settings for this device at all, so the
            // local value is the only one there is.
            return flusher.discardHeldChanges(ifSettingsWriteRevision: writesAtStart) != nil
        } catch {
            return false
        }
        guard scopeIdentifier() == discardScopeID else { return false }
        knownManifestRevision = flusher.knownManifestRevision
        guard let gated = try? await revisionGatedValues(atRevision: response.revision) else {
            return false
        }
        let bufferingRead = await bufferingQualityValues()
        let channelRead = await channelValues(atRevision: response.revision)
        guard scopeIdentifier() == discardScopeID, let buffering = adopt(bufferingRead),
              let channels = adoptChannelSettings(channelRead) else {
            return false
        }
        guard let subtitleBrightness = try? await subtitleBrightnessValues(atRevision: response.revision),
              scopeIdentifier() == discardScopeID else {
            return false
        }
        let brightnessReadFresh = subtitleBrightnessMutationGeneration == brightnessMutationGenAtStart
        guard let remaining = flusher.discardHeldChanges(
            excluding: brightnessReadFresh ? [] : [.subtitleBrightness],
            ifSettingsWriteRevision: writesAtStart
        ) else { return false }
        var merged = response.byKey
            .merging(gated) { _, value in value }
            .merging(buffering) { _, bufferingValue in bufferingValue }
            .merging(channels) { _, value in value }
        if brightnessReadFresh {
            merged.merge(subtitleBrightness) { _, brightnessValue in brightnessValue }
        }
        applyEffectiveSettings(
            overlaying(remaining, on: merged),
            subtitleBrightnessReadSucceeded: brightnessReadFresh
        )
        return true
    }

    /// Send the held device setting changes again with a fresh retry budget.
    @MainActor
    func retryHeldDeviceSettingChanges() async {
        await flusher.retryHeldChanges()
    }

    @MainActor
    func dismissDeviceSettingRejection() {
        rejectedDeviceSettingChange = false
    }

    /// Send everything queued and wait for it.
    ///
    /// The debounce exists to coalesce a *user* dragging a control; a caller
    /// that explicitly asks to flush (leaving the player, switching profile,
    /// resetting) has already decided the edit is final, so this bypasses the
    /// window rather than waiting it out.
    @MainActor
    func flushPendingDeviceSettings() async {
        await flusher.flushNow()
    }

    /// Encode the appearance as the contract's object type.
    ///
    /// `playback.subtitle_appearance` is a JSON object on the wire, not the
    /// stringified JSON the legacy string-only registry stored. Encoding goes
    /// through ``SettingJSONValue/encoding(_:)`` so the value's own camelCase
    /// keys (`fontSize`, `backgroundOpacity`) reach the server verbatim.
    /// Members an older server does not know are removed by the flusher at
    /// send time, not here (see ``SettingKey/revisionGatedMembers``).
    private func enqueueSubtitleAppearance(
        _ appearance: SubtitleAppearance, scope: PlayerSettingWriteScope, clearingPlace: Bool = false
    ) {
        guard let value = try? SettingJSONValue.encoding(appearance) else {
            // Unreachable for a struct of scalars, and dropping the write is
            // the right failure: the server would reject a value that cannot
            // be encoded, and the local value is already applied.
            return
        }
        switch scope {
        case .profile: enqueueProfileValue(.subtitleAppearance, value: value, clearingSubtitlePlace: clearingPlace)
        case .profileDevice: enqueueDeviceValue(.subtitleAppearance, value: value, clearingSubtitlePlace: clearingPlace)
        }
    }

    private func enqueueSubtitleBrightness(_ brightness: SubtitleBrightness, scope: PlayerSettingWriteScope) {
        guard let value = try? SettingJSONValue.encoding(brightness.sanitized()) else {
            return
        }
        switch scope {
        case .profile: enqueueProfileValue(.subtitleBrightness, value: value)
        case .profileDevice: enqueueDeviceValue(.subtitleBrightness, value: value)
        }
    }

    /// Adopt a batched resolution from the server.
    ///
    /// Every fallback here is the value the generated contract declares. The
    /// server sends a row for every key it knows, including ones nobody has
    /// stored a value for (`source == "default"`), so a fallback is reached
    /// only when the row is missing entirely — a server whose contract predates
    /// this key.
    private func applyEffectiveSettings(
        _ effectiveByKey: [SettingKey: EffectiveSettingValue],
        subtitleBrightnessReadSucceeded: Bool = true
    ) {
        // Adopted as the pair the server actually stores, not as a tier id.
        // Round-tripping through this client's ladder here would quantize a
        // web- or Android-authored pair onto the nearest Apple rung and then
        // write that back on the next edit, so a 1080p/6 Mbps choice made on
        // the web would decay into Apple's 720p High the first time this
        // client touched any quality control.
        preferredQualityResolution = SiloQualityPresets.normalizeResolution(
            effectiveByKey[.preferredQuality]?.value.stringValue
        )
        maxBitrateKbps = effectiveByKey[.maxBitrateKbps]?.value.intValue.flatMap {
            $0 > 0 ? $0 : nil
        }
        // The cellular pair has rows only when its own read ran (see
        // ``revisionGatedValues(atRevision:)``) or a change is still owed.
        // Without one this device keeps its value, which is the only copy on
        // a server older than revision 20.
        if let entry = effectiveByKey[.cellularPreferredQuality] {
            cellularQualityResolution = SiloQualityPresets.normalizeResolution(entry.value.stringValue)
        }
        if let entry = effectiveByKey[.cellularMaxBitrateKbps] {
            cellularMaxBitrateKbps = entry.value.intValue.flatMap { $0 > 0 ? $0 : nil }
        }
        // A nullable language tag: JSON null is "no preference", which this
        // client spells as the empty string.
        audioLanguage = effectiveByKey[.audioLanguage]?.value.stringValue ?? ""
        audioLanguageSuggestions = effectiveByKey[.audioLanguage]?.suggestedValues ?? []
        introSkipMode = IntroSkipMode(
            wireValue: effectiveByKey[.introSkipMode]?.value.stringValue
        ) ?? .default
        // Like the cellular pair: a row only from its own read or an owed
        // change, and without one this device keeps its value. A server
        // without the setting plays the default.
        if serverLacksBufferingQualityMode {
            bufferingQualityMode = .default
        } else if let entry = effectiveByKey[.bufferingQualityMode] {
            bufferingQualityMode = BufferingQualityMode(wireValue: entry.value.stringValue) ?? .default
        }
        if let entry = effectiveByKey[.liveBuffer] { liveBufferSeconds = entry.value.intValue ?? 0 }
        if let entry = effectiveByKey[.channelLogos] { showsChannelLogos = entry.value.boolValue ?? false }
        autoSkipCredits = effectiveBool(.autoSkipCredits, in: effectiveByKey, default: false)
        autoSkipRecap = effectiveBool(.autoSkipRecap, in: effectiveByKey, default: false)
        autoPlayNextEpisode = effectiveBool(.autoPlayNext, in: effectiveByKey, default: true)
        nextUpPromptSeconds = Self.clampNextUpPromptSeconds(
            effectiveByKey[.nextUpPromptSeconds]?.value.intValue ?? 30
        )
        let serverLacksNextUp = knownManifestRevision.map {
            !SettingKey.nextUpEnabled.isServed(atRevision: $0)
        } ?? false
        // A confirmed downgrade retires cached Off, including on relaunch.
        // A failed read leaves the last choice visible but stops auto-play.
        let enabled = serverLacksNextUp ? true : effectiveByKey[.nextUpEnabled]?.value.boolValue
        if let enabled { nextUpEnabled = enabled }
        nextUpChoiceKnown = enabled != nil
        hdrEnabled = effectiveBool(.hdrEnabled, in: effectiveByKey, default: true)
        dolbyVisionEnabled = effectiveBool(.dolbyVisionEnabled, in: effectiveByKey, default: true)
        seekCacheEnabled = effectiveBool(.seekCacheEnabled, in: effectiveByKey, default: true)
        migrateLegacySeekCacheToBufferAheadIfNeeded()
        playbackSpeed = Self.clampPlaybackSpeed(
            effectiveByKey[.playbackSpeed]?.value.doubleValue ?? 1.0
        )
        subtitleSyncMs = effectiveByKey[.subtitleSyncMs]?.value.intValue ?? 0
        videoGravity = VideoGravity(
            rawValue: effectiveByKey[.videoGravity]?.value.stringValue ?? VideoGravity.fit.rawValue
        ) ?? .fit
        playerOrientationMode = PlayerOrientationMode(
            rawValue: effectiveByKey[.orientationMode]?.value.stringValue
                ?? PlayerOrientationMode.landscapeLocked.rawValue
        ) ?? .landscapeLocked

        applyEffectiveSubtitleAppearance(effectiveByKey[.subtitleAppearance])
        applyEffectiveSubtitlePlace(effectiveByKey[.subtitlePlace])
        applyEffectiveSubtitleBrightness(
            effectiveByKey[.subtitleBrightness],
            readSucceeded: subtitleBrightnessReadSucceeded
        )

        // A clear still on its way has not reached the server, whose answer
        // therefore still shows the device value being removed.
        let clearing = flusher.unsettledClears
        // A revision-gated, buffering, or brightness key with no row keeps what this
        // device last knew, like its value above, unless the server doesn't
        // define it: then this device has no value of its own there.
        var unreadGated = Set(
            SettingKey.playerCellularQualitySettings
                + SettingKey.playerBufferingQualitySettings
                + SettingKey.playerNextUpSettings
                + SettingKey.playerSubtitlePlaceSettings
                + SettingKey.playerSubtitleBrightnessSettings
                + SettingKey.playerChannelSettings
        ).subtracting(effectiveByKey.keys)
        if serverLacksBufferingQualityMode {
            unreadGated.subtract(SettingKey.playerBufferingQualitySettings)
        }
        if knownManifestRevision != nil, !offersSubtitlePlace {
            unreadGated.subtract(SettingKey.playerSubtitlePlaceSettings)
        }
        if !offersSubtitleBrightness || subtitleBrightnessReadSucceeded {
            unreadGated.subtract(SettingKey.playerSubtitleBrightnessSettings)
        }
        var overrides = Set(
            effectiveByKey.compactMap { key, entry in
                entry.scope == .profileDevice && !clearing.contains(key) ? key : nil
            }
        ).union(deviceOverriddenKeys.intersection(unreadGated))
        if serverLacksNextUp {
            // A journaled Off can still be in the overlay after a downgrade.
            flusher.forgetPendingWrite(for: .nextUpEnabled)
            overrides.remove(.nextUpEnabled)
        }
        deviceOverriddenKeys = overrides
    }

    /// A missing row keeps the place this device shows, as a failed read does.
    private func applyEffectiveSubtitlePlace(_ entry: EffectiveSettingValue?) {
        if knownManifestRevision != nil, !offersSubtitlePlace {
            subtitlePlace = SubtitlePlace()
            // Moves made before the revision was known have nowhere to go.
            flusher.forgetPendingWrite(for: .subtitlePlace)
            return
        }
        // The answer still has the place a clear on its way is removing.
        guard let entry, !flusher.unsettledClears.contains(.subtitlePlace) else { return }
        subtitlePlace = SubtitlePlace(json: entry.value)
    }

    /// Split the resolved appearance between the device override and the
    /// inherited value. The resolved row's scope says whether it is a device
    /// override.
    private func applyEffectiveSubtitleAppearance(_ entry: EffectiveSettingValue?) {
        guard let entry else {
            subtitleUsesDeviceAppearanceOverride = false
            inheritedSubtitleAppearance = .default
            return
        }
        let hasDeviceOverride = entry.scope == .profileDevice
        if hasDeviceOverride && flusher.unsettledClears.contains(.subtitleAppearance) {
            // The answer still shows the device value a clear on its way is
            // removing, and says nothing about the profile's. The override
            // stays off, so the next edit goes to the profile as the user
            // chose rather than back onto this device.
            subtitleUsesDeviceAppearanceOverride = false
            return
        }
        subtitleUsesDeviceAppearanceOverride = hasDeviceOverride
        // A stored appearance is a sparse override the schema merges over the
        // contract default, and SubtitleAppearance's decoder already fills each
        // absent property from `.default` — so a partial object round-trips
        // rather than resetting the properties it omits.
        let appearance = ((try? entry.value.decoded(as: SubtitleAppearance.self)) ?? .default).sanitized()
        if hasDeviceOverride {
            deviceSubtitleAppearance = appearance
        } else {
            inheritedSubtitleAppearance = appearance
        }
    }

    private func applyEffectiveSubtitleBrightness(_ entry: EffectiveSettingValue?, readSucceeded: Bool) {
        if !offersSubtitleBrightness {
            subtitleUsesDeviceBrightnessOverride = false
            inheritedSubtitleBrightness = .default
            // An edit made before the revision was known can't be seen or undone here any more.
            flusher.forgetPendingWrite(for: .subtitleBrightness)
            return
        }
        guard let entry else {
            if readSucceeded {
                subtitleUsesDeviceBrightnessOverride = false
                inheritedSubtitleBrightness = .default
            }
            return
        }
        guard readSucceeded || flusher.unsettledKeys.contains(.subtitleBrightness) else {
            return
        }
        let hasDeviceOverride = entry.scope == .profileDevice
        if hasDeviceOverride && flusher.unsettledClears.contains(.subtitleBrightness) {
            subtitleUsesDeviceBrightnessOverride = false
            return
        }
        subtitleUsesDeviceBrightnessOverride = hasDeviceOverride
        let brightness = ((try? entry.value.decoded(as: SubtitleBrightness.self)) ?? .default).sanitized()
        if hasDeviceOverride {
            deviceSubtitleBrightness = brightness
        } else {
            inheritedSubtitleBrightness = brightness
        }
    }

    /// A bool from a resolved row; falls back only when the server sent no row
    /// (a typed `false` is a real value).
    private func effectiveBool(
        _ key: SettingKey,
        in effectiveByKey: [SettingKey: EffectiveSettingValue],
        default fallback: Bool
    ) -> Bool {
        effectiveByKey[key]?.value.boolValue ?? fallback
    }

    /// The values this device actually stored, as the contract's typed JSON.
    ///
    /// Read once at the top of a refresh, before the server's answer is
    /// applied, so the one-time migration can tell a value this device has
    /// always held from one the server just handed back.
    ///
    /// Only keys present in the store appear. A key that was never stored has
    /// no legacy value to carry over; filling in this client's default for it
    /// would turn that default into a device override on the first refresh,
    /// hiding whatever the profile chose (a fresh install would pin every
    /// device to Auto quality and no audio language).
    ///
    /// The quality half is decomposed here for the same reason the setter
    /// decomposes it: a compound id like `1080p-high` is not a member of the
    /// contract's enum, so migrating it verbatim would be rejected forever.
    // Internal so the migration's lossless key coverage can be pinned by the
    // focused settings tests without reaching through a live server/profile.
    func legacySnapshot() -> [SettingKey: SettingJSONValue] {
        var snapshot: [SettingKey: SettingJSONValue] = [:]

        // Both spellings appear here: the unscoped key predates per-scope
        // caching, and either may still hold a compound tier id from a build
        // before the axes were stored separately. The shared axes conversion
        // reduces any of them to a contract member without losing its cap.
        let legacyQualityId = storedString(Keys.preferredQuality, unscopedFallback: true)
        if let legacyQualityId {
            snapshot[.preferredQuality] = .string(AppleQualityAxes.split(legacyQualityId).resolution)
        }
        // Builds before the contract stored Apple's compound rung id in the
        // quality key and had no companion bitrate key. Recover that rung's
        // cap only when no explicit axis exists; the separate key is always
        // authoritative once present. The two axes are one preference, so a
        // stored quality carries its bitrate half (uncapped is stored as the
        // key's absence) and neither half is imported without being stored.
        if legacyQualityId != nil || hasStoredValue(Keys.maxBitrateKbps) {
            let legacyBitrateKbps = Self.cachedMaxBitrateKbps(defaults)
                ?? legacyQualityId.flatMap { AppleQualityAxes.split($0).bitrateKbps }
            snapshot[.maxBitrateKbps] = legacyBitrateKbps.map { .int($0) } ?? .null
        }
        if let legacyAudioLanguage = storedString(Keys.audioLanguage, unscopedFallback: true) {
            // The legacy `original` is the contract's `x-silo-original`.
            snapshot[.audioLanguage] = legacyAudioLanguage.isEmpty
                ? .null
                : .string(PlaybackPrefSentinel.canonical(legacyAudioLanguage))
        }
        if hasStoredValue(Keys.introSkipMode) || hasStoredValue(Keys.autoSkipIntro) {
            snapshot[.introSkipMode] = .string(Self.cachedIntroSkipMode(defaults).wireValue)
        }
        if hasStoredValue(Keys.autoSkipCredits) {
            snapshot[.autoSkipCredits] = .bool(
                Self.cachedBool(defaults, key: Keys.autoSkipCredits, defaultValue: false)
            )
        }
        if hasStoredValue(Keys.autoPlayNextEpisode)
            || defaults.object(forKey: Keys.legacyAutoPlayNextEpisode) != nil {
            snapshot[.autoPlayNext] = .bool(
                Self.cachedBool(
                    defaults,
                    key: Keys.autoPlayNextEpisode,
                    legacyKey: Keys.legacyAutoPlayNextEpisode,
                    defaultValue: true
                )
            )
        }
        if hasStoredValue(Keys.nextUpPromptSeconds) {
            snapshot[.nextUpPromptSeconds] = .int(
                Self.clampNextUpPromptSeconds(
                    Self.cachedInt(defaults, key: Keys.nextUpPromptSeconds, defaultValue: 30)
                )
            )
        }
        if hasStoredValue(Keys.hdrEnabled) {
            snapshot[.hdrEnabled] = .bool(
                Self.cachedBool(defaults, key: Keys.hdrEnabled, defaultValue: true)
            )
        }
        if hasStoredValue(Keys.dolbyVisionEnabled) {
            snapshot[.dolbyVisionEnabled] = .bool(
                Self.cachedBool(defaults, key: Keys.dolbyVisionEnabled, defaultValue: true)
            )
        }
        if hasStoredValue(Keys.seekCacheEnabled) {
            snapshot[.seekCacheEnabled] = .bool(
                Self.cachedBool(defaults, key: Keys.seekCacheEnabled, defaultValue: true)
            )
        }
        if hasStoredValue(Keys.playbackSpeed) {
            snapshot[.playbackSpeed] = .double(
                Self.clampPlaybackSpeed(
                    Self.cachedDouble(defaults, key: Keys.playbackSpeed, defaultValue: 1.0)
                )
            )
        }
        if hasStoredValue(Keys.subtitleSyncMs) {
            snapshot[.subtitleSyncMs] = .int(defaults.integer(forKey: Self.cacheKey(Keys.subtitleSyncMs)))
        }
        if let videoGravity = storedString(Keys.videoGravity) {
            snapshot[.videoGravity] = .string(videoGravity)
        }
        if let orientationMode = storedString(Keys.playerOrientationMode) {
            snapshot[.orientationMode] = .string(orientationMode)
        }
        if let appearanceJSON = storedString(Keys.subtitleAppearance, unscopedFallback: true),
           let appearance = try? SettingJSONValue.encoding(SubtitleAppearance.decode(from: appearanceJSON)) {
            snapshot[.subtitleAppearance] = appearance
        }
        return snapshot
    }

    /// Whether the store holds a value for `baseKey` in the current scope.
    private func hasStoredValue(_ baseKey: String) -> Bool {
        defaults.object(forKey: Self.cacheKey(baseKey)) != nil
    }

    /// The stored string for `baseKey` in the current scope, or — when
    /// `unscopedFallback` is set — under the unscoped key that predates
    /// per-scope caching. Nil when neither was stored.
    private func storedString(_ baseKey: String, unscopedFallback: Bool = false) -> String? {
        defaults.string(forKey: Self.cacheKey(baseKey))
            ?? (unscopedFallback ? defaults.string(forKey: baseKey) : nil)
    }

    private func applyCachedSettingsForCurrentScope(initializing: Bool = false) {
        isLoadingCache = true
        defer { isLoadingCache = false }
        preferredQualityResolution = Self.cachedQualityResolution(defaults)
        maxBitrateKbps = Self.cachedMaxBitrateKbps(defaults)
        let cellular = Self.cachedCellularQuality(defaults)
        cellularQualityResolution = cellular.resolution
        cellularMaxBitrateKbps = cellular.bitrateKbps
        audioLanguage = defaults.string(forKey: Self.cacheKey(Keys.audioLanguage)) ?? ""
        introSkipMode = Self.cachedIntroSkipMode(defaults)
        bufferingQualityMode = Self.cachedBufferingQualityMode(defaults)
        serverLacksBufferingQualityMode = defaults.bool(forKey: Self.cacheKey(Keys.bufferingQualityModeUndefined))
        liveBufferSeconds = Self.cachedInt(defaults, key: Keys.liveBufferSeconds, defaultValue: 0)
        liveBufferFollowsProfile = defaults.bool(forKey: Self.cacheKey(Keys.liveBufferFollowsProfile))
        autoSkipCredits = Self.cachedBool(defaults, key: Keys.autoSkipCredits, defaultValue: false)
        autoSkipRecap = Self.cachedBool(defaults, key: Keys.autoSkipRecap, defaultValue: false)
        autoPlayNextEpisode = Self.cachedBool(
            defaults,
            key: Keys.autoPlayNextEpisode,
            legacyKey: Keys.legacyAutoPlayNextEpisode,
            defaultValue: true
        )
        nextUpPromptSeconds = Self.clampNextUpPromptSeconds(
            Self.cachedInt(defaults, key: Keys.nextUpPromptSeconds, defaultValue: 30)
        )
        nextUpEnabled = Self.cachedBool(defaults, key: Keys.nextUpEnabled, defaultValue: true)
        stillWatchingThreshold = Self.clampStillWatchingThreshold(
            Self.cachedInt(defaults, key: Keys.stillWatchingThreshold, defaultValue: Self.defaultStillWatchingThreshold)
        )
        hdrEnabled = Self.cachedBool(defaults, key: Keys.hdrEnabled, defaultValue: true)
        dolbyVisionEnabled = Self.cachedBool(defaults, key: Keys.dolbyVisionEnabled, defaultValue: true)
        seekCacheEnabled = Self.cachedBool(
            defaults,
            key: Keys.seekCacheEnabled,
            defaultValue: true
        )
        losslessAudioEnabled = Self.cachedBool(
            defaults,
            key: Keys.losslessAudioEnabled,
            defaultValue: true
        )
        backgroundPlaybackEnabled = Self.cachedBool(
            defaults,
            key: Keys.backgroundPlaybackEnabled,
            defaultValue: true
        )
        bufferAhead = cachedChoice(Keys.bufferAhead, default: .automatic)
        migrateLegacySeekCacheToBufferAheadIfNeeded()
        channelMatchFrameRate = Self.cachedBool(defaults, key: Keys.channelMatchFrameRate, defaultValue: true)
        channelMatchDynamicRange = Self.cachedBool(defaults, key: Keys.channelMatchDynamicRange, defaultValue: true)
        channelLogoHDRBrightness = Self.cachedInt(
            defaults, key: Keys.channelLogoHDRBrightness, defaultValue: Self.defaultChannelLogoHDRBrightness
        )
        deinterlaceMode = cachedChoice(Keys.deinterlaceMode, default: .automatic)
        deinterlaceFieldRate = cachedChoice(Keys.deinterlaceFieldRate, default: .deviceDefault)
        trueHDAtmosEnabled = Self.cachedBool(
            defaults,
            key: Keys.trueHDAtmosEnabled,
            defaultValue: true
        )
        // An initial read keeps the stored speed. Changing scope clamps it.
        let speed = Self.cachedDouble(defaults, key: Keys.playbackSpeed, defaultValue: 1.0)
        playbackSpeed = initializing ? speed : Self.clampPlaybackSpeed(speed)
        subtitleSyncMs = defaults.integer(forKey: Self.cacheKey(Keys.subtitleSyncMs))
        videoGravity = cachedChoice(Keys.videoGravity, default: .fit)
        playerOrientationMode = cachedChoice(Keys.playerOrientationMode, default: .landscapeLocked)
        subtitleUsesDeviceAppearanceOverride = Self.cachedBool(
            defaults,
            key: Keys.subtitleUsesDeviceAppearanceOverride,
            defaultValue: false
        )
        subtitleMatchesSystemAppearance = Self.cachedBool(
            defaults,
            key: Keys.subtitleMatchesSystemAppearance,
            defaultValue: false
        )
        deviceSubtitleAppearance = SubtitleAppearance.decode(from: defaults.string(forKey: Self.cacheKey(Keys.subtitleAppearance)))
        subtitlePlace = SubtitlePlace(jsonString: defaults.string(forKey: Self.cacheKey(Keys.subtitlePlace)))
        inheritedSubtitleAppearance = SubtitleAppearance.decode(
            from: defaults.string(forKey: Self.cacheKey(Keys.inheritedSubtitleAppearance))
        )
        subtitleUsesDeviceBrightnessOverride = Self.cachedBool(
            defaults,
            key: Keys.subtitleUsesDeviceBrightnessOverride,
            defaultValue: false
        )
        deviceSubtitleBrightness = SubtitleBrightness.decode(
            from: defaults.string(forKey: Self.cacheKey(Keys.subtitleBrightness))
        )
        inheritedSubtitleBrightness = SubtitleBrightness.decode(
            from: defaults.string(forKey: Self.cacheKey(Keys.inheritedSubtitleBrightness))
        )
        // The initial assignment skips didSet. On a scope change, write back
        // the resolved key set as before, including upgrades from older caches.
        if !initializing { deviceOverriddenKeys = Self.cachedOverriddenKeys(defaults) }
    }

    /// One-time push of this device's pre-contract local values to the server.
    ///
    /// Only for keys with nothing stored at `profile_device`: a value already
    /// there is either this device's own earlier write or a deliberate reset,
    /// and neither should be overwritten by whatever UserDefaults still holds.
    @MainActor
    // Internal for focused migration tests; callers still go through the
    // ordinary refresh path in production.
    func importLegacySettingsIfNeeded(
        scopeID: String,
        legacySnapshot: [SettingKey: SettingJSONValue],
        effectiveByKey: [SettingKey: EffectiveSettingValue],
        subtitleBrightnessReadSucceeded: Bool = true
    ) async -> Bool {
        var importedAny = false
        var locallyEffective = overlaying(flusher.unsettledScopedValues(), on: effectiveByKey)
        // A key with its own change still owed (a held one included) is the
        // user's newer choice; the legacy value must not replace it.
        let unsettled = flusher.unsettledKeys
        // Keys the user sent back to the profile's value before the import ran.
        let retired = retiredMigrationKeys(for: scopeID)

        for key in SettingKey.playerDeviceSettings where !unsettled.contains(key) && !retired.contains(key) {
            guard let legacyValue = legacySnapshot[key] else { continue }
            // A stored "" audio language is "no preference", which is not a
            // device value: importing it as JSON null would pin "no
            // preference" here and hide the profile's language.
            if key == .audioLanguage, case .null = legacyValue { continue }
            guard let entry = effectiveByKey[key], entry.scope != .profileDevice else { continue }
            // Nothing to migrate when the resolved value already equals what
            // this device holds — typed comparison now, so `1` and `1.0` are
            // not two different values the way their strings were. Compared as
            // the server would store it: an older server's answer cannot carry
            // a member it does not know, so that member is no difference.
            let comparable = flusher.knownManifestRevision.map {
                key.wireValue(legacyValue, forServerRevision: $0)
            } ?? legacyValue
            if comparable.isSemanticallyEquivalent(to: entry.value) {
                continue
            }
            flusher.enqueue(key, value: legacyValue)
            if !entry.constrained {
                // Reflect only the rows selected for import. This happens
                // before the first await so a later user edit cannot be
                // overwritten, while constrained rows keep the policy-limited
                // effective value the server already returned.
                locallyEffective[key] = EffectiveSettingValue(
                    key: key.rawValue,
                    value: legacyValue,
                    source: .scope(.profileDevice),
                    suggestedValues: entry.suggestedValues,
                    scope: .profileDevice
                )
            }
            importedAny = true
        }

        if !importedAny {
            markMigrationComplete(for: scopeID)
            return false
        }

        applyEffectiveSettings(
            locallyEffective,
            subtitleBrightnessReadSucceeded: subtitleBrightnessReadSucceeded
        )
        await flushPendingDeviceSettings()
        // Only complete when every op drained. Anything still queued failed and
        // will be retried, and marking the migration done would strand it.
        return !flusher.hasPendingWrites
    }

    /// The (server, account, profile, device) this device's settings belong
    /// to. Profile IDs repeat across accounts on one server, so the account
    /// is part of it. Nil while no profile, or no account on the active
    /// server, is selected. The account that owns the server's data from
    /// before accounts takes over the old identifier's settings the first
    /// time it resolves its own (`adoptLegacyScope`).
    ///
    /// Non-private because the flusher's write journal partitions the persisted
    /// queue by it: a queued op restored after the user switched servers,
    /// accounts, or profiles would write the previous profile's choice onto
    /// the current one.
    static var currentScopeIdentifier: String? {
        let serverURL = ServerRegistry.shared.activeServerUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileID = AuthService.shared.profileId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceID = AppleDeviceIdentity.current.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverURL.isEmpty, !profileID.isEmpty, !deviceID.isEmpty,
              let serverId = ServerRegistry.activeServerIDSnapshot,
              let localAccountId = AccountScope.localAccountId(onServer: serverId) else {
            return nil
        }
        let scopeID = makeScopeIdentifier(
            serverURL: serverURL, localAccountId: localAccountId, profileID: profileID, deviceID: deviceID
        )
        adoptLegacyScopeOnce(
            legacyScopeIdentifier(serverURL: serverURL, profileID: profileID, deviceID: deviceID),
            into: scopeID,
            serverId: serverId,
            localAccountId: localAccountId
        )
        return scopeID
    }

    /// Base64 of `v2|<server URL>|<account>|<profile>|<device>`. No server
    /// URL is the version marker, so no identifier from before accounts
    /// (`legacyScopeIdentifier`) equals a new one.
    static func makeScopeIdentifier(serverURL: String, localAccountId: String, profileID: String, deviceID: String) -> String {
        let raw = "\(AccountScopedKeyAdoption.versionMarker)|\(serverURL)|\(localAccountId)|\(profileID)|\(deviceID)"
        return Data(raw.utf8).base64EncodedString()
    }

    /// Base64 of `<server URL>|<profile>|<device>`, the identifier from
    /// before accounts. Only adoption and purge read it.
    private static func legacyScopeIdentifier(serverURL: String, profileID: String, deviceID: String) -> String {
        Data("\(serverURL)|\(profileID)|\(deviceID)".utf8).base64EncodedString()
    }

    /// `old>new` identifier pairs adopted in this process: the scan in
    /// `adoptLegacyScope` runs once per pair.
    private static let adoptedLegacyScopes = Mutex<Set<String>>([])

    private static func adoptLegacyScopeOnce(_ legacyScopeID: String, into scopeID: String,
                                             serverId: String, localAccountId: String) {
        guard LegacyLocalDataOwner.localAccountId(forServer: serverId) == localAccountId else { return }
        // Claimed under the lock, moved outside it: a defaults change can
        // call back into `currentScopeIdentifier`.
        let claimed = adoptedLegacyScopes.withLock { $0.insert("\(legacyScopeID)>\(scopeID)").inserted }
        guard claimed else { return }
        adoptLegacyScope(legacyScopeID, into: scopeID, serverId: serverId, localAccountId: localAccountId,
                         defaults: .standard)
    }

    /// Moves what this device keeps under `legacyScopeID` (cached settings,
    /// the one-time import markers, and the queue of writes not yet sent)
    /// to `scopeID`, when `localAccountId` owns `serverId`'s data from
    /// before accounts. Like every account-keyed store
    /// (`AccountScopedKeyAdoption`), a value moves only into an empty key,
    /// and the old key is deleted once the copy reads back. Queued writes are
    /// rebound to `scopeID`: the flusher sends only entries of the scope
    /// that is active.
    static func adoptLegacyScope(
        _ legacyScopeID: String,
        into scopeID: String,
        serverId: String,
        localAccountId: String,
        defaults: UserDefaults,
        legacyOwner: AccountScopedKeyAdoption.LegacyOwner = LegacyLocalDataOwner.localAccountId(forServer:)
    ) {
        guard legacyScopeID != scopeID, legacyOwner(serverId) == localAccountId else { return }
        let shared = SharedDefaults(suite: defaults, standard: defaults)
        let legacyCachePrefix = cacheKey("", scopeID: legacyScopeID)
        var moves = [
            (migrationKey(for: legacyScopeID), migrationKey(for: scopeID)),
            (retiredMigrationKey(for: legacyScopeID), retiredMigrationKey(for: scopeID)),
            (leftoverSubtitleOffsetClearKey(for: legacyScopeID), leftoverSubtitleOffsetClearKey(for: scopeID)),
        ]
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(legacyCachePrefix) {
            moves.append((key, cacheKey(String(key.dropFirst(legacyCachePrefix.count)), scopeID: scopeID)))
        }
        for (legacyKey, key) in moves {
            AccountScopedKeyAdoption.adoptValue(from: legacyKey, to: key, serverId: serverId,
                                                localAccountId: localAccountId, defaults: shared,
                                                legacyOwner: legacyOwner)
        }
        adoptPendingWrites(from: legacyScopeID, to: scopeID, defaults: defaults)
    }

    /// The key `UserDefaultsSettingsWriteJournal` keeps a scope's queue
    /// under.
    private static func pendingWritesKey(for scopeID: String) -> String {
        "player.pendingDeviceSettingWrites.\(scopeID)"
    }

    /// Prefixes of every key that ends in, or continues after, a scope
    /// identifier. Purge and merge find a key's scope through them.
    private static var scopedKeyPrefixes: [String] {
        [
            "player.serverDeviceSettings.",
            migrationKey(for: ""),
            retiredMigrationKey(for: ""),
            leftoverSubtitleOffsetClearKey(for: ""),
            pendingWritesKey(for: ""),
        ]
    }

    /// The account and profile a scope identifier names. Nil for one from
    /// before accounts.
    static func scopeOwner(of scopeID: String) -> (localAccountId: String, profileId: String)? {
        guard let parts = scopeIdentifierParts(scopeID), parts.count == 5,
              parts[0] == AccountScopedKeyAdoption.versionMarker else { return nil }
        return (parts[2], parts[3])
    }

    /// A scope identifier's `|`-separated fields, or nil when it isn't
    /// base64 of UTF-8.
    private static func scopeIdentifierParts(_ scopeID: String) -> [String]? {
        guard let raw = Data(base64Encoded: scopeID).flatMap({ String(data: $0, encoding: .utf8) }) else { return nil }
        return raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    }

    /// Unlike the other values, a queue already under `scopeID` doesn't stop
    /// the move: the two merge, so the old scope's writes aren't left where
    /// no flusher sends them. Where both have a key, the one already under
    /// `scopeID` is the later edit and stays, keeping what the old one still
    /// owes (`PendingSettingWrite.superseding`).
    private static func adoptPendingWrites(from legacyScopeID: String, to scopeID: String, defaults: UserDefaults) {
        let legacyKey = pendingWritesKey(for: legacyScopeID)
        let key = pendingWritesKey(for: scopeID)
        let decoder = SettingsWireCoding.makeDecoder()
        guard let data = defaults.data(forKey: legacyKey),
              let stored = try? decoder.decode([String: PendingSettingWrite].self, from: data)
        else { return }
        let existingData = defaults.data(forKey: key)
        var existing: [String: PendingSettingWrite] = [:]
        if defaults.object(forKey: key) != nil {
            // An unreadable queue there stays as it is, and so does this one.
            guard let existingData,
                  let decoded = try? decoder.decode([String: PendingSettingWrite].self, from: existingData) else { return }
            existing = decoded
        }
        let rebound = stored.mapValues { write in
            guard write.scopeIdentifier == nil || write.scopeIdentifier == legacyScopeID else { return write }
            return PendingSettingWrite(
                operation: write.operation,
                scope: write.scope,
                clearsDeviceValue: write.clearsDeviceValue,
                onlyWhereProfileScoped: write.onlyWhereProfileScoped,
                fallbackDeviceValue: write.fallbackDeviceValue,
                owedProfileValue: write.owedProfileValue,
                storedProfileValue: write.storedProfileValue,
                scopeIdentifier: scopeID,
                profileId: write.profileId,
                failedAttempts: write.failedAttempts,
                isHeld: write.isHeld
            )
        }
        let merged = rebound.merging(existing) { older, later in
            older.scopeIdentifier == scopeID ? later.superseding(older) : later
        }
        guard let encoded = try? SettingsWireCoding.makeEncoder().encode(merged) else { return }
        defaults.set(encoded, forKey: key)
        guard defaults.data(forKey: key) == encoded else {
            if let existingData {
                defaults.set(existingData, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            return
        }
        defaults.removeObject(forKey: legacyKey)
    }

    /// Deletes everything this device keeps for `localAccountId`'s settings
    /// scopes on `serverId` (cached settings, import markers, queued
    /// writes), and with `includingLegacy` the server's scopes from before
    /// accounts. For sign-out (`AccountLocalData.purge`).
    static func purgeLocalData(
        localAccountId: String,
        serverId: String,
        includingLegacy: Bool,
        defaults: UserDefaults = .standard
    ) {
        let prefixes = scopedKeyPrefixes
        for key in defaults.dictionaryRepresentation().keys {
            guard let prefix = prefixes.first(where: { key.hasPrefix($0) }) else { continue }
            let scopeID = key.dropFirst(prefix.count).prefix { $0 != "." }
            guard let parts = scopeIdentifierParts(String(scopeID)) else { continue }
            let belongs: Bool
            if parts.count == 5, parts[0] == AccountScopedKeyAdoption.versionMarker {
                belongs = parts[2] == localAccountId && ServerRegistry.serverId(for: parts[1]) == serverId
            } else if parts.count == 3 {
                belongs = includingLegacy && ServerRegistry.serverId(for: parts[0]) == serverId
            } else {
                belongs = false
            }
            if belongs { defaults.removeObject(forKey: key) }
        }
    }

    /// Moves the settings scopes of a server merged into another
    /// (`ServerMerge`) to the survivor's URL: each listed account's scopes
    /// keep their account (`accounts` maps it to itself), and with a
    /// `legacyTarget` the scopes from before accounts become that account's.
    /// A value moves only into an empty key; queued writes are rebound.
    static func moveLocalData(
        fromServerURL: String,
        toServerURL: String,
        accounts: Set<String>,
        legacyTarget: String?,
        defaults: UserDefaults = .standard
    ) {
        let from = ServerRegistry.normalize(url: fromServerURL)
        let to = ServerRegistry.normalize(url: toServerURL)
        guard from != to else { return }
        let prefixes = scopedKeyPrefixes
        let shared = SharedDefaults(suite: defaults, standard: defaults)
        var movedScopes: [String: String] = [:]
        for key in defaults.dictionaryRepresentation().keys {
            guard let prefix = prefixes.first(where: { key.hasPrefix($0) }) else { continue }
            let rest = key.dropFirst(prefix.count)
            let scopeID = String(rest.prefix { $0 != "." })
            guard let parts = scopeIdentifierParts(scopeID) else { continue }
            let target: String
            if parts.count == 5, parts[0] == AccountScopedKeyAdoption.versionMarker,
               ServerRegistry.normalize(url: parts[1]) == from, accounts.contains(parts[2]) {
                target = makeScopeIdentifier(serverURL: to, localAccountId: parts[2], profileID: parts[3], deviceID: parts[4])
            } else if parts.count == 3, let legacyTarget, ServerRegistry.normalize(url: parts[0]) == from {
                target = makeScopeIdentifier(serverURL: to, localAccountId: legacyTarget, profileID: parts[1], deviceID: parts[2])
            } else {
                continue
            }
            if prefix == pendingWritesKey(for: "") {
                movedScopes[scopeID] = target
            } else {
                let newKey = prefix + target + rest.dropFirst(scopeID.count)
                guard !shared.containsObject(forKey: newKey), let value = defaults.object(forKey: key) else { continue }
                defaults.set(value, forKey: newKey)
                if defaults.object(forKey: newKey) != nil { defaults.removeObject(forKey: key) }
            }
        }
        for (scopeID, target) in movedScopes {
            adoptPendingWrites(from: scopeID, to: target, defaults: defaults)
        }
    }

    private static func migrationKey(for scopeID: String) -> String {
        "player.serverDeviceSettingsMigration.\(scopeID)"
    }

    private func isMigrationComplete(for scopeID: String) -> Bool {
        defaults.bool(forKey: Self.migrationKey(for: scopeID))
    }

    private func markMigrationComplete(for scopeID: String) {
        defaults.set(true, forKey: Self.migrationKey(for: scopeID))
        defaults.removeObject(forKey: Self.retiredMigrationKey(for: scopeID))
    }

    private static func retiredMigrationKey(for scopeID: String) -> String {
        "player.serverDeviceSettingsMigrationRetired.\(scopeID)"
    }

    private func retiredMigrationKeys(for scopeID: String) -> Set<SettingKey> {
        let stored = defaults.stringArray(forKey: Self.retiredMigrationKey(for: scopeID)) ?? []
        return Set(stored.compactMap(SettingKey.init(rawValue:)))
    }

    /// Leave `keys` out of this scope's pending one-time import, without
    /// cancelling the import for the others. Nothing to do once it has run.
    // Internal so the focused migration tests can retire keys for a scope.
    func retireMigration(of keys: [SettingKey], for scopeID: String) {
        guard !isMigrationComplete(for: scopeID) else { return }
        let retired = retiredMigrationKeys(for: scopeID).union(keys)
        defaults.set(retired.map(\.rawValue).sorted(), forKey: Self.retiredMigrationKey(for: scopeID))
    }

    /// Migrates a legacy `seekCacheEnabled == false` onto `BufferAheadMode.minimal`
    /// (4 segments) when the user has not explicitly stored a `Buffer ahead` choice.
    private func migrateLegacySeekCacheToBufferAheadIfNeeded() {
        let key = Self.cacheKey(Keys.bufferAhead)
        guard defaults.string(forKey: key) == nil, !seekCacheEnabled else { return }
        bufferAhead = .minimal
        defaults.set(BufferAheadMode.minimal.rawValue, forKey: key)
    }

    /// Store the canonical Playback-only reset state in one explicit cache
    /// partition without touching subtitle or hardware/local preferences.
    private func cachePlaybackContractDefaults(for scopeID: String?) {
        func key(_ baseKey: String) -> String {
            Self.cacheKey(baseKey, scopeID: scopeID)
        }

        // enqueueDeviceClear removed every reset key before the first await.
        // A device override present now was chosen while the reset was running.
        let newer = Self.cachedOverriddenKeys(defaults, scopeID: scopeID)
        func reset(_ setting: SettingKey, _ cache: String, to value: Any? = nil) {
            guard !newer.contains(setting) else { return }
            defaults.set(value, forKey: key(cache))
        }
        reset(.preferredQuality, Keys.preferredQuality, to: "auto")
        reset(.maxBitrateKbps, Keys.maxBitrateKbps)
        reset(.cellularPreferredQuality, Keys.cellularPreferredQuality)
        reset(.cellularMaxBitrateKbps, Keys.cellularMaxBitrateKbps)
        reset(.audioLanguage, Keys.audioLanguage, to: "")
        reset(.introSkipMode, Keys.autoSkipIntro, to: false)
        reset(.introSkipMode, Keys.introSkipMode, to: IntroSkipMode.default.wireValue)
        reset(.bufferingQualityMode, Keys.bufferingQualityMode, to: BufferingQualityMode.default.wireValue)
        reset(.liveBuffer, Keys.liveBufferSeconds, to: 0)
        reset(.autoSkipCredits, Keys.autoSkipCredits, to: false)
        reset(.autoSkipRecap, Keys.autoSkipRecap, to: false)
        reset(.autoPlayNext, Keys.autoPlayNextEpisode, to: true)
        reset(.nextUpPromptSeconds, Keys.nextUpPromptSeconds, to: 30)
        reset(.nextUpEnabled, Keys.nextUpEnabled, to: true)
    }

    private static func cacheKey(_ baseKey: String) -> String {
        cacheKey(baseKey, scopeID: currentScopeIdentifier)
    }

    private static func cacheKey(_ baseKey: String, scopeID: String?) -> String {
        guard let scopeID else {
            return baseKey
        }
        return "player.serverDeviceSettings.\(scopeID).\(baseKey)"
    }

    private static func cachedBool(
        _ defaults: UserDefaults,
        key: String,
        legacyKey: String? = nil,
        defaultValue: Bool
    ) -> Bool {
        let scopedKey = cacheKey(key)
        if defaults.object(forKey: scopedKey) != nil {
            return defaults.bool(forKey: scopedKey)
        }
        if let legacyKey, defaults.object(forKey: legacyKey) != nil {
            let legacyValue = defaults.bool(forKey: legacyKey)
            defaults.set(legacyValue, forKey: scopedKey)
            return legacyValue
        }
        return defaultValue
    }

    /// The cached resolution axis, tolerating a compound value written by a
    /// build that stored the tier id.
    ///
    /// Those builds wrote `1080p-high` and friends into this very key, so the
    /// value read here may be either spelling.
    /// ``SiloQualityPresets/normalizeResolution(_:)`` reduces both to a
    /// contract member, dropping the bitrate half — which is correct, because
    /// the companion key below carries it. An upgrading device therefore keeps
    /// its resolution and loses only a cap it never stored separately, and the
    /// first server refresh restores that from the profile's own row.
    private static func cachedQualityResolution(_ defaults: UserDefaults) -> String {
        SiloQualityPresets.normalizeResolution(
            defaults.string(forKey: cacheKey(Keys.preferredQuality))
        )
    }

    /// The cached bitrate axis. Absent is uncapped, which is why this reads
    /// through `object(forKey:)` rather than `integer(forKey:)` — the latter
    /// answers 0 for a missing key, and 0 is not a cap the contract accepts.
    private static func cachedMaxBitrateKbps(_ defaults: UserDefaults) -> Int? {
        guard defaults.object(forKey: cacheKey(Keys.maxBitrateKbps)) != nil else { return nil }
        let stored = defaults.integer(forKey: cacheKey(Keys.maxBitrateKbps))
        return stored > 0 ? stored : nil
    }

    /// The cached cellular pair, or the contract default for a half never
    /// stored. A stored bitrate of 0 is uncapped (see ``cellularMaxBitrateKbps``).
    private static func cachedCellularQuality(_ defaults: UserDefaults) -> AppleQualityAxes {
        let resolution = defaults.string(forKey: cacheKey(Keys.cellularPreferredQuality))
            .map { SiloQualityPresets.normalizeResolution($0) }
            ?? defaultCellularQuality.resolution
        let bitrateKey = cacheKey(Keys.cellularMaxBitrateKbps)
        let bitrate = defaults.object(forKey: bitrateKey) == nil
            ? defaultCellularQuality.bitrateKbps
            : defaults.integer(forKey: bitrateKey)
        return AppleQualityAxes(resolution: resolution, bitrateKbps: bitrate.flatMap { $0 > 0 ? $0 : nil })
    }

    /// The cached mode, or — on a device that has only ever cached the
    /// deprecated boolean — the mode that boolean meant.
    private static func cachedIntroSkipMode(_ defaults: UserDefaults) -> IntroSkipMode {
        if let mode = IntroSkipMode(wireValue: defaults.string(forKey: cacheKey(Keys.introSkipMode))) {
            return mode
        }
        return IntroSkipMode(
            legacyAutoSkip: cachedBool(defaults, key: Keys.autoSkipIntro, defaultValue: false)
        )
    }

    private static func cachedBufferingQualityMode(_ defaults: UserDefaults) -> BufferingQualityMode {
        BufferingQualityMode(wireValue: defaults.string(forKey: cacheKey(Keys.bufferingQualityMode))) ?? .default
    }

    /// A scope a build from before this record already synced (its one-time
    /// import has run) has no record of which values are this device's own.
    /// Until its next refresh says, each synced key counts as the device's
    /// own, so "Use Profile Setting" is offered and can clear it: clearing a
    /// value the device never held changes nothing, while hiding one it does
    /// hold leaves no way back.
    // Internal so the focused tests can check an upgraded scope.
    static func cachedOverriddenKeys(
        _ defaults: UserDefaults,
        scopeID: String? = currentScopeIdentifier
    ) -> Set<SettingKey> {
        if let stored = defaults.stringArray(forKey: cacheKey(Keys.deviceOverriddenKeys, scopeID: scopeID)) {
            return Set(stored.compactMap(SettingKey.init(rawValue:)))
        }
        guard let scopeID, defaults.bool(forKey: migrationKey(for: scopeID)) else { return [] }
        return Set(SettingKey.playerDeviceSettings)
    }

    private func cachedChoice<Choice: RawRepresentable>(
        _ key: String, default fallback: Choice
    ) -> Choice where Choice.RawValue == String {
        defaults.string(forKey: Self.cacheKey(key)).flatMap(Choice.init(rawValue:)) ?? fallback
    }

    private static func cachedDouble(_ defaults: UserDefaults, key: String, defaultValue: Double) -> Double {
        let scopedKey = cacheKey(key)
        guard defaults.object(forKey: scopedKey) != nil else {
            return defaultValue
        }
        return defaults.double(forKey: scopedKey)
    }

    private static func cachedInt(_ defaults: UserDefaults, key: String, defaultValue: Int) -> Int {
        let scopedKey = cacheKey(key)
        guard defaults.object(forKey: scopedKey) != nil else {
            return defaultValue
        }
        return defaults.integer(forKey: scopedKey)
    }

    static let stillWatchingThresholdRange = 0...20
    static let defaultStillWatchingThreshold = 3

    private static func clampStillWatchingThreshold(_ threshold: Int) -> Int {
        min(max(threshold, stillWatchingThresholdRange.lowerBound), stillWatchingThresholdRange.upperBound)
    }

    private static func clampNextUpPromptSeconds(_ seconds: Int) -> Int {
        max(0, min(seconds, 120))
    }

    /// Clamp to the contract's declared range *and* step for
    /// `player.playback_speed` (0.25…3.0, step 0.05).
    ///
    /// The step is the part worth stating: the server rejects a value off the
    /// grid with `invalid_value`, and a UI that ever offers 1.33× — or a
    /// double that lands at 1.7499999999999998 after arithmetic — would queue a
    /// write that can never succeed. Rounding here means the value the user
    /// sees is the value the server accepts.
    private static func clampPlaybackSpeed(_ rate: Double) -> Double {
        let bounded = max(0.25, min(rate, 3.0))
        let steps = ((bounded - 0.25) / 0.05).rounded()
        // Re-rounded to hundredths because 0.05 is not representable in binary:
        // 0.25 + 30 * 0.05 is 1.7500000000000002, which serializes as that.
        let aligned = ((0.25 + steps * 0.05) * 100).rounded() / 100
        return min(3.0, max(0.25, aligned))
    }

    private enum Keys {
        static let preferredQuality = "preferredQuality"
        static let maxBitrateKbps = "playback.maxBitrateKbps"
        static let cellularPreferredQuality = "playback.cellularPreferredQuality"
        static let cellularMaxBitrateKbps = "playback.cellularMaxBitrateKbps"
        static let audioLanguage = "preferredAudioLanguage"
        static let autoSkipIntro = "skipIntros"
        static let introSkipMode = "player.introSkipMode"
        static let bufferingQualityMode = "playback.bufferingQualityMode"
        static let bufferingQualityModeUndefined = "playback.bufferingQualityModeUndefined"
        static let liveBufferSeconds = "tv.liveBufferSeconds"
        static let liveBufferFollowsProfile = "tv.liveBufferFollowsProfile"
        static let autoSkipCredits = "skipCredits"
        static let autoSkipRecap = "player.autoSkipRecap"
        static let hdrEnabled = "player.hdrEnabled"
        static let dolbyVisionEnabled = "player.dolbyVisionEnabled"
        static let seekCacheEnabled = "player.seekCacheEnabled"
        static let losslessAudioEnabled = "player.losslessAudioEnabled"
        static let backgroundPlaybackEnabled = "player.backgroundPlaybackEnabled"
        static let bufferAhead = "player.bufferAhead"
        static let channelMatchFrameRate = "virtualChannels.matchFrameRate"
        static let channelMatchDynamicRange = "virtualChannels.matchDynamicRange"
        static let channelLogoHDRBrightness = "virtualChannels.logoHDRBrightness"
        static let deinterlaceMode = "player.deinterlaceMode"
        static let deinterlaceFieldRate = "player.deinterlaceFieldRate"
        static let trueHDAtmosEnabled = "player.trueHDAtmosEnabled"
        static let subtitleAppearance = "player.subtitleAppearance"
        static let inheritedSubtitleAppearance = "player.inheritedSubtitleAppearance"
        static let subtitleUsesDeviceAppearanceOverride = "player.subtitleUsesDeviceAppearanceOverride"
        static let subtitleBrightness = "player.subtitleBrightness"
        static let inheritedSubtitleBrightness = "player.inheritedSubtitleBrightness"
        static let subtitleUsesDeviceBrightnessOverride = "player.subtitleUsesDeviceBrightnessOverride"
        static let subtitlePlace = "player.subtitlePlace"
        static let subtitleMatchesSystemAppearance = "player.subtitleMatchesSystemAppearance"
        static let subtitleSyncMs = "player.subtitleSyncMs"
        static let playbackSpeed = "player.playbackSpeed"
        static let videoGravity = "player.videoGravity"
        static let playerOrientationMode = "player.playerOrientationMode"
        static let autoPlayNextEpisode = "autoPlayNext"
        static let legacyAutoPlayNextEpisode = "player.autoPlayNextEpisode"
        static let nextUpPromptSeconds = "player.nextUpPromptSeconds"
        static let nextUpEnabled = "playback.nextUpEnabled"
        static let stillWatchingThreshold = "player.passoutThreshold"
        static let deviceOverriddenKeys = "player.deviceOverriddenKeys"
    }
}
