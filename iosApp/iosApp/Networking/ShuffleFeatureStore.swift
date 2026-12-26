import Foundation

/// Cached shuffle capability, gating every Shuffle entry point.
///
/// Follows `RequestsFeatureStore`: probed once per session, reset on profile
/// and server switch, and a failed probe keeps the previous answer. Shuffle
/// is offered only when the server reports it available and lists the scope
/// kind.
///
/// macOS is excluded: its player has no up-next screen, so a shuffle could
/// neither show its next pick nor offer Pick Another or Stop shuffling.
@MainActor
@Observable
final class ShuffleFeatureStore {
    static let shared = ShuffleFeatureStore()

    static var isPlatformSupported: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }

    private(set) var capability: APIv2ShuffleCapability?

    private var started: UInt64 = 0
    private var applied: UInt64 = 0

    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    func supports(_ kind: ShuffleScopeKind) -> Bool {
        guard Self.isPlatformSupported else { return false }
        if let capability { return capability.supports(kind) }
        return api === SiloAPI.shared && SessionConfiguration.shared.layout.shuffle?.contains(kind.rawValue) == true
    }

    func refresh() async {
        guard Self.isPlatformSupported else { return }
        started &+= 1
        let read = started
        let owner = api.ownerSnapshot
        let probed = try? await api.shuffleCapability()
        guard read > applied, owner == api.ownerSnapshot, let probed, !Task.isCancelled else { return }
        applied = read
        capability = probed
        if api === SiloAPI.shared {
            SessionConfiguration.shared.record { $0.shuffle = probed.isAvailable ? probed.scopeKinds : [] }
        }
    }

    func reset() {
        applied = started // Retire every read issued before the reset.
        capability = nil
    }
}
