import Foundation
import Observation
import OSLog

/// The App Clip's one job: take a setup link, check the server it names,
/// and leave it in the App Group for the full app's first launch.
///
/// The first request to a server on the local network makes iOS ask for
/// Local Network access, and that request fails ("offline") whatever the
/// answer. So a network failure is retried for a few seconds, which covers
/// the prompt; an address still unreachable after that (a home server seen
/// from mobile data, say) is saved as pending for the app to try again.
@MainActor
@Observable
final class ClipSetupModel {
    enum Phase: Equatable {
        /// Opened without a setup link.
        case waiting
        case checking(host: String)
        /// `host` shows the destination beside the name the server gave
        /// itself, which any server can choose.
        case ready(name: String, host: String)
        case pending(host: String)
        /// The link isn't a Silo setup link, or the address isn't a Silo server.
        case invalid
    }

    /// Fetches a URL's body and HTTP status.
    typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    private(set) var phase: Phase = .waiting
    private let fetch: Fetch
    private let save: @Sendable (SetupHandoff, String?) -> Void
    private let retryDelays: [Duration]
    /// The link being handled; a newer link replaces it, and an older
    /// check that finishes later changes nothing.
    private var current: SetupLink?
    private static let logger = Logger(subsystem: "org.siloserver.silo.Clip", category: "Setup")

    /// With the fetch's 4 s limit, the check gives up after about 20 s:
    /// long enough for someone to answer the Local Network prompt.
    init(
        fetch: @escaping Fetch = ClipSetupModel.urlSessionFetch,
        save: @escaping @Sendable (SetupHandoff, String?) -> Void = ClipSetupModel.saveToAppGroup,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(2), .seconds(3)]
    ) {
        self.fetch = fetch
        self.save = save
        self.retryDelays = retryDelays
    }

    /// Handles an invocation URL. The link already being handled is ignored.
    func handle(_ url: URL) async {
        guard let link = SetupLink(url) else {
            if current == nil { phase = .invalid }
            return
        }
        guard link != current else { return }
        current = link
        let host = Self.hostLabel(link.server)
        phase = .checking(host: host)

        let outcome = await check(link.server)
        guard current == link, !Task.isCancelled else { return }
        switch outcome {
        case .silo(let identity):
            let name = await serverName(link.server)
            guard current == link, !Task.isCancelled else { return }
            save(SetupHandoff(server: link.server, serverID: identity, serverName: name,
                              savedAt: Date(), state: .verified), link.code)
            phase = .ready(name: name ?? host, host: host)
        case .notSilo:
            // A 404 page or another app's JSON: nothing to hand over.
            current = nil
            phase = .invalid
        case .unreachable:
            Self.logger.notice("Server not reachable from the Clip; saved as pending")
            save(SetupHandoff(server: link.server, serverID: nil, serverName: nil,
                              savedAt: Date(), state: .pending), link.code)
            phase = .pending(host: host)
        }
    }

    private enum Outcome { case silo(String), notSilo, unreachable }

    /// The server's `server_id`. Network failures and 5xx answers (a proxy
    /// while Silo restarts) are retried; anything else answers at once.
    private func check(_ server: String) async -> Outcome {
        guard let url = URL(string: server + "/api/v2/system/identity") else { return .notSilo }
        var attempt = 0
        while true {
            do {
                let (data, status) = try await fetch(url)
                if status == 200 {
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let id = object["server_id"] as? String, !id.isEmpty
                    else { return .notSilo }
                    return .silo(id)
                }
                if !(500...599).contains(status) { return .notSilo }
            } catch {
                if Task.isCancelled { return .unreachable }
                if !Self.isRetryable(error) { return .unreachable }
            }
            guard attempt < retryDelays.count else { return .unreachable }
            do { try await Task.sleep(for: retryDelays[attempt]) } catch { return .unreachable }
            attempt += 1
        }
    }

    /// Failures a moment later can fix: no route yet (the Local Network
    /// prompt), timeouts, dropped connections. A certificate the device
    /// doesn't trust won't change by waiting.
    private static func isRetryable(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    /// The name the server's admin gave it, if it says.
    private func serverName(_ server: String) async -> String? {
        guard let url = URL(string: server + "/api/v2/theme/branding"),
              let (data, status) = try? await fetch(url), status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = (object["server_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty
        else { return nil }
        return String(name.prefix(80))
    }

    static func hostLabel(_ server: String) -> String {
        guard let components = URLComponents(string: server), let host = components.host else { return server }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// Answers over 64 KB are refused: an identity or branding document is
    /// a few hundred bytes.
    static let maxResponseBytes = 64 * 1024

    nonisolated static let urlSessionFetch: Fetch = { url in
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await sameOriginSession.bytes(for: request, delegate: SameOriginRedirects())
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxResponseBytes { throw URLError(.dataLengthExceedsMaximum) }
        }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private nonisolated static let sameOriginSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration)
    }()

    nonisolated static let saveToAppGroup: @Sendable (SetupHandoff, String?) -> Void = { handoff, code in
        SetupHandoffStore.save(handoff)
        if let code {
            SetupHandoffStore.saveCode(code, server: handoff.server)
        } else {
            SetupHandoffStore.deleteCode()
        }
    }
}

/// Follows a redirect only within the same scheme, host and port, so an
/// identity can't be answered by another server.
private final class SameOriginRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let from = task.originalRequest?.url, let to = request.url,
              from.scheme?.lowercased() == to.scheme?.lowercased(),
              from.host?.lowercased() == to.host?.lowercased(),
              from.port == to.port
        else { return nil }
        return request
    }
}
