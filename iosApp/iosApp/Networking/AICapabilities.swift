import Foundation

/// Cached holder for the server's AI capability probes, used to gate the
/// metadata-language setting, the on-view description-translation
/// affordance, and the in-player subtitle-AI controls.
///
/// Follows the `PlayerSettings.shared` precedent: a `@MainActor`
/// `@Observable` singleton, fetched once per session and reset on
/// profile/server switch so a later profile never inherits the previous
/// one's capabilities or ASR quota. Every probe is failure-tolerant: the
/// gating booleans read a `nil` slot as "feature unavailable", and a later
/// refresh asks again.
///
/// Reset + refresh hooks live in `AuthService` next to the existing
/// `ResponseCache` clears.
@MainActor
@Observable
final class AICapabilities {
    static let shared = AICapabilities()

    /// `GET /api/v2/capabilities/metadata-ai`. Nil until fetched or after `reset()`.
    private(set) var metadataStatus: MetadataAIStatus?
    /// `GET /api/v2/subtitles/ai/status`. Nil until fetched or after `reset()`;
    /// a failed probe keeps the previous value.
    private(set) var subtitleStatus: SubtitleAIStatus?
    /// `GET /api/v2/subtitles/ai/quota`. Fetched on demand (when the subtitle
    /// menu opens), not as part of `refresh()`.
    private(set) var subtitleQuota: SubtitleAIQuota?
    /// `GET /api/v2/capabilities/watch-companion`. Nil until fetched or after
    /// `reset()`; a failed probe keeps the previous value. Never fetched on
    /// the Mac, which has no Watch Companion yet.
    private(set) var watchCompanion: WatchCompanionCapability?

    private let api: SiloAI

    /// Bumped on every `reset()`. Each in-flight `refresh()`/`refreshQuota()`
    /// captures the value before its network awaits and only commits results
    /// when it still matches — so a slow probe that finishes after a
    /// sign-out / profile switch is discarded instead of repopulating the
    /// next account's capabilities.
    private var generation = 0
    /// Counts the reads of `watchCompanion`, and the newest one that answered.
    @ObservationIgnored private var companionReads = (sent: 0, answered: 0)

    init(api: SiloAI = .shared) {
        self.api = api
    }

    // MARK: - Gating convenience

    /// Whether the metadata-language setting row + on-view affordance may
    /// appear at all.
    var metadataEnabled: Bool { metadataStatus?.enabled ?? false }
    var showsMetadataSettings: Bool {
        metadataStatus?.enabled ?? (self === Self.shared && SessionConfiguration.shared.layout.metadataSettings == true)
    }

    /// How the item-detail translate affordance behaves. Defaults to
    /// `.off` when the probe hasn't landed or the feature is disabled.
    var metadataOnView: MetadataAIStatus.OnViewMode {
        guard let status = metadataStatus, status.enabled else { return .off }
        return status.onView
    }

    /// Whether the player's "Translate…" subtitle action may appear.
    var subtitleEnabled: Bool { subtitleStatus?.enabled ?? false }

    /// Whether the Whisper transcribe controls + quota gauge may appear.
    /// Independent of translation: a server can offer transcription alone.
    var transcribeEnabled: Bool { subtitleStatus?.transcribeEnabled ?? false }

    // MARK: - Lifecycle

    /// Fetch the status probes concurrently. Each is independently
    /// failure-tolerant, so one disabled feature never hides the other. A
    /// failed subtitle probe is not an answer: it keeps the previous value,
    /// and the next foreground or session refresh asks again.
    func refresh() async {
        let gen = generation
        async let metadata = fetchMetadataStatus()
        async let subtitle = fetchSubtitleStatus()
        async let companion: Void = refreshWatchCompanion()
        let (meta, subs, _) = await (metadata, subtitle, companion)
        // Discard if a reset (sign-out / profile switch) happened while the
        // probes were in flight — otherwise we'd repopulate the next
        // account's capabilities with the previous one's results.
        guard gen == generation else { return }
        guard !Task.isCancelled else { return }
        if let meta {
            metadataStatus = meta
            if self === Self.shared { SessionConfiguration.shared.record { $0.metadataSettings = meta.enabled } }
        }
        if let subs { subtitleStatus = subs }
    }

    /// Asks again what the Watch Companion offers. The admin can switch it at
    /// any time and no event says so, so a title page and the player ask when
    /// they open, and whoever is told that it is off does too.
    func refreshWatchCompanion() async {
        let gen = generation
        companionReads.sent += 1
        let read = companionReads.sent
        guard let answer = await fetchWatchCompanion(), gen == generation, !Task.isCancelled,
              read > companionReads.answered else { return }
        companionReads.answered = read
        if answer != watchCompanion { watchCompanion = answer }
    }

    /// Fetch the ASR quota on demand. Leaves the previous value in place
    /// on failure so a transient error doesn't blank the gauge.
    func refreshQuota() async {
        let gen = generation
        if let quota = try? await api.subtitleAIQuota() {
            guard gen == generation else { return }
            subtitleQuota = quota
        }
    }

    /// Drop every cached probe. Called on sign-out and profile/server
    /// switch so capabilities + quota don't leak across accounts. Bumps
    /// `generation` first so any refresh still in flight discards its
    /// results instead of clobbering this reset.
    func reset() {
        generation &+= 1
        metadataStatus = nil
        subtitleStatus = nil
        subtitleQuota = nil
        watchCompanion = nil
    }

    // MARK: - Internals

    private func fetchMetadataStatus() async -> MetadataAIStatus? {
        try? await api.metadataAIStatus()
    }

    private func fetchSubtitleStatus() async -> SubtitleAIStatus? {
        try? await api.subtitleAIStatus()
    }

    private func fetchWatchCompanion() async -> WatchCompanionCapability? {
        #if os(macOS)
        nil
        #else
        try? await api.watchCompanionCapability()
        #endif
    }
}
