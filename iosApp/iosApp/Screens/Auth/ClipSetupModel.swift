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
        /// Just opened: the invocation link is on its way. Shown as loading,
        /// never as "Open the setup link…", so the first frame doesn't flash.
        case opening
        /// Opened without a setup link (none came within `linkWait`).
        case waiting
        /// Checking the server. `slow` after `slowAfter`, so a long check
        /// (the Local Network prompt, a slow connection) doesn't look stuck.
        case checking(host: String, slow: Bool)
        /// `host` shows the destination beside the name the server gave
        /// itself, which any server can choose.
        case ready(name: String, host: String)
        case pending(host: String)
        /// The link isn't a Silo setup link, or the address isn't a Silo server.
        case invalid
    }

    /// Fetches a URL's body and HTTP status.
    typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    private(set) var phase: Phase = .opening
    private let fetch: Fetch
    /// Where the handoff goes: the App Group, or a test's own defaults.
    private let defaults: UserDefaults?
    private let retryDelays: [Duration]
    private let linkWait: Duration
    private let slowAfter: Duration
    /// The link being handled; a newer link replaces it, and an older
    /// check that finishes later changes nothing.
    private var current: SetupLink?
    private static let logger = Logger(subsystem: "org.siloserver.silo.clip", category: "Setup")

    /// With the fetch's 4 s limit, the check gives up after about 20 s:
    /// long enough for someone to answer the Local Network prompt.
    init(
        fetch: @escaping Fetch = ClipSetupModel.urlSessionFetch,
        defaults: UserDefaults? = SetupHandoffStore.shared,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(2), .seconds(3)],
        linkWait: Duration = .seconds(2),
        slowAfter: Duration = .seconds(5)
    ) {
        self.fetch = fetch
        self.defaults = defaults
        self.retryDelays = retryDelays
        self.linkWait = linkWait
        self.slowAfter = slowAfter
    }

    /// Called when the Clip appears: with no link after `linkWait`, says
    /// how to open one.
    func waitForLink() async {
        try? await Task.sleep(for: linkWait)
        if phase == .opening { phase = .waiting }
    }

    /// Handles an invocation URL. The link already being handled is ignored.
    ///
    /// The server and code are saved for the app as soon as the link reads,
    /// before any network call: someone who taps iOS's "Powered by Silo"
    /// banner during a slow check still gets them. The check then upgrades
    /// that record to verified, or removes it for a server that isn't Silo,
    /// but only while it is still this link's: a newer link's record, or
    /// one the app has already taken, is never touched.
    func handle(_ url: URL) async {
        guard let link = SetupLink(url) else {
            if current == nil { phase = .invalid }
            return
        }
        guard link != current else { return }
        current = link
        let linkID = UUID().uuidString
        let host = Self.hostLabel(link.server)
        phase = .checking(host: host, slow: false)
        // Server and code in one write: never one link's server with another's code.
        SetupHandoffStore.save(.opened(server: link.server, code: link.code, linkID: linkID), defaults: defaults)

        let slowTimer = Task { [self] in
            try? await Task.sleep(for: slowAfter)
            guard !Task.isCancelled, current == link, phase == .checking(host: host, slow: false) else { return }
            phase = .checking(host: host, slow: true)
        }
        defer { slowTimer.cancel() }

        let outcome = await check(link.server)
        guard current == link, !Task.isCancelled else { return }
        switch outcome {
        case .silo(let identity):
            let name = await serverName(link.server)
            guard current == link, !Task.isCancelled else { return }
            SetupHandoffStore.update(linkID: linkID,
                                     to: SetupHandoff(server: link.server, serverID: identity, serverName: name,
                                                      savedAt: Date(), state: .verified, linkID: linkID),
                                     defaults: defaults)
            phase = .ready(name: name ?? host, host: host)
        case .notSilo:
            // A 404 page or another app's JSON: nothing to hand over.
            SetupHandoffStore.discard(linkID: linkID, defaults: defaults)
            current = nil
            phase = .invalid
        case .unreachable:
            // Already saved as pending: the app tries again.
            Self.logger.notice("Server not reachable from the Clip; left as pending")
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
                // A redirect the Clip won't follow (an `http://` server that
                // moves to HTTPS, say) isn't a "no": the app can verify an
                // upgrade it makes itself, so the link waits for it.
                if (300...399).contains(status) { return .unreachable }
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
        SetupAddress.label(server)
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
}

extension ClipSetupModel.Phase {
    /// What VoiceOver hears when the Clip's screen changes: the check
    /// finishing, or a slow one carrying on.
    var announcement: LocalizedStringResource? {
        switch self {
        case .ready(let name, _): .appClipReadyTitle(name)
        case .pending: .appClipPendingTitle
        case .invalid: .appClipInvalidTitle
        case .checking(_, true): .appClipCheckingSlowTitle
        case .opening, .waiting, .checking: nil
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
