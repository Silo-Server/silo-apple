#if os(iOS) || os(tvOS)
import Foundation
import Synchronization

enum DiagnosticsDestinationChoice: String, Codable, CaseIterable, Sendable {
    case hosted
    case selfHosted = "self_hosted"

    func allowsReports(isChild: Bool?) -> Bool {
        guard let isChild else { return false }
        return !isChild || self == .selfHosted
    }

    var title: LocalizedStringResource {
        switch self {
        case .hosted:
            return .diagnosticsDestinationHosted
        case .selfHosted:
            return .diagnosticsDestinationMyServer
        }
    }
}

final class DiagnosticsDestinationStore: Sendable {
    static let shared = DiagnosticsDestinationStore()

    private static let selectedDestinationKey = "diagnostics.destination.v1"
    private let defaults: SharedDefaults
    private let selection = Mutex<DiagnosticsDestinationChoice?>(nil)

    init(defaults: SharedDefaults = .shared) {
        self.defaults = defaults
    }

    // The log gate reads this on every line. Profile and account switches
    // invalidate the gate before it can reopen with the new account's choice.
    var cachedSelection: DiagnosticsDestinationChoice {
        selection.withLock { $0 } ?? selectedDestination
    }

    private var key: String {
        guard let scope = AccountScope.current(defaults: defaults) else { return Self.selectedDestinationKey }
        return "diagnostics.destination.v2.\(scope.serverId).\(scope.localAccountId)"
    }

    var selectedDestination: DiagnosticsDestinationChoice {
        let destinationKey = key
        let stored = defaults.string(forKey: destinationKey).flatMap(DiagnosticsDestinationChoice.init(rawValue:))
        // The old preference was device wide. Only honor My Silo Server when
        // this account previously fetched that server's diagnostics status.
        let choice: DiagnosticsDestinationChoice
        if let stored {
            choice = stored
        } else if defaults.string(forKey: Self.selectedDestinationKey) == DiagnosticsDestinationChoice.selfHosted.rawValue,
                  let scope = AccountScope.current(defaults: defaults),
                  DiagnosticsCoordinator.hasSelfHostedStatus(for: scope) {
            choice = .selfHosted
        } else {
            choice = .hosted
        }
        if stored == nil, destinationKey != Self.selectedDestinationKey,
           defaults.containsObject(forKey: Self.selectedDestinationKey) {
            defaults.set(choice.rawValue, forKey: destinationKey)
        }
        selection.withLock { $0 = choice }
        return choice
    }

    func select(_ destination: DiagnosticsDestinationChoice) {
        defaults.set(destination.rawValue, forKey: key)
        selection.withLock { $0 = destination }
    }
}

extension DiagnosticsBinding {
    private static let hostedPrefix = "hosted:"
    private static let hostedAccountPrefix = "hosted-account:"

    var destinationChoice: DiagnosticsDestinationChoice {
        Self.destinationChoice(forServerInstanceID: serverInstanceID)
    }

    /// The destination is determined by the server instance ID alone, so
    /// callers that have no account (such as a whole-server purge) can ask
    /// without building a binding.
    static func destinationChoice(forServerInstanceID serverInstanceID: String) -> DiagnosticsDestinationChoice {
        serverInstanceID.hasPrefix(hostedPrefix) ? .hosted : .selfHosted
    }

    static func selfHosted(
        serverInstanceID: String,
        accountUserID: String
    ) -> DiagnosticsBinding? {
        guard !serverInstanceID.hasPrefix(Self.hostedPrefix) else { return nil }
        return DiagnosticsBinding(
            serverInstanceID: serverInstanceID,
            accountUserID: accountUserID
        )
    }

    static func hosted(serverRegistryID: String, accountUserID: String) -> DiagnosticsBinding {
        // This hash is local ownership state only. It scopes consent, pending
        // evidence, and retries to the Silo server/account that captured them.
        // Hosted manifests use the collector_id from /v1/capabilities instead
        // and never serialize this value or the reversible registry server ID.
        let sourceHash = DiagnosticsSHA256.shortHex(data: Data(serverRegistryID.utf8), count: 32)
        // Account identity is needed only to keep local consent and pending
        // evidence from crossing Silo accounts. Persist a domain-separated
        // opaque value in binding/consent sidecars rather than the server's raw
        // account identifier.
        let accountMaterial = "silo-hosted-account-v1|\(serverRegistryID)|\(accountUserID)"
        let accountHash = DiagnosticsSHA256.shortHex(data: Data(accountMaterial.utf8), count: 32)
        return DiagnosticsBinding(
            serverInstanceID: Self.hostedPrefix + sourceHash,
            accountUserID: Self.hostedAccountPrefix + accountHash
        )
    }
}
#endif
