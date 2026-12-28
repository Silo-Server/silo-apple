#if os(iOS)
import Foundation

/// A nearby TV waiting for a PIN that an account on this device can answer.
struct PhonePINOffer: Equatable, Identifiable {
    let requestID: String
    let serverURL: String
    let account: CompanionAccountChoice
    /// The server's words. The announcement's name is only a claim.
    let summary: PINRequestSummary

    var id: String { requestID }
}

/// Decides which nearby TV's PIN prompt gets the card. An announcement alone
/// shows nothing: the server has to confirm the request to one of this
/// device's accounts, and keep confirming it while the card is up.
@MainActor
@Observable
final class PhonePINOfferModel {
    private(set) var offer: PhonePINOffer?

    private let api: any PhonePINChecking
    private let accounts: @MainActor (ServerEntry) async -> [CompanionAccountOption]
    private let identify: (String) async -> ServerIdentityProbeResult
    private let recheck: Duration
    /// Requests the person answered or put off, and those that are over.
    private var dismissed: Set<String> = []
    /// Asks a server answered no to, so that they aren't repeated.
    private var refused: Set<Ask> = []
    /// What saved servers without a recorded identity said theirs is; empty
    /// for a server too old to have one.
    private var identities: [String: String] = [:]

    private struct Ask: Hashable {
        let requestID: String
        let account: CompanionAccountChoice
    }

    /// Bounds on what one device on the network can make this one ask.
    private static let maxTVs = 4
    private static let maxAccounts = 8

    init(api: any PhonePINChecking = PhonePINAPI(),
         accounts: @escaping @MainActor (ServerEntry) async -> [CompanionAccountOption] = CompanionPairingCoordinator.accountOptions,
         identify: @escaping (String) async -> ServerIdentityProbeResult = { await ServerIdentityResolver().probeIdentity(serverURL: $0) },
         recheck: Duration = .seconds(5)) {
        self.api = api
        self.accounts = accounts
        self.identify = identify
        self.recheck = recheck
    }

    /// "Not Now", or the keypad opened: this request gets no card again.
    func dismiss(_ offer: PhonePINOffer) {
        dismissed.insert(offer.requestID)
        if self.offer == offer { self.offer = nil }
    }

    /// Runs until cancelled, or until every announcement is decided. Start
    /// it again when the announcements or the signed-in servers change.
    func follow(_ found: [DiscoveredTV], servers: [ServerEntry]) async {
        let waiting = found.filter { $0.state == .pin }.prefix(Self.maxTVs)
        if let shown = offer, !waiting.contains(where: { $0.requestID == shown.requestID }) { offer = nil }
        while !Task.isCancelled, !waiting.isEmpty {
            if let shown = offer {
                if await hasEnded(shown), !Task.isCancelled, offer == shown {
                    dismiss(shown)
                    continue
                }
            } else {
                var isDecided = true
                for tv in waiting where offer == nil {
                    let answer = await match(tv, servers: servers)
                    guard !Task.isCancelled else { return }
                    switch answer {
                    case .offer(let match): offer = match
                    case .none: break
                    case .unknown: isDecided = false
                    }
                }
                guard offer != nil || !isDecided else { return }
            }
            try? await Task.sleep(for: recheck)
        }
    }

    private enum Match {
        case offer(PhonePINOffer)
        case none
        /// A server or an account couldn't be asked: worth asking again.
        case unknown
    }

    private func match(_ tv: DiscoveredTV, servers: [ServerEntry]) async -> Match {
        guard let id = tv.requestID, let wanted = ServerIdentity.usable(tv.serverIdentity) else { return .none }
        var isDecided = true
        for server in servers {
            guard !dismissed.contains(id), !Task.isCancelled else { return .none }
            guard let identity = await identity(of: server) else {
                isDecided = false
                continue
            }
            guard identity == wanted else { continue }
            for account in await accounts(server).prefix(Self.maxAccounts) {
                let ask = Ask(requestID: id, account: account.id)
                guard !refused.contains(ask) else { continue }
                guard !account.needsSignIn else {
                    isDecided = false
                    continue
                }
                do {
                    let summary = try await api.summary(serverURL: server.url, target: .request(id: id, account: account.id))
                    guard !dismissed.contains(id) else { return .none }
                    guard summary.status == "pending" else {
                        dismissed.insert(id)
                        return .none
                    }
                    return .offer(PhonePINOffer(requestID: id, serverURL: server.url, account: account.id, summary: summary))
                } catch PhonePINAPI.Failure.ended {
                    refused.insert(ask)
                } catch {
                    guard !Task.isCancelled else { return .none }
                    isDecided = false
                }
            }
        }
        return isDecided ? .none : .unknown
    }

    /// Nil while the server can't say; empty for one that never will.
    private func identity(of server: ServerEntry) async -> String? {
        if let known = server.verifiedServerId ?? identities[server.id] { return known }
        switch await identify(server.url) {
        case .identity(let identity): identities[server.id] = identity
        case .unsupportedServer: identities[server.id] = ""
        case .unreachable: return nil
        }
        return identities[server.id]
    }

    /// Only the server's word ends an offer; a lost answer doesn't.
    private func hasEnded(_ offer: PhonePINOffer) async -> Bool {
        do {
            let target = PhonePINTarget.request(id: offer.requestID, account: offer.account)
            return try await api.summary(serverURL: offer.serverURL, target: target).status != "pending"
        } catch {
            return error as? PhonePINAPI.Failure == .ended
        }
    }
}
#endif
