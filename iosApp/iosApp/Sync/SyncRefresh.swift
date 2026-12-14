#if !os(tvOS)
import CryptoKit
import Foundation

/// A refresh may race a sign-out, account switch, profile change or Sync
/// removal. Recheck membership before signing and use the refresh path's
/// original compare-and-set operation to publish the new credentials.
enum SyncRefresh {
    static func permitsKeySignIn(status: Int, response: Data) -> Bool {
        guard status == 401, let problem = try? JSONDecoder().decode(APIv2Problem.self, from: response)
        else { return false }
        // The server reports a revoked session separately as session_expired.
        return problem.status == 401 && problem.identifier == "invalid_token"
    }

    enum Renewal: Equatable {
        case ineligible, rejected, retry, rotated(String)

        static func failure(_ error: Error) -> Self {
            if error is SyncSignIn.CapabilityError { return .ineligible }
            switch error as? SyncFailure {
            case .renewSignIn, .signatureInvalid, .providerRenewal, .providerDenied, .approvalDenied,
                 .approvalRequired, .unsupported, .server(401), .server(403): return .rejected
            default: return .retry
            }
        }
    }

    @MainActor
    private static func signIn(_ account: Account) async throws -> ReceiverPairingCoordinator.PersistedPairing? {
        let store = SyncStore.shared
        try Task.checkCancellation()
        guard account.isSignedIn, let epoch = account.epoch, store.mayRequireRoute(epoch) else { return nil }
        try store.load()
        guard let initial = store.accounts.first(where: { $0.contains(account.origin) && $0.account == account.serverUserId }),
              store.vault?.sessionEpochs?[initial.id] == epoch,
              store.vault?.keys[initial.id] != nil, store.vault?.unverified?[initial.id] != initial.join
        else { return nil }
        // During a profile read the caller holds the store busy. Revalidate
        // its snapshot without overwriting a concurrent list edit.
        if let remote = store.vault?.remote {
            var headers = remote.headers
            headers["If-None-Match"] = "\"\(remote.version)\""
            do {
                let changed = try await store.recordRequest(remote, "GET", headers, nil)
                if !changed.isEmpty {
                    guard !store.busy else { throw SyncFailure.changed }
                    try await store.refresh(settle: false)
                }
            } catch where SyncStore.storeUnavailable(error) {
                // A reachable server can still renew an enrolled device.
                try Task.checkCancellation()
            }
        }
        guard let member = store.accounts.first(where: { $0.id == initial.id && $0.join == initial.join }),
              let state = store.vault, state.sessionEpochs?[initial.id] == epoch,
              state.departures?.values.contains(where: { $0.epoch == epoch }) != true,
              let device = state.keys[initial.id], state.unverified?[member.id] != member.join,
              member.contains(account.origin) else { throw SyncFailure.changed }
        let transport = try await member.connect(key: false, preferred: account.origin)
        guard let route = member.routes?.first(where: { $0.url == transport.base }), let proof = transport.proof,
              try AccountStore.shared.account(account.localAccountId, onServer: account.serverId)?.credentials == account.credentials
        else { throw SyncFailure.identity }
        let reply: SyncJSON
        do {
            reply = try await SyncSignIn.request(transport, server: member.server, purpose: "sign-in", person: nil, device: device)
        } catch SyncFailure.signatureInvalid {
            try await store.rejectKey(member)
            throw SyncFailure.renewSignIn
        }
        let credentials = try SyncSignIn.credentials(reply, server: member.server, url: account.origin, name: member.name)
        let pin = try SyncConnection.signedPin(reply, held: member.pin, address: route, proof: proof)
        guard credentials.accountID == member.account,
              store.accounts.contains(where: { $0.id == member.id && $0.join == member.join && $0.person == member.person }),
              var latest = store.vault, latest.sessionEpochs?[member.id] == epoch,
              !Task.isCancelled else { throw SyncFailure.identity }
        let expected = try member.person.map {
            try P256.Signing.PrivateKey(rawRepresentation: $0).publicKey.x963Representation.syncHash.prefix(16).syncEncoded
        }
        if expected != nil && reply["person_key_id"] as? String != expected || expected == nil && reply["person_key_id"] is String {
            latest.requireKeyCheck(member.id, join: member.join)
            try store.save(latest)
        }
        if !store.busy, let pin {
            store.busy = true
            defer { store.busy = false }
            var patch: SyncJSON = ["address": route.url, "at": SyncPlatform.now, "tls_pin": pin.syncEncoded,
                                   "reached": route.reached, "matched": proof == .matched || proof == .first(pin)]
            if proof != .plain || member.pin != nil {
                try await SyncConnection.refresh(transport, server: member.server, token: credentials.accessToken,
                                                 held: member.pin, address: route, patch: &patch)
            }
            try await store.recordConnection(patch, member: member)
        }
        guard store.vault?.sessionEpochs?[member.id] == epoch,
              store.accounts.contains(where: { $0.id == member.id && $0.join == member.join })
        else { throw SyncFailure.changed }
        return credentials
    }

    static func active(_ captured: CapturedRefreshCredential, store: TokenStore,
                       status: Int, response: Data) async -> Renewal {
        guard store === TokenStore.shared, permitsKeySignIn(status: status, response: response),
              case .persistentServer = captured.owner, let local = captured.account.localAccountId else { return .ineligible }
        do {
            guard let saved = try AccountStore.shared.account(local, onServer: captured.account.serverId),
                  saved.origin == captured.account.serverURL, saved.refreshToken == captured.refreshToken else { return .retry }
            guard let credentials = try await signIn(saved) else { return .ineligible }
            guard await store.saveRefreshedTokens(credentials.accessToken, credentials.refreshToken, replacing: captured)
            else { return .retry }
            return .rotated(credentials.accessToken)
        } catch { return .failure(error) }
    }

    static func inactive(_ account: Account, store: TokenStore, status: Int, response: Data) async -> Renewal {
        guard store === TokenStore.shared, permitsKeySignIn(status: status, response: response) else { return .ineligible }
        do {
            guard let credentials = try await signIn(account) else { return .ineligible }
            guard await store.saveInactiveServerRefresh(accessToken: credentials.accessToken, refreshToken: credentials.refreshToken,
                                                        replacing: account, for: account.serverId) else { return .retry }
            return .rotated(credentials.accessToken)
        } catch { return .failure(error) }
    }
}

extension SyncStore {
    func mayRequireRoute(_ epoch: UUID) -> Bool {
        if let vault { return vault.sessionEpochs?.values.contains(epoch) == true }
        return SyncVault.mayRequireRoute(epoch)
    }
}
#endif

#if !os(tvOS)
/// The registry's saved URL continues to own the credentials. Only an
/// enrolled session can follow another address from its own server row.
struct SyncFallback {
    let transport: SyncTransport
    let request: URLRequest
    let saved: URL

    /// A certificate failure can mean that the saved LAN listener needs
    /// its stored SPKI. Recheck that listener first, including its identity.
    /// A dropped connection is safe to retry only for repeatable requests.
    static func retry(_ request: URLRequest, after error: Error) async throws -> Self? {
        guard !Task.isCancelled, LocalRoute.mayRetryOnSavedAddress(after: error, method: request.httpMethod),
              let code = (error as? URLError)?.code else { return nil }
        let checkPin = [URLError.Code.serverCertificateUntrusted, .serverCertificateHasBadDate,
                        .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .secureConnectionFailed].contains(code)
        guard checkPin || LocalRoute.isRouteFailure(error) else { return nil }
        return try await prepare(request, alternate: !checkPin)
    }

    @MainActor static func prepare(_ request: URLRequest, alternate: Bool) async throws -> Self? {
        guard let url = request.url else { return nil }
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        let refresh = url.path.hasSuffix("/api/v2/auth/refresh") ? (try? request.httpBody?.syncObject["refresh_token"] as? String) : nil
        guard bearer != nil || refresh != nil else { return nil }
        let store = SyncStore.shared
        guard let owner = try AccountStore.shared.accounts().first(where: { account in
            guard account.isSignedIn, url.absoluteString.hasPrefix(account.origin + "/api/v2/") else { return false }
            if let refresh { return account.refreshToken == refresh }
            return account.accessToken.map { "Bearer " + $0 == bearer } == true
        }), let epoch = owner.epoch, store.mayRequireRoute(epoch) else { return nil }
        try store.load()
        guard let state = store.vault, state.sessionEpochs?.values.contains(epoch) == true else { return nil }
        guard let member = store.accounts.first(where: {
            $0.account == owner.serverUserId && $0.contains(owner.origin) && state.sessionEpochs?[$0.id] == epoch
        }) else { throw SyncFailure.changed }
        if url.scheme == "https", !alternate, member.pin == nil { return nil }
        guard state.unverified?[member.id] != member.join else { throw SyncFailure.renewSignIn }
        let suffix = String(url.absoluteString.dropFirst(owner.origin.count))
        let transport = try await member.connect(key: suffix.hasPrefix("/api/v2/auth/keys/"),
                                                 preferred: owner.origin, excluding: alternate ? owner.origin : nil,
                                                 credentialOrigin: owner.origin, allowSavedHTTP: !alternate)
        guard let destination = URL(string: transport.destination + suffix),
              store.vault?.sessionEpochs?[member.id] == epoch,
              store.accounts.contains(where: { $0.id == member.id && $0.join == member.join && $0.pin == member.pin }),
              try AccountStore.shared.account(owner.localAccountId, onServer: owner.serverId)?.credentials == owner.credentials
        else { throw SyncFailure.changed }
        var routed = request
        routed.url = destination
        return Self(transport: transport, request: routed, saved: url)
    }

    func send() async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        // Playback responses use the media client's limits, including large assets.
        let (data, response) = try await transport.send(request, bounded: false)
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              let restored = HTTPURLResponse(url: saved, statusCode: http.statusCode, httpVersion: nil,
                                              headerFields: http.allHeaderFields as? [String: String])
        else { throw SyncFailure.identity }
        return (data, restored)
    }
}
#endif
