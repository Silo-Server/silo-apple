import Foundation

/// Cached holder for the server's TV channels capability, gating every Live
/// TV entry point. A failed probe keeps the last answer for this profile,
/// which starts as "off".
///
/// `allowed` is per profile (a child profile with no channels is not
/// allowed), so a profile switch resets and probes again.
@MainActor
@Observable
final class LiveTVFeatureStore {
    static let shared = LiveTVFeatureStore()

    /// False until a probe reports the feature on and allowed for the profile.
    private(set) var supportsLive = false
    private(set) var isEnabled = false
    private(set) var reportsStalls = false
    private(set) var takesHEVC = false
    private(set) var takesDirect = false
    private(set) var hasProgramDetails = false
    /// Nil where the server has no Live TV buffer to set.
    private(set) var bufferDefaultSeconds: Int?
    /// Nil without a row to show, so that profile reads no Home TV data.
    private(set) var homeRowsRevision: String?
    /// True once a probe for the current session has answered.
    private(set) var isResolved = false

    /// The server answered that Live TV is off or not allowed. Open Live TV
    /// screens close on this, never on the unknown state before an answer.
    var isKnownUnavailable: Bool { isResolved && !isEnabled }

    private var generation = 0
    private var probesStarted = 0
    private var newestAnswer = 0

    private let probe: @MainActor () async throws -> LiveTVCapabilities

    convenience init(api: SiloAPI = .shared) {
        self.init(probe: { try await api.apiV2Client.liveTVCapabilities() })
    }

    init(probe: @escaping @MainActor () async throws -> LiveTVCapabilities) {
        self.probe = probe
    }

    func refresh() async {
        probesStarted &+= 1
        let ordinal = probesStarted
        let gen = generation
        let capabilities = try? await probe()
        // An older answer can't undo a newer one, and a failed probe keeps
        // what was known.
        guard gen == generation, ordinal > newestAnswer, let capabilities else { return }
        newestAnswer = ordinal
        isEnabled = capabilities.isAvailable
        homeRowsRevision = isEnabled && capabilities.homeRows == true ? capabilities.revision : nil
        supportsLive = isEnabled && capabilities.supportedModes?.contains("live") == true
        reportsStalls = supportsLive && capabilities.liveStallReports == true
        takesHEVC = supportsLive && capabilities.liveHevc == true
        takesDirect = supportsLive && capabilities.liveDirect == true
        hasProgramDetails = isEnabled && capabilities.programDetails == true
        bufferDefaultSeconds = supportsLive ? capabilities.liveBufferDefaultSeconds : nil
        isResolved = true
    }

    /// An access change retires earlier probes before the replacement starts.
    /// Keep the current tab in place while waiting for the new answer.
    func invalidateRead() {
        generation &+= 1
        homeRowsRevision = nil
    }

    func reset() {
        invalidateRead()
        supportsLive = false
        reportsStalls = false
        takesHEVC = false
        takesDirect = false
        hasProgramDetails = false
        bufferDefaultSeconds = nil
        isEnabled = false
        isResolved = false
    }

    /// A TV call refused with `409 capability_disabled` means the cached flag
    /// is stale. Invalidate older probes before confirming access again.
    func noteRefusal(_ error: Error) {
        guard LiveTVRefusal(error) == .disabled else { return }
        reset()
        isResolved = true
        Task { await refresh() }
    }
}
