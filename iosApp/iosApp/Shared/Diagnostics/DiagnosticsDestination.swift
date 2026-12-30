#if os(iOS) || os(tvOS)
import Foundation
import Synchronization

enum DiagnosticsDestinationChoice: String, Codable, CaseIterable, Sendable {
    case hosted
    case selfHosted = "self_hosted"

    func allowsReports(isChild: Bool?, explicitChoice: Self?) -> Bool {
        guard let isChild else { return false }
        return !isChild || (self == .selfHosted && explicitChoice == .selfHosted)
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
    static let shared = DiagnosticsDestinationStore(allowHosted: false)

    private let defaults: SharedDefaults
    private let allowHosted: Bool
    private let selection = Mutex<DiagnosticsDestinationChoice?>(nil)

    init(defaults: SharedDefaults = .shared, allowHosted: Bool = true) {
        self.defaults = defaults
        self.allowHosted = allowHosted
    }

    var allowsHosted: Bool { allowHosted }

    func resolved(_ destination: DiagnosticsDestinationChoice) -> DiagnosticsDestinationChoice {
        allowHosted ? destination : .selfHosted
    }

    // The log gate reads this on every line. Profile and account switches
    // invalidate the gate before it can reopen with the new account's choice.
    var cachedSelection: DiagnosticsDestinationChoice {
        selection.withLock { $0 } ?? selectedDestination
    }

    // Earlier keys include device preferences and inferred choices. Only
    // an adult's explicit selection for this account can enable child reports.
    var accountScope: AccountScope? { AccountScope.current(defaults: defaults) }

    private func key(for scope: AccountScope) -> String {
        return "diagnostics.destination.v3.\(scope.serverId).\(scope.localAccountId)"
    }

    var explicitChoice: DiagnosticsDestinationChoice? {
        accountScope.flatMap { defaults.string(forKey: key(for: $0)) }
            .flatMap(DiagnosticsDestinationChoice.init(rawValue:))
            .flatMap { allowHosted || $0 == .selfHosted ? $0 : nil }
    }

    var selectedDestination: DiagnosticsDestinationChoice {
        let choice = explicitChoice ?? defaults.string(forKey: "diagnostics.destination.v1")
            .flatMap(DiagnosticsDestinationChoice.init(rawValue:)) ?? .hosted
        let resolvedChoice = resolved(choice)
        selection.withLock { $0 = resolvedChoice }
        return resolvedChoice
    }

    func select(_ destination: DiagnosticsDestinationChoice, for expected: AccountScope? = nil) {
        guard let scope = accountScope, expected == nil || scope == expected else { return }
        let resolvedDestination = resolved(destination)
        defaults.set(resolvedDestination.rawValue, forKey: key(for: scope))
        selection.withLock { $0 = resolvedDestination }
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
