import Foundation
import Security
import Synchronization

struct SyncAddress: Codable, Equatable {
    let url: String
    let reached: Bool
    let pinned: Bool
    let kind: String

    init(_ url: String, reached: Bool, pinned: Bool = false, kind: String = "public") {
        self.url = url
        self.reached = reached
        self.pinned = pinned
        self.kind = kind
    }

    init(_ row: SyncJSON) throws {
        try self.init(row.syncString("url"), reached: row["source"] as? String == "reached",
                      pinned: row["pinned"] as? Bool == true, kind: row["kind"] as? String ?? "public")
    }

    /// A join link or a direct local sign-in not restored by Sync proves this
    /// device reached `url` itself, even if an earlier list recorded it only as
    /// `"reported"`. Sync-restored logins retain the saved route provenance.
    static func enrollmentRoute(url: String, hasLink: Bool, localEpoch: UUID?, saved: SyncAddress?,
                                sessionEpochs: [String: UUID]?) -> SyncAddress {
        let directLocal = localEpoch.map { sessionEpochs?.values.contains($0) != true } ?? false
        return SyncAddress(url, reached: hasLink || directLocal || saved?.reached != false,
                           pinned: saved?.pinned == true)
    }

    enum Proof: Equatable {
        case validated, matched, first(Data), plain

        func permitsKey(at address: SyncAddress) -> Bool { self == .matched || address.reached }

        // A valid certificate for a different address proves control of that
        // hostname. Only the stored deployment key binds it to this session.
        func permitsCredential(at address: SyncAddress, saved: String, allowSavedHTTP: Bool = false) -> Bool {
            if self == .matched { return true }
            guard address.url == saved else { return false }
            // Only the original explicitly reached legacy listener can retain
            // HTTP after connect has enforced TLS upgrade and pin history.
            return self == .validated || (allowSavedHTTP && self == .plain && address.reached && !address.pinned &&
                saved.hasPrefix("http://"))
        }

        func permitsRotation(at address: SyncAddress) -> Bool {
            self == .matched || (self == .validated && address.reached)
        }
    }

    func connect(pin: Data?, key: Bool) async throws -> (SyncTransport, String) {
        let http = url.hasPrefix("http://")
        // A matched handshake must survive a crash or an unavailable list
        // store before the address sighting can be committed remotely.
        let history = pin.map { "sync.pinned." + (Data(url.utf8) + $0).syncHash.syncEncoded }
        let alreadyMatched = history.map { UserDefaults.standard.bool(forKey: $0) } ?? false
        if pinned && pin == nil { throw SyncFailure.serverKeyChanged }
        if http && pin == nil && !reached { throw SyncFailure.unavailable }
        var transport = try SyncTransport(serverAddress: url, pin: pin, reached: reached, upgrade: http && pin != nil)
        let identity: SyncJSON
        do {
            identity = try await transport.request("GET", ServerIdentity.identityPath)
        } catch let error as URLError where http && reached && !pinned && !alreadyMatched && pin != nil &&
            transport.proof == nil && [.secureConnectionFailed, .cannotConnectToHost, .networkConnectionLost].contains(error.code) {
            try Task.checkCancellation()
            transport = try SyncTransport(serverAddress: url, reached: true)
            identity = try await transport.request("GET", ServerIdentity.identityPath)
        }
        guard let proof = transport.proof, !key || proof.permitsKey(at: self) else { throw SyncFailure.unavailable }
        if proof == .matched, let history, !alreadyMatched { UserDefaults.standard.set(true, forKey: history) }
        return try (transport, identity.syncString("server_id"))
    }
}

/// One delegate per candidate. An unvalidated first contact is bound to the
/// same leaf key through challenge, enrollment and receipt of the sealed pin.
final class SyncServerTrust: NSObject, URLSessionTaskDelegate, Sendable {
    private let pin: Data?
    private let reached: Bool
    private let upgrade: Bool
    private let observed = Mutex<SyncAddress.Proof?>(nil)
    private let refused = Mutex(false)
    var proof: SyncAddress.Proof? { observed.withLock { $0 } }
    var mismatch: Bool { refused.withLock { $0 } }

    init(pin: Data?, reached: Bool, upgrade: Bool) {
        self.pin = pin
        self.reached = reached
        self.upgrade = upgrade
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let presented = LocalRouteTrust.spkiPin(of: trust).flatMap { Data(base64Encoded: $0) }
        let next: SyncAddress.Proof
        if let pin, presented == pin {
            next = .matched
        } else if !upgrade && SecTrustEvaluateWithError(trust, nil) {
            next = .validated
        } else if pin == nil && reached, let presented {
            next = .first(presented)
        } else {
            refused.withLock { $0 = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let accepted = observed.withLock { value in
            if let value { return value == next }
            value = next
            return true
        }
        if accepted {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            refused.withLock { $0 = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

final class SyncServerSession: Sendable {
    let trust: SyncServerTrust
    let session: URLSession
    init(pin: Data?, reached: Bool, upgrade: Bool) {
        let trust = SyncServerTrust(pin: pin, reached: reached, upgrade: upgrade)
        self.trust = trust
        session = URLSession(configuration: SyncTransport.configuration, delegate: trust, delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }
}

#if !os(tvOS)
extension SyncAccount {
    func contains(_ url: String) -> Bool {
        guard let normalized = try? SyncWireAddress.typed(url) else { return false }
        return routes?.contains(where: { $0.url == normalized }) ?? (address == normalized)
    }

    func connect(key: Bool, preferred: String? = nil, excluding: String? = nil,
                 credentialOrigin: String? = nil, allowSavedHTTP: Bool = false, requirePin: Bool = false) async throws -> SyncTransport {
        var candidates = routes ?? [SyncAddress(address, reached: true)]
        if let preferred, let normalized = try? SyncWireAddress.typed(preferred),
           let i = candidates.firstIndex(where: { $0.url == normalized }) {
            candidates.insert(candidates.remove(at: i), at: 0)
        }
        if requirePin && pin == nil { throw SyncFailure.unavailable }
        let saved = try credentialOrigin.map { try SyncWireAddress.typed($0) }
        let excluded = try excluding.map { try SyncWireAddress.typed($0) }
        for endpoint in candidates where endpoint.url != excluded {
            try Task.checkCancellation()
            do {
                let (transport, id) = try await endpoint.connect(pin: pin, key: key)
                if requirePin && transport.proof != .matched { continue }
                if let saved, transport.proof?.permitsCredential(at: endpoint, saved: saved,
                                                                 allowSavedHTTP: allowSavedHTTP) != true { continue }
                guard id == server else { throw SyncFailure.identity }
                return transport
            } catch SyncFailure.unavailable { continue }
            catch let error as URLError where error.code != .cancelled { continue }
            catch SyncFailure.server(let status) where status >= 500 { continue }
        }
        throw SyncFailure.unavailable
    }
}

enum SyncConnection {
    static func pin(_ document: SyncJSON) throws -> Data {
        guard let route = document["local_route"] as? SyncJSON,
              let encoded = route["spki_sha256"] as? String, let data = Data(base64Encoded: encoded),
              data.count == 32, data.base64EncodedString() == encoded else { throw SyncFailure.identity }
        return data
    }

    static func signedPin(_ reply: SyncJSON, held: Data?, address: SyncAddress,
                          proof: SyncAddress.Proof) throws -> Data? {
        let next = try pin(reply)
        if let held, held != next { throw SyncFailure.serverKeyChanged }
        if case .first(let observed) = proof, observed != next { throw SyncFailure.serverKeyChanged }
        return proof.permitsKey(at: address) ? next : held
    }

    static func after(_ now: String, _ previous: String?) throws -> String {
        guard let previous, previous >= now else { return now }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: previous) else { throw SyncFailure.malformed }
        let next = formatter.string(from: date.addingTimeInterval(0.001))
        guard next > previous else { throw SyncFailure.changed }
        return next
    }

    static func apply(_ patch: SyncJSON, to row: inout SyncJSON) throws {
        let now = try patch.syncString("at")
        let address = try patch.syncString("address")
        var addresses = try row.syncObjects("addresses")
        let previous = row["tls_pin"] as? String
        if let pin = patch["tls_pin"] as? String, previous != pin {
            _ = try Data(syncEncoded: pin, length: 32)
            if let previous {
                guard patch["rotating"] as? String == previous,
                      let source = addresses.first(where: { $0["url"] as? String == address }),
                      patch["matched"] as? Bool == true ||
                      (patch["validated"] as? Bool == true && source["source"] as? String == "reached")
                else { throw SyncFailure.serverKeyChanged }
            } else if patch["rotating"] != nil || patch["reached"] as? Bool != true {
                throw SyncFailure.serverKeyChanged
            }
            var stamps = row["changed"] as? [String: String] ?? [:]
            stamps["tls_pin"] = try after(now, stamps["tls_pin"])
            row["tls_pin"] = pin
            row["changed"] = stamps
        }
        func see(_ url: String, kind: String?, reached: Bool, pinned: Bool) throws {
            let i = addresses.firstIndex(where: { $0["url"] as? String == url }) ?? addresses.count
            if i == addresses.count {
                addresses.append(["url": url, "kind": kind ?? "public", "source": "reported"])
            }
            if reached { addresses[i]["source"] = "reached" }
            if pinned { addresses[i]["pinned"] = true }
            if let kind { addresses[i]["kind"] = kind }
            addresses[i]["seen_at"] = try after(now, addresses[i]["seen_at"] as? String)
        }
        try see(address, kind: nil, reached: patch["tls_pin"] != nil && patch["reached"] as? Bool == true,
                pinned: patch["tls_pin"] != nil && patch["matched"] as? Bool == true)
        for entry in patch["endpoints"] as? [SyncJSON] ?? [] {
            guard let url = entry["url"] as? String, (try? SyncTransport(serverAddress: url)) != nil,
                  let kind = entry["kind"] as? String, ["local", "provider", "public"].contains(kind) else { continue }
            try see(url, kind: kind, reached: false, pinned: false)
        }
        row["addresses"] = addresses
    }

    static func refresh(_ transport: SyncTransport, server: String, token: String, held: Data?,
                        address: SyncAddress, patch: inout SyncJSON) async throws {
        // Endpoint discovery is optional. A first contact or an HTTP proxy
        // must not receive the bearer issued by the sealed reply.
        guard transport.proof == .matched || transport.proof == .validated else { return }
        let document: SyncJSON
        do {
            document = try await transport.request("GET", ServerIdentity.connectionsPath,
                                                   headers: ["Authorization": "Bearer " + token])
        } catch SyncFailure.server(_) { return }
        catch is URLError { try Task.checkCancellation(); return }
        guard document["server_id"] as? String == server else { throw SyncFailure.identity }
        var endpoints = document["endpoints"] as? [SyncJSON] ?? []
        if let local = document["local_route"] as? SyncJSON {
            let next = try pin(document)
            if let held, next != held {
                guard transport.proof?.permitsRotation(at: address) == true else { throw SyncFailure.serverKeyChanged }
                patch["rotating"] = held.syncEncoded
                patch["tls_pin"] = next.syncEncoded
                patch["validated"] = transport.proof == .validated
            }
            if let url = local["url"] as? String { endpoints.append(["url": url, "kind": "local"]) }
        }
        patch["endpoints"] = endpoints
    }
}
#endif

#if !os(tvOS)
extension SyncStore {
    func recordConnection(_ patch: SyncJSON, member: SyncAccount) async throws {
        try await edit(offline: true) { list, _ in
            var servers = try list.syncObjects("servers")
            guard let i = servers.firstIndex(where: { $0["server_id"] as? String == member.server }),
                  servers[i]["tls_pin"] as? String == member.pin?.syncEncoded,
                  try servers[i].syncObjects("accounts").contains(where: {
                      $0["account_id"] as? String == member.account && $0["added_at"] as? String == member.join
                  }) else { throw SyncFailure.changed }
            try SyncConnection.apply(patch, to: &servers[i])
            list["servers"] = servers
            return [:]
        }
    }
}
#endif
