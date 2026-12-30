#if DEBUG && (os(iOS) || os(tvOS))
import SwiftUI

/// Lets `scripts/silo-app` drive a Debug build without its interface: what is
/// on screen, what plays, which tracks, which settings. Commands go through
/// the same code as the buttons. `docs/agent-automation.md` lists them.
@MainActor
@Observable
final class AgentAutomation {
    static let shared = AgentAutomation()

    /// Launched for a script: prompts that would cover the screen stay closed.
    static let skipsPrompts = CommandLine.arguments.contains("-agentSkipPrompts")

    /// What only the shell can open, because it owns the state. The shell on
    /// screen takes the request and clears it.
    enum ShellRequest: Equatable {
        case tab(AppTab)
        case library(Library)
        case route(Route)
    }
    var shellRequest: ShellRequest?
    /// The settings page to open, by its category's raw value.
    var settingsPage: String?

    /// What the root view knows and the router does not.
    struct Root {
        let router: AppRouter
        let audio: AudioPlaybackStore
        let diagnostics: DiagnosticsViewModel
        let isSplashVisible: () -> Bool
    }
    @ObservationIgnored var root: Root?
    @ObservationIgnored weak var player: PlayerViewModel?
    @ObservationIgnored private var mailbox: AgentMailbox?

    func start(_ root: Root) {
        self.root = root
        guard mailbox == nil else { return }
        let mailbox = AgentMailbox { [weak self] in await self?.answer($0) ?? .failure(AgentError("closed", "Auger is closing.")) }
        self.mailbox = mailbox
        do {
            try mailbox.start(about: AgentState.app)
        } catch {
            print("[Agent] could not open the command folder: \(error)")
        }
    }

    func answer(_ request: AgentRequest) async -> Result<SettingJSONValue, AgentError> {
        guard let root else { return .failure(AgentError("not_ready", "Auger is still starting.")) }
        do {
            return .success(try await AgentCommands(root: root, automation: self).run(request))
        } catch let error as AgentError {
            return .failure(error)
        } catch APIv2Error.problem(let problem) {
            return .failure(AgentError("server_error", "\(problem.status) \(problem.detail)"))
        } catch {
            return .failure(AgentError("failed", String(describing: error)))
        }
    }

    /// Polls, so a command can report what its action led to. Main-actor state
    /// changes have no one signal that covers the player, router and alerts.
    static func wait(_ limit: Duration, until condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while true {
            if try condition() { return true }
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// Hands the shell on screen what `AgentAutomation` wants opened.
struct AgentShellRequests: ViewModifier {
    let open: (AgentAutomation.ShellRequest) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: AgentAutomation.shared.shellRequest) { _, request in
            guard let request else { return }
            AgentAutomation.shared.shellRequest = nil
            open(request)
        }
    }
}
#endif
