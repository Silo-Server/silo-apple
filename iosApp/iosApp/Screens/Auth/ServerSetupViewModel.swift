import Foundation
import OSLog
import SwiftUI

enum ServerSetupScheme: String, CaseIterable, Identifiable {
    // D44: the raw values are identifiers; `label` is what the screen shows.
    case auto = "Auto"
    case https = "HTTPS"
    case http = "HTTP"

    var id: String { rawValue }

    var label: LocalizedStringResource {
        switch self {
        case .auto: .setupSchemeAuto
        case .https: .setupSchemeHttps
        case .http: .setupSchemeHttp
        }
    }

    var urlScheme: String? {
        switch self {
        case .auto: nil
        case .https: "https"
        case .http: "http"
        }
    }
}

@MainActor
@Observable
class ServerSetupViewModel {
    var host: String = ""
    var selectedScheme: ServerSetupScheme = .auto
    var port: String = ""
    /// What a running connect is for. Set while `isLoading`.
    @ObservationIgnored private var submitted: (host: String, scheme: ServerSetupScheme, port: String)?
    /// The running connect, kept so `cancelConnect` can stop it.
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    var showsAdvancedOptions: Bool = false
    /// The address a setup code or paste named, while the field still holds
    /// it unchanged. Continue then retries exactly that address.
    @ObservationIgnored private var exactAddress: String?
    var isLoading: Bool = false
    /// A failure for the typed address; the address field shows it.
    private(set) var error: FormError?

    /// Refuses something pasted before any connection, with this message.
    func refuse(_ message: String) {
        error = FormError(message)
    }
    /// A failure connecting to a found server; shown beside the found list,
    /// not on the address field the person never used.
    private(set) var discoveryError: FormError?
    /// The found server being connected to, so its row can show progress.
    private(set) var connectingServerID: DiscoveredServer.ID?

    /// Host port that the stock silo-server compose file publishes for the native
    /// API (`${PORT:-8090}:8080`). Setup suggests it and probes it as the Auto
    /// fallback. 8096 is the Jellyfin-compat listener, not the Silo API.
    static let nativeServerPort = "8090"

    /// Probes one candidate URL and commits it on success.
    typealias ServerCheck = @Sendable (String) async throws -> APIv2SetupStatus
    /// Resolves a bare overlay machine name (`silo`) to its HTTPS origin.
    typealias BareNameResolver = @Sendable (String) async -> String?

    private let checkServer: ServerCheck
    private let resolveBareName: BareNameResolver
    /// Whether the now-active server already has a signed-in session, as when
    /// a saved server is picked from Recent.
    private let hasSession: @Sendable () -> Bool
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "ServerSetup"
    )

    /// The setup attempt (`SetupAttempt`) whose address the field holds, if
    /// any. A connect reports to the attempt it was started for.
    @ObservationIgnored private(set) var attemptID: String?
    @ObservationIgnored private let attempts: SetupAttempt
    /// A connect asked for while another ran: it starts once that one has
    /// stopped, unless that one got through and the screen moved on.
    @ObservationIgnored private var queuedConnect: (@MainActor () async -> Void)?
    @ObservationIgnored private let activeServerURL: @MainActor () -> String
    @ObservationIgnored private let activeServerID: @MainActor () -> String?

    init(
        checkServer: @escaping ServerCheck = { try await AuthService.shared.checkServer(url: $0) },
        hasSession: @escaping @Sendable () -> Bool = { AuthService.shared.isLoggedIn },
        attempts: SetupAttempt = .shared,
        activeServerURL: @escaping @MainActor () -> String = { ServerRegistry.shared.activeServerUrl },
        activeServerID: @escaping @MainActor () -> String? = { ServerRegistry.shared.activeServerId },
        // Typed, so it may wait as long as any address probe: a cold or
        // relayed tailnet path can take longer than background discovery's limit.
        resolveBareName: @escaping BareNameResolver = {
            await OverlayNameResolver(timeout: ServerIdentity.probeTimeout).resolve(name: $0)?.origin
        }
    ) {
        self.checkServer = checkServer
        self.hasSession = hasSession
        self.attempts = attempts
        self.activeServerURL = activeServerURL
        self.activeServerID = activeServerID
        self.resolveBareName = resolveBareName
    }

    /// Where a connect started: the address field, a found server, or a
    /// setup code.
    fileprivate enum Source: Equatable {
        /// `bareName` is a typed machine name whose overlay redirect is
        /// looked up once HTTPS fails, before plain HTTP is offered.
        case typed(bareName: String?)
        case discovered(DiscoveredServer.ID)
        /// The exact address a link, or a scanned or pasted setup code,
        /// named, for setup attempt `attempt` when there is one. Errors show
        /// on the address field, which holds that address.
        case scanned(attempt: String?)
    }

    /// Set when every secure address failed and the next one is plain HTTP.
    /// The screen asks before anything is sent unencrypted.
    struct InsecurePrompt: Equatable {
        let address: String
        fileprivate let remaining: [String]
        fileprivate let attempted: [String]
        fileprivate let source: Source
    }

    private(set) var insecurePrompt: InsecurePrompt?

    /// Runs a connect that `cancelConnect` can stop. Ignored while one is
    /// already running.
    func begin(_ attempt: @escaping @MainActor () async -> Void) {
        guard connectTask == nil else { return }
        connectTask = Task {
            await attempt()
            connectTask = nil
            if let next = queuedConnect {
                queuedConnect = nil
                // A connect that got through keeps `isLoading` while the
                // screen leaves; the app routes the newer link itself.
                if !isLoading { begin(next) }
            }
        }
    }

    /// After a connect got through, the screen keeps "Connecting…" while it
    /// leaves. If it is shown again instead, that state is stale: clear it.
    /// Returns whether it was.
    @discardableResult
    func settleAfterConnectLeft() -> Bool {
        guard isLoading, connectTask == nil else { return false }
        isLoading = false
        submitted = nil
        connectingServerID = nil
        return true
    }

    private var hasQueuedConnect: Bool { queuedConnect != nil }

    /// Starts `attempt` now, or, while another connect runs, stops that one
    /// and starts `attempt` as soon as it has. The newest asked for wins.
    func replaceConnect(_ attempt: @escaping @MainActor () async -> Void) {
        guard connectTask != nil else {
            begin(attempt)
            return
        }
        queuedConnect = attempt
        connectTask?.cancel()
    }

    /// Stops the running connect. It ends without an error, and the address,
    /// protocol and port stay as typed. `isLoading` stays true until it has
    /// ended, so the screen's ways back keep waiting for it. A server that
    /// has already answered still opens (see `AuthService.checkServer`).
    func cancelConnect() {
        queuedConnect = nil
        connectTask?.cancel()
    }

    /// Validate the server URL and determine whether setup or login is needed.
    @MainActor
    func connect(router: AppRouter) async {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = FormError(AppLanguage.string(.setupErrorEmpty))
            return
        }
        // Continue on a scanned or pasted address nobody has edited retries
        // it as that exact address, with the same policy.
        if let exact = exactAddress, host == exact, selectedScheme == .auto,
           port.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await connect(scanned: exact, attempt: attemptID, router: router)
            return
        }
        exactAddress = nil
        // Another address than the attempt's: the person chose it instead.
        abandonAttempt()

        var candidates: [String]
        do {
            candidates = try buildCandidateURLs()
        } catch {
            // A port typed into the address is the address's fault; only the
            // Port field's own value is outlined there, and it is shown.
            let portTypedInAddress = (try? parseInput())?.portOverride != nil
            let portFieldAtFault = (error as? ServerSetupValidationError) == .invalidPort && !portTypedInAddress
            if portFieldAtFault { showsAdvancedOptions = true }
            self.error = FormError(error.localizedDescription, field: portFieldAtFault ? .port : nil)
            return
        }

        insecurePrompt = nil
        // A bare machine name ("media-box") may be an overlay node whose
        // certificate covers only its full name. Its provider redirects plain
        // HTTP to that HTTPS origin, which `run` looks up once HTTPS fails.
        let allowInsecure = selectedScheme == .http || typedScheme == "http"
        let bareName = selectedScheme == .auto && port.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && OverlayNameResolver.isBareName(host) ? host.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        await run(candidates: candidates, attempted: [], allowInsecure: allowInsecure,
                  source: .typed(bareName: bareName), router: router)
    }

    /// Connects to an address discovery found. The address was already
    /// confirmed by its identity; a plain-HTTP one still asks first, like a
    /// typed address that falls back to HTTP.
    func connect(to server: DiscoveredServer, router: AppRouter) async {
        guard !isLoading else { return }
        abandonAttempt()
        insecurePrompt = nil
        await run(candidates: [server.url], attempted: [], allowInsecure: false,
                  source: .discovered(server.id), router: router)
    }

    /// Connects to the address a setup code carried, shown in the address
    /// field. The code names the server's exact address, so no other scheme
    /// or port is tried, and plain HTTP still asks first: unlike a typed
    /// `http://`, nobody chose it.
    func connect(scanned address: String, attempt: String? = nil, router: AppRouter) async {
        guard !isLoading else { return }
        useRecent(address)
        exactAddress = address
        attemptID = attempt
        insecurePrompt = nil
        await run(candidates: [address], attempted: [], allowInsecure: false,
                  source: .scanned(attempt: attempt), router: router)
    }

    /// The person left the attempt this screen was connecting to, or chose
    /// another server: it ends here.
    func abandonAttempt() {
        attempts.abandon(attemptID)
        attemptID = nil
    }

    /// Fills in a saved server's address. Its URL already names the scheme
    /// and port, so a protocol or port chosen for an earlier attempt must not
    /// override them.
    func useRecent(_ url: String) {
        host = url
        selectedScheme = .auto
        port = ""
    }

    /// Continues a connect the person agreed to finish over plain HTTP.
    /// `prompt` is the one the alert showed: dismissing the alert clears the
    /// model's copy before this runs.
    func confirmInsecure(_ prompt: InsecurePrompt? = nil, router: AppRouter) async {
        guard let prompt = prompt ?? insecurePrompt else { return }
        insecurePrompt = nil
        await run(candidates: prompt.remaining, attempted: prompt.attempted, allowInsecure: true,
                  source: prompt.source, router: router)
    }

    /// The fields stay enabled while connecting so the keyboard stays up, but
    /// the probe has already committed to what was submitted: an edit made
    /// meanwhile is put back rather than shown over a different server.
    func restoreSubmittedInputs() {
        guard let submitted else { return }
        if host != submitted.host { host = submitted.host }
        if selectedScheme != submitted.scheme { selectedScheme = submitted.scheme }
        if port != submitted.port { port = submitted.port }
    }

    func clearError() {
        error = nil
        discoveryError = nil
    }

    /// The alert went away. Its buttons say whether to connect or give up.
    func dismissInsecurePrompt() {
        insecurePrompt = nil
    }

    /// The person declined plain HTTP. For a typed address that means every
    /// secure address failed; a found server was never tried over HTTPS, so
    /// declining it is not a failure.
    func cancelInsecure(_ prompt: InsecurePrompt? = nil) {
        let source = (prompt ?? insecurePrompt)?.source
        insecurePrompt = nil
        if case .typed = source {
            error = FormError(AppLanguage.string(.setupErrorHttpsOnly))
        }
        // Declining plain HTTP for an attempt's address ends the attempt.
        if case .scanned(let attempt?) = source {
            attempts.abandon(attempt)
            if attemptID == attempt { attemptID = nil }
        }
    }

    private func run(
        candidates: [String],
        attempted previous: [String],
        allowInsecure: Bool,
        source: Source,
        router: AppRouter
    ) async {
        isLoading = true
        submitted = (host, selectedScheme, port)
        if case .discovered(let id) = source { connectingServerID = id }
        clearError()
        var connected = false
        // After a successful connect the screen fades out to sign-in; it keeps
        // showing "Connecting…" rather than snapping back to its idle state.
        defer {
            if !connected {
                isLoading = false
                submitted = nil
                connectingServerID = nil
            }
        }

        var candidates = candidates
        var attempted = previous
        var lastError: Error?
        var updateRequirement: UpdateRequirement?
        var jellyfinCompatDetected = false
        var lookedUpBareName = false
        var index = 0
        while index < candidates.count {
            // A cancelled connect stops before the next address, and before
            // asking about plain HTTP.
            guard !Task.isCancelled else { return }
            let candidate = candidates[index]
            if !allowInsecure, candidate.lowercased().hasPrefix("http://") {
                // Before offering plain HTTP or stopping on a candidate mismatch for
                // a typed machine name, ask its overlay provider for the HTTPS origin.
                // Save that origin, never the bare name, which answers reads only and
                // would fail sign-in.
                if case .typed(let bareName?) = source, !lookedUpBareName {
                    lookedUpBareName = true
                    if let origin = await resolveBareName(bareName), !attempted.contains(origin) {
                        candidates.insert(origin, at: index)
                    }
                    // Back to the top either way, where a cancel during the
                    // lookup is seen before this address is asked about.
                    continue
                }
                // A secure address already proved this is Silo's Jellyfin
                // compatibility listener or a version mismatch; asking to drop
                // encryption would not change the answer.
                if jellyfinCompatDetected {
                    fail(FormError(AppLanguage.string(.setupErrorJellyfinCompat)), source: source)
                    return
                }
                if let updateRequirement {
                    fail(FormError(updateRequirement.message), source: source)
                    return
                }
                insecurePrompt = InsecurePrompt(
                    address: ServerBranding.hostLabel(candidate),
                    remaining: Array(candidates[index...]),
                    attempted: attempted,
                    source: source
                )
                return
            }
            index += 1
            attempted.append(candidate)
            do {
                let status = try await checkServer(candidate)
                // The server is active now, even if a cancel arrived while it
                // was being saved, so the app goes on to it.
                connected = true
                // The attempt hears where the server was saved: connecting
                // may have saved a verified HTTPS address for an `http://`
                // one, and sign-in there is where the attempt leads.
                let signedIn = !status.needsSetup && hasSession()
                var outcome: SetupAttempt.Connected?
                if case .scanned(let attempt?) = source {
                    let saved = activeServerURL()
                    outcome = attempts.connected(id: attempt, saved: saved.isEmpty ? candidate : saved,
                                                 signedIn: signedIn)
                    // A newer attempt replaced this one and waits to start:
                    // it decides where the app goes, not this one.
                    if outcome == .stale, hasQueuedConnect {
                        connected = false
                        return
                    }
                    // A server that still needs setting up can't take a
                    // sign-in yet: the attempt ends here, so leaving that
                    // screen doesn't bring setup back for it.
                    if status.needsSetup { attempts.finish(attempt) }
                }
                // This view is also pushed onto the login stack (Change
                // Server, then Add Server) while `authState` is already
                // `needsLogin`. Setting the same state is a no-op there, so
                // the stack must be reset explicitly or the setup screen
                // stays put after a successful connect.
                router.popToRoot()
                // A saved server that is still signed in goes straight to its
                // profiles; only a server without a session needs sign-in.
                if signedIn {
                    // A setup code for this server: sign-in decides. The
                    // same person switches to their account; someone else
                    // is offered "Continue as …" as another account.
                    if outcome == .addAccount {
                        if let serverId = activeServerID() {
                            router.beginAddAccount(onServer: serverId, returningToChangeAccount: true)
                            return
                        }
                        attempts.finish(attemptID)
                    }
                    router.showProfileSelection()
                    return
                }
                router.authState = .needsLogin
                if status.needsSetup {
                    router.navigate(to: .serverNeedsSetup)
                }
                return
            } catch let connectError {
                lastError = connectError
                if Self.isJellyfinCompatError(connectError) {
                    jellyfinCompatDetected = true
                }
                // One candidate proving a version mismatch explains the whole
                // attempt, even when a later scheme or port is unreachable.
                updateRequirement = updateRequirement ?? UpdateRequirement(connectError)
            }
        }

        guard !Task.isCancelled else { return }
        Self.logger.error(
            "Server autodiscovery failed candidates=\(attempted.joined(separator: ", "), privacy: .public) lastError=\(String(describing: lastError), privacy: .public)"
        )
        let message = jellyfinCompatDetected
            ? AppLanguage.string(.setupErrorJellyfinCompat)
            : (updateRequirement?.message ?? AppLanguage.string(.setupErrorUnreachable))
        fail(FormError(message), source: source)
    }

    private static func isJellyfinCompatError(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.jellyfinCompatEndpoint:
            return true
        case APIv2Error.problem(let problem):
            return problem.identifier == APIv2Probe.jellyfinCompatEndpointProblem
        default:
            return false
        }
    }

    private func fail(_ failure: FormError, source: Source) {
        switch source {
        case .typed, .scanned: error = failure
        case .discovered: discoveryError = failure
        }
    }

    /// The scheme typed into the address field, if any.
    private var typedScheme: String? {
        let raw = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = raw.range(of: "://") else { return nil }
        return raw[..<range.lowerBound].lowercased()
    }

    func buildCandidateURLs() throws -> [String] {
        let parsed = try parseInput()
        let explicitPort = try normalizedPort(parsed.portOverride ?? port)
        let schemes = candidateSchemes(parsedScheme: parsed.schemeOverride)

        var candidates: [String] = []
        for scheme in schemes {
            candidates.append(try makeURL(scheme: scheme, host: parsed.host, port: explicitPort, path: parsed.path))
        }

        if selectedScheme == .auto, explicitPort == nil {
            candidates.append(try makeURL(scheme: "http", host: parsed.host, port: Self.nativeServerPort, path: parsed.path))
        }

        return unique(candidates)
    }

    private func candidateSchemes(parsedScheme: String?) -> [String] {
        if let explicit = selectedScheme.urlScheme {
            return [explicit]
        }
        if let parsedScheme {
            return [parsedScheme]
        }
        return ["https", "http"]
    }

    private func parseInput() throws -> ParsedServerInput {
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rawHost.isEmpty else {
            throw ServerSetupValidationError.missingHost
        }

        let parseValue = rawHost.contains("://") ? rawHost : "https://\(rawHost)"
        if let components = URLComponents(string: parseValue),
           let parsedHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parsedHost.isEmpty {
            let parsedScheme = rawHost.contains("://") ? components.scheme?.lowercased() : nil
            let parsedPort = components.port.map(String.init)
            // Keep the host's case: the registry already matches a host that
            // differs only in case to the saved server, and a server picked
            // from Recent must reconnect its own entry, not a duplicate.
            return ParsedServerInput(
                schemeOverride: parsedScheme,
                host: parsedHost,
                portOverride: parsedPort,
                path: normalizedPath(components.percentEncodedPath)
            )
        }

        throw ServerSetupValidationError.invalidHost
    }

    private func normalizedPort(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.allSatisfy(\.isNumber),
              let intValue = Int(trimmed),
              (1...65535).contains(intValue) else {
            throw ServerSetupValidationError.invalidPort
        }
        return String(intValue)
    }

    private func normalizedPath(_ path: String) -> String {
        guard !path.isEmpty, path != "/" else { return "" }
        var normalized = path
        while normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    private func makeURL(scheme: String, host: String, port: String?, path: String) throws -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if let port, !isDefaultPort(port, for: scheme) {
            components.port = Int(port)
        }
        components.percentEncodedPath = path
        guard let url = components.url?.absoluteString else {
            throw ServerSetupValidationError.invalidHost
        }
        return ServerRegistry.normalize(url: url)
    }

    private func isDefaultPort(_ port: String, for scheme: String) -> Bool {
        (scheme == "https" && port == "443") || (scheme == "http" && port == "80")
    }

    private func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

private struct ParsedServerInput {
    let schemeOverride: String?
    let host: String
    let portOverride: String?
    let path: String
}

private enum ServerSetupValidationError: LocalizedError {
    case missingHost
    case invalidHost
    case invalidPort

    var errorDescription: String? {
        switch self {
        case .missingHost:
            return AppLanguage.string(.setupErrorEmpty)
        case .invalidHost:
            return AppLanguage.string(.setupErrorInvalidAddress)
        case .invalidPort:
            return AppLanguage.string(.setupErrorInvalidPort)
        }
    }
}

extension View {
    /// Puts back the submitted address, protocol and port when one is edited
    /// during a connect. Undoing the edit after the field has shown it, not
    /// inside the setter, is what makes the field redraw with the restored text.
    func keepsSubmittedServerInputs(_ model: ServerSetupViewModel) -> some View {
        onChange(of: model.host) { model.restoreSubmittedInputs() }
            .onChange(of: model.selectedScheme) { model.restoreSubmittedInputs() }
            .onChange(of: model.port) { model.restoreSubmittedInputs() }
    }

    /// Asks before a connect continues over plain HTTP (`insecurePrompt`).
    func serverInsecurePromptAlert(_ model: ServerSetupViewModel, router: AppRouter) -> some View {
        alert(
            Text(.setupCleartextTitle),
            isPresented: Binding(
                get: { model.insecurePrompt != nil },
                set: { if !$0 { model.dismissInsecurePrompt() } }
            ),
            presenting: model.insecurePrompt
        ) { prompt in
            // tvOS lists alert buttons in declaration order and focuses the
            // first; it has always offered Connect there.
            #if os(tvOS)
            Button(.setupCleartextConnect) {
                model.begin { await model.confirmInsecure(prompt, router: router) }
            }
            Button(.commonCancel, role: .cancel) { model.cancelInsecure(prompt) }
            #else
            Button(.commonCancel, role: .cancel) { model.cancelInsecure(prompt) }
            Button(.setupCleartextConnect) {
                model.begin { await model.confirmInsecure(prompt, router: router) }
            }
            #endif
        } message: { prompt in
            Text(.setupCleartextBody(prompt.address))
        }
    }
}
