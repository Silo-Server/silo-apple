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
        case ready(name: String)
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
    private var handled: SetupLink?
    private static let logger = Logger(subsystem: "org.siloserver.silo.Clip", category: "Setup")

    init(
        fetch: @escaping Fetch = ClipSetupModel.urlSessionFetch,
        save: @escaping @Sendable (SetupHandoff, String?) -> Void = ClipSetupModel.saveToAppGroup,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(3), .seconds(4)]
    ) {
        self.fetch = fetch
        self.save = save
        self.retryDelays = retryDelays
    }

    /// Handles an invocation URL. The same link twice is ignored.
    func handle(_ url: URL) async {
        guard let link = SetupLink(url) else {
            if handled == nil { phase = .invalid }
            return
        }
        guard link != handled else { return }
        handled = link
        let host = Self.hostLabel(link.server)
        phase = .checking(host: host)

        do {
            let identity = try await check(link.server)
            let name = await serverName(link.server) ?? host
            save(SetupHandoff(server: link.server, serverID: identity, serverName: name,
                              savedAt: Date(), state: .verified), link.code)
            phase = .ready(name: name)
        } catch CheckError.notSilo {
            phase = .invalid
        } catch {
            Self.logger.notice("Server not reachable from the Clip; saved as pending")
            save(SetupHandoff(server: link.server, serverID: nil, serverName: nil,
                              savedAt: Date(), state: .pending), link.code)
            phase = .pending(host: host)
        }
    }

    private enum CheckError: Error { case notSilo, unreachable }

    /// The server's `server_id`, retrying network failures.
    private func check(_ server: String) async throws -> String {
        guard let url = URL(string: server + "/api/v2/system/identity") else { throw CheckError.notSilo }
        var attempt = 0
        while true {
            do {
                let (data, status) = try await fetch(url)
                guard status == 200,
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = object["server_id"] as? String, !id.isEmpty
                else { throw CheckError.notSilo }
                return id
            } catch CheckError.notSilo {
                throw CheckError.notSilo
            } catch {
                guard attempt < retryDelays.count, !Task.isCancelled else { throw CheckError.unreachable }
                try? await Task.sleep(for: retryDelays[attempt])
                attempt += 1
            }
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
        return name
    }

    static func hostLabel(_ server: String) -> String {
        guard let components = URLComponents(string: server), let host = components.host else { return server }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    nonisolated static let urlSessionFetch: Fetch = { url in
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    nonisolated static let saveToAppGroup: @Sendable (SetupHandoff, String?) -> Void = { handoff, code in
        SetupHandoffStore.save(handoff)
        if let code {
            SetupHandoffStore.saveCode(code, server: handoff.server)
        } else {
            SetupHandoffStore.deleteCode()
        }
    }
}
