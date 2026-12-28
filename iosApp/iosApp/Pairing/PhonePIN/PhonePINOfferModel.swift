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

/// A saved server and the accounts on it that can ask it something: any of
/// them, not only the one in use there.
struct PhonePINCandidate: Equatable {
    let server: ServerEntry
    let accounts: [CompanionAccountChoice]

    static func among(
        _ saved: [ServerEntry],
        accounts: @MainActor (ServerEntry) async -> [CompanionAccountOption] = CompanionPairingCoordinator.accountOptions
    ) async -> [PhonePINCandidate] {
        var candidates: [PhonePINCandidate] = []
        for server in saved {
            let usable = await accounts(server).filter { !$0.needsSignIn }.map(\.id)
            if !usable.isEmpty { candidates.append(PhonePINCandidate(server: server, accounts: usable)) }
        }
        return candidates
    }
}

/// Decides which nearby TV's PIN prompt gets the card. An announcement alone
/// shows nothing: the server has to confirm the request to one of this
/// device's accounts, and keep confirming it while the card is up.
@MainActor
@Observable
final class PhonePINOfferModel {
    struct Timing {
        var recheck: Duration = .seconds(5)
        /// Between lookups without an answer, doubled from `recheck`.
        var retryLimit: Duration = .seconds(60)
        /// How long a server keeps a request, at most.
        var lifetime: Duration = .seconds(300)
    }

    private(set) var offer: PhonePINOffer?

    private let api: any PhonePINChecking
    private let identify: (String) async -> ServerIdentityProbeResult
    private let timing: Timing
    /// Requests the person answered or put off, and those that are over.
    private var dismissed: Set<String> = []
    /// Asks a server answered no to, so that they aren't repeated.
    private var refused: Set<Ask> = []
    /// Announced requests, and when each was last seen. One gone for a
    /// request's lifetime is forgotten above too.
    private var announced: Set<String> = []
    private var lastSeen: [String: ContinuousClock.Instant] = [:]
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
         identify: @escaping (String) async -> ServerIdentityProbeResult = { await ServerIdentityResolver().probeIdentity(serverURL: $0) },
         timing: Timing = Timing()) {
        self.api = api
        self.identify = identify
        self.timing = timing
    }

    /// "Not Now", or the keypad opened: this request gets no card again.
    func dismiss(_ offer: PhonePINOffer) {
        dismissed.insert(offer.requestID)
        if self.offer == offer { self.offer = nil }
    }

    /// Runs until cancelled, or until every announcement is decided. Start
    /// it again when the announcements or the candidates change.
    func follow(_ found: [DiscoveredTV], candidates: [PhonePINCandidate]) async {
        let waiting = found.filter { $0.state == .pin }.prefix(Self.maxTVs)
        note(Set(waiting.compactMap(\.requestID)))
        if let shown = offer, !waiting.contains(where: { $0.requestID == shown.requestID })
            || !candidates.contains(where: { $0.accounts.contains(shown.account) }) { offer = nil }
        var retry = timing.recheck
        while !Task.isCancelled, !waiting.isEmpty {
            var isAnswered = true
            if let shown = offer {
                let status = await check(shown)
                guard !Task.isCancelled else { return }
                if offer == shown {
                    switch status {
                    case .pending: break
                    case .ended:
                        dismiss(shown)
                        continue
                    case .signedOut:
                        // Another account may still answer the TV.
                        offer = nil
                        continue
                    case .unknown: isAnswered = false
                    }
                }
            } else {
                for tv in waiting where offer == nil {
                    let answer = await match(tv, candidates: candidates)
                    guard !Task.isCancelled else { return }
                    switch answer {
                    case .offer(let match): offer = match
                    case .none: break
                    case .unknown: isAnswered = false
                    }
                }
                guard offer != nil || !isAnswered else { return }
                if offer != nil { isAnswered = true }
            }
            if isAnswered { retry = timing.recheck }
            try? await Task.sleep(for: retry)
            if !isAnswered { retry = min(retry * 2, timing.retryLimit) }
        }
    }

    private func note(_ current: Set<String>) {
        let now = ContinuousClock.now
        for id in announced.union(current) { lastSeen[id] = now }
        announced = current
        for (id, seen) in lastSeen where now - seen > timing.lifetime {
            lastSeen[id] = nil
            dismissed.remove(id)
            refused = refused.filter { $0.requestID != id }
        }
    }

    private enum Match {
        case offer(PhonePINOffer)
        case none
        /// A server or an account couldn't be asked: worth asking again.
        case unknown
    }

    private func match(_ tv: DiscoveredTV, candidates: [PhonePINCandidate]) async -> Match {
        guard let id = tv.requestID, let wanted = ServerIdentity.usable(tv.serverIdentity) else { return .none }
        var isDecided = true
        for candidate in candidates {
            guard !dismissed.contains(id), !Task.isCancelled else { return .none }
            guard let identity = await identity(of: candidate.server) else {
                isDecided = false
                continue
            }
            guard identity == wanted else { continue }
            for account in candidate.accounts.prefix(Self.maxAccounts) {
                let ask = Ask(requestID: id, account: account)
                guard !refused.contains(ask) else { continue }
                do {
                    let url = candidate.server.url
                    let summary = try await api.summary(serverURL: url, target: .request(id: id, account: account))
                    guard !dismissed.contains(id) else { return .none }
                    guard summary.status == "pending" else {
                        dismissed.insert(id)
                        return .none
                    }
                    return .offer(PhonePINOffer(requestID: id, serverURL: url, account: account, summary: summary))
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

    private enum Status { case pending, ended, signedOut, unknown }

    /// Only the server's word ends an offer; a lost answer doesn't.
    private func check(_ offer: PhonePINOffer) async -> Status {
        do {
            let target = PhonePINTarget.request(id: offer.requestID, account: offer.account)
            return try await api.summary(serverURL: offer.serverURL, target: target).status == "pending" ? .pending : .ended
        } catch PhonePINAPI.Failure.ended {
            return .ended
        } catch PhonePINAPI.Failure.signedOut {
            return .signedOut
        } catch {
            return .unknown
        }
    }
}
#endif
