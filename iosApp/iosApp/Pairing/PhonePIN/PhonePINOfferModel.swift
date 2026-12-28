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
    private let recheck: Duration
    private let grace: Duration
    /// Requests the person answered or put off.
    private var dismissed: Set<String> = []

    /// Bounds on what one device on the network can make this one ask.
    private static let maxTVs = 4
    private static let maxAccounts = 8
    /// Rounds of asking before an announcement nobody here can answer rests.
    private static let maxRounds = 3

    init(api: any PhonePINChecking = PhonePINAPI(),
         accounts: @escaping @MainActor (ServerEntry) async -> [CompanionAccountOption] = CompanionPairingCoordinator.accountOptions,
         recheck: Duration = .seconds(5), grace: Duration = .seconds(5)) {
        self.api = api
        self.accounts = accounts
        self.recheck = recheck
        self.grace = grace
    }

    /// "Not Now", or the keypad opened: this request gets no card again.
    func dismiss(_ offer: PhonePINOffer) {
        dismissed.insert(offer.requestID)
        if self.offer == offer { self.offer = nil }
    }

    /// Runs until cancelled. Start it again when the announcements or the
    /// signed-in servers change.
    func follow(_ found: [DiscoveredTV], servers: [ServerEntry]) async {
        let waiting = found.filter { $0.state == .pin }.prefix(Self.maxTVs)
        if let shown = offer, !waiting.contains(where: { $0.requestID == shown.requestID }) {
            // Bonjour drops a record now and then.
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            if offer == shown { offer = nil }
        }
        var rounds = 0
        while !Task.isCancelled, !waiting.isEmpty {
            if let shown = offer {
                if await hasEnded(shown), !Task.isCancelled, offer == shown {
                    dismiss(shown)
                    continue
                }
            } else {
                for tv in waiting {
                    guard let match = await match(tv, servers: servers) else { continue }
                    guard !Task.isCancelled else { return }
                    offer = match
                    break
                }
                rounds = offer == nil ? rounds + 1 : 0
                guard rounds < Self.maxRounds else { return }
            }
            try? await Task.sleep(for: recheck)
        }
    }

    private func match(_ tv: DiscoveredTV, servers: [ServerEntry]) async -> PhonePINOffer? {
        guard let id = tv.requestID, !dismissed.contains(id),
              let identity = ServerIdentity.usable(tv.serverIdentity) else { return nil }
        for server in servers where server.verifiedServerId == identity {
            for account in await accounts(server).filter({ !$0.needsSignIn }).prefix(Self.maxAccounts) {
                guard !Task.isCancelled else { return nil }
                let summary = try? await api.summary(serverURL: server.url, target: .request(id: id, account: account.id))
                guard let summary, summary.status == "pending", !dismissed.contains(id) else { continue }
                return PhonePINOffer(requestID: id, serverURL: server.url, account: account.id, summary: summary)
            }
        }
        return nil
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
