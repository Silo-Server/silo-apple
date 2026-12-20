import Foundation
import Observation
import os

/// What Bring your watch history sends, bound to the profile it opened for.
protocol WatchHistoryAPI: Sendable {
    func capability() async throws -> HistoryImportCapability
    func policy() async throws -> HistoryImportPolicy
    func sources() async throws -> [HistoryImportSource]
    func providers() async throws -> [WatchProviderSummary]
    func plexPin() async throws -> HistoryImportPlexPin
    func plexCheck(sessionId: String) async throws -> HistoryImportPlexStatus
    func embyConnect(username: String, password: String) async throws -> HistoryImportEmbyConnect
    func start(_ request: HistoryImportRunRequest) async throws -> HistoryImportRun
    func run(id: String) async throws -> HistoryImportRun
    func connection(_ provider: String) async throws -> WatchProviderConnection
    func settings(_ provider: String) async throws -> (settings: WatchProviderSettings, etag: String?)
    func deviceCode(_ provider: String) async throws -> WatchProviderDeviceAuth
    func poll(_ provider: String, authSessionId: String) async throws -> WatchProviderConnection
    func apiKey(_ provider: String, key: String) async throws -> WatchProviderConnection
    func enableImports(_ provider: String, capabilities: WatchProviderSummary.Capabilities, etag: String) async throws
    func sync(_ provider: String) async throws -> WatchProviderSyncRun
    func syncRuns(_ provider: String) async throws -> [WatchProviderSyncRun]
    /// Answers the introduction's `watch_history` task, where the server keeps tasks.
    func recordAnswered() async throws
}

/// The live calls, under the owner captured when the screen opened.
struct LiveWatchHistoryAPI: WatchHistoryAPI {
    let owner: CapturedOrdinaryRequestAuth
    let tasks: Bool
    private var client: APIv2Client { SiloAPI.shared.apiV2Client }

    @MainActor
    static func capture() async throws -> LiveWatchHistoryAPI {
        guard let owner = await TokenStore.shared.captureOrdinaryRequestAuth(), owner.profileId?.isEmpty == false else {
            throw HTTPError.requestIdentityChanged
        }
        return LiveWatchHistoryAPI(owner: owner, tasks: OnboardingFinishSetupStore.shared.tasksAvailable)
    }

    func capability() async throws -> HistoryImportCapability { try await client.historyImportCapability(auth: owner) }
    func policy() async throws -> HistoryImportPolicy { try await client.historyImportPolicy(auth: owner) }
    func sources() async throws -> [HistoryImportSource] { try await client.historyImportSources(auth: owner) }
    func providers() async throws -> [WatchProviderSummary] { try await client.watchProviders(auth: owner) }
    func plexPin() async throws -> HistoryImportPlexPin { try await client.historyImportPlexPin(auth: owner) }
    func plexCheck(sessionId: String) async throws -> HistoryImportPlexStatus {
        try await client.historyImportPlexCheck(sessionId: sessionId, auth: owner)
    }
    func embyConnect(username: String, password: String) async throws -> HistoryImportEmbyConnect {
        try await client.historyImportEmbyConnect(username: username, password: password, auth: owner)
    }
    func start(_ request: HistoryImportRunRequest) async throws -> HistoryImportRun {
        var request = request
        request.profileId = owner.profileId ?? ""
        return try await client.startHistoryImport(request, auth: owner)
    }
    func run(id: String) async throws -> HistoryImportRun { try await client.historyImportRun(id: id, auth: owner) }
    func connection(_ provider: String) async throws -> WatchProviderConnection {
        try await client.watchProviderConnection(provider, auth: owner)
    }
    func settings(_ provider: String) async throws -> (settings: WatchProviderSettings, etag: String?) {
        try await client.watchProviderSettings(provider, auth: owner)
    }
    func deviceCode(_ provider: String) async throws -> WatchProviderDeviceAuth {
        try await client.watchProviderDeviceCode(provider, auth: owner)
    }
    func poll(_ provider: String, authSessionId: String) async throws -> WatchProviderConnection {
        try await client.watchProviderPoll(provider, authSessionId: authSessionId, auth: owner)
    }
    func apiKey(_ provider: String, key: String) async throws -> WatchProviderConnection {
        try await client.watchProviderAPIKey(provider, apiKey: key, auth: owner)
    }
    func enableImports(_ provider: String, capabilities: WatchProviderSummary.Capabilities, etag: String) async throws {
        try await client.enableWatchProviderImports(provider, capabilities: capabilities, etag: etag, auth: owner)
    }
    func sync(_ provider: String) async throws -> WatchProviderSyncRun { try await client.syncWatchProvider(provider, auth: owner) }
    func syncRuns(_ provider: String) async throws -> [WatchProviderSyncRun] {
        try await client.watchProviderSyncRuns(provider, auth: owner)
    }
    func recordAnswered() async throws {
        guard tasks else { return }
        guard await TokenStore.shared.currentOrdinaryRequestAuth(matchingIdentityOf: owner) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try await SiloAPI.shared.onboardingWriteTask(id: OnboardingTaskID.watchHistory, state: .answered, surface: nil)
    }
}

/// One place this profile may bring its history from.
enum WatchHistoryOption: Hashable, Identifiable {
    /// A Plex or Emby server an administrator set up.
    case adminSource(id: String, name: String, type: String, hasAdminToken: Bool)
    case ownPlex
    case embyConnect
    case embyServer
    case jellyfinServer
    case watchService(key: String, name: String)

    var id: String {
        switch self {
        case .adminSource(let id, _, _, _): "source:\(id)"
        case .ownPlex: "plex"
        case .embyConnect: "emby-connect"
        case .embyServer: "emby"
        case .jellyfinServer: "jellyfin"
        case .watchService(let key, _): "service:\(key)"
        }
    }

    /// What the server allows, in the order the screen lists it: an
    /// administrator's servers, then the person's own, then watch services.
    /// A Plex source without an admin token is offered too: the person signs
    /// in to Plex and the run uses that sign-in's token (C3).
    static func offered(capability: HistoryImportCapability, policy: HistoryImportPolicy,
                        sources: [HistoryImportSource], providers: [WatchProviderSummary],
                        unusable: Set<String> = []) -> [Self] {
        guard capability.isAvailable, policy.personalImports != "off", policy.childProfile != true else { return [] }
        var options: [Self] = []
        if policy.adminSourcesAllowed {
            for source in sources where source.enabled {
                guard source.sourceType == "emby" || source.sourceType == "plex" else { continue }
                options.append(.adminSource(id: source.id, name: source.name, type: source.sourceType,
                                            hasAdminToken: source.hasAdminToken))
            }
        }
        if policy.ownServersAllowed {
            options += [.ownPlex, .embyConnect]
            if capability.embyCustomServer != false { options.append(.embyServer) }
            options.append(.jellyfinServer)
        }
        let installed = Dictionary(providers.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for provider in policy.watchProviders where provider.allowed {
            guard let summary = installed[provider.key], summary.capabilities.importsAnything,
                  !unusable.contains(provider.key) else { continue }
            options.append(.watchService(key: provider.key, name: provider.displayName))
        }
        return options
    }
}

extension WatchProviderSummary.Capabilities {
    var importsAnything: Bool { importWatched || importProgress || importFavorites || importWatchlist || importRatings }
}

/// Bring your watch history: choose where from, sign in there, and import
/// into this profile, within what the administrator allows (contract C3).
///
/// Media servers import through a run the server queues and this screen
/// follows. Watch services connect by device code or API key; then every
/// import the service can do is turned on and a sync starts. Starting a run,
/// or turning a service's imports on, answers the introduction's
/// `watch_history` task.
@MainActor
@Observable
final class WatchHistoryImportModel {
    enum LoadState: Equatable { case loading, ready, unavailable, failed }

    /// Where the chosen source's flow stands.
    enum Flow: Equatable {
        case choosing
        /// Username and password (and an address for a server the person names).
        case form(WatchHistoryOption)
        /// Signing in to Plex in the browser; polling for the answer.
        case plexSignIn(pin: HistoryImportPlexPin)
        case choosePlexServer(sessionId: String, servers: [HistoryImportPlexServer])
        case chooseEmbyServer(sessionId: String, servers: [HistoryImportEmbyServer])
        /// A watch service's device code, waiting for approval.
        case deviceCode(key: String, name: String, auth: WatchProviderDeviceAuth)
        case apiKey(key: String, name: String)
        /// The service needs settings this app doesn't ask for.
        case needsWeb(name: String)
        case importing(HistoryImportRun)
        case serviceSyncing(name: String, run: WatchProviderSyncRun?)
    }

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    private(set) var loadState: LoadState = .loading
    private(set) var options: [WatchHistoryOption] = []
    private(set) var flow: Flow = .choosing
    private(set) var isWorking = false
    private(set) var errorText: String?
    /// Something was imported or turned on, so the step is done.
    private(set) var started = false

    var serverURL = ""
    var username = ""
    var password = ""
    var apiKeyText = ""

    private var api: (any WatchHistoryAPI)?
    private var providers: [String: WatchProviderSummary] = [:]
    private var taskRecorded = false
    private var pollTask: Task<Void, Never>?
    /// The screen is showing; polls start only then (a request that answers
    /// after the screen went away doesn't start one).
    private var isActive = true
    /// Seconds between progress reads.
    private let interval: Duration

    init(api: (any WatchHistoryAPI)? = nil, interval: Duration = .seconds(2)) {
        self.api = api
        self.interval = interval
    }

    // MARK: Loading

    func load() async {
        loadState = .loading
        do {
            if api == nil { api = try await LiveWatchHistoryAPI.capture() }
            guard let api else { return }
            let capability = try await api.capability()
            guard capability.isAvailable else {
                loadState = .unavailable
                return
            }
            // An older server without per-profile policy allows the person's
            // own servers, as its import page does.
            let policy = capability.personalImportPolicy == true
                ? try await api.policy()
                : HistoryImportPolicy(personalImports: "own_servers", adminSourcesAllowed: false,
                                      ownServersAllowed: true, watchProviders: [], childProfile: nil)
            let sources: [HistoryImportSource] = policy.adminSourcesAllowed ? try await api.sources() : []
            let installed: [WatchProviderSummary] = policy.watchProviders.contains(where: \.allowed)
                ? try await api.providers() : []
            providers = Dictionary(installed.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            // A device-code service the administrator hasn't set up can't
            // connect, as the web's Connect button is off for it.
            var unusable = Set<String>()
            for provider in policy.watchProviders where provider.allowed && providers[provider.key] != nil {
                if let connection = try? await api.connection(provider.key), !connection.connected,
                   connection.authMethod == "device_code", connection.credentialsConfigured == false {
                    unusable.insert(provider.key)
                }
            }
            options = WatchHistoryOption.offered(capability: capability, policy: policy,
                                                 sources: sources, providers: installed, unusable: unusable)
            loadState = options.isEmpty ? .unavailable : .ready
        } catch {
            Self.logger.error("Watch history load failed: \(String(describing: error), privacy: .public)")
            loadState = .failed
        }
    }

    // MARK: Choosing

    func choose(_ option: WatchHistoryOption) async {
        guard !isWorking else { return }
        errorText = nil
        username = ""
        password = ""
        serverURL = ""
        apiKeyText = ""
        switch option {
        case .adminSource(let id, _, let type, true) where type == "plex":
            var request = HistoryImportRunRequest(profileId: "", source: "plex")
            request.sourceId = id
            await startRun(request)
        case .adminSource(let id, let name, let type, false) where type == "plex":
            // No admin token: the person's own Plex sign-in reaches it.
            plexSourceName = name
            await startPlexSignIn(source: id)
        case .adminSource, .embyConnect, .embyServer, .jellyfinServer:
            flow = .form(option)
        case .ownPlex:
            plexSourceName = nil
            await startPlexSignIn(source: nil)
        case .watchService(let key, let name):
            await connectService(key: key, name: name)
        }
    }

    /// Back to the list of sources. A run already queued keeps going on the server.
    func backToSources() {
        pollTask?.cancel()
        pollTask = nil
        errorText = nil
        flow = .choosing
    }

    /// Submits the username-and-password form.
    func submitForm() async {
        guard case .form(let option) = flow, !isWorking else { return }
        switch option {
        case .adminSource(let id, _, _, _):
            var request = HistoryImportRunRequest(profileId: "", source: "emby")
            request.sourceId = id
            request.username = username
            request.password = password.isEmpty ? nil : password
            await startRun(request)
        case .embyConnect:
            await work {
                let session = try await $0.embyConnect(username: username, password: password)
                flow = .chooseEmbyServer(sessionId: session.connectSessionId, servers: session.servers)
            }
        case .embyServer:
            var request = HistoryImportRunRequest(profileId: "", source: "emby")
            request.embyBaseUrl = serverURL.trimmingCharacters(in: .whitespaces)
            request.username = username
            request.password = password.isEmpty ? nil : password
            await startRun(request)
        case .jellyfinServer:
            var request = HistoryImportRunRequest(profileId: "", source: "jellyfin")
            request.jellyfinBaseUrl = serverURL.trimmingCharacters(in: .whitespaces)
            request.jellyfinUsername = username
            request.jellyfinPassword = password
            await startRun(request)
        case .ownPlex, .watchService:
            return
        }
    }

    var canSubmitForm: Bool {
        guard case .form(let option) = flow, !isWorking, !username.isEmpty else { return false }
        switch option {
        case .embyServer, .jellyfinServer: return !serverURL.trimmingCharacters(in: .whitespaces).isEmpty
        default: return true
        }
    }

    // MARK: Plex

    /// The PIN's sign-in page, opened in the browser; the model polls.
    private(set) var plexAuthURL: URL?
    /// The administrator's Plex source the sign-in is for, if any. Without
    /// one the person then picks a server on their account.
    private var plexSourceId: String?
    /// That source's name, for the sign-in's heading.
    private(set) var plexSourceName: String?

    private func startPlexSignIn(source: String?) async {
        plexSourceId = source
        await work {
            let pin = try await $0.plexPin()
            plexAuthURL = URL(string: pin.authUrl)
            flow = .plexSignIn(pin: pin)
            pollPlex(sessionId: pin.sessionId)
        }
    }

    private func pollPlex(sessionId: String) {
        guard isActive else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self, interval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, let api = self.api, case .plexSignIn = self.flow else { return }
                do {
                    let status = try await api.plexCheck(sessionId: sessionId)
                    guard status.authenticated else { continue }
                    if let source = self.plexSourceId {
                        // The source names its server: import from it with
                        // this sign-in (which spends the session). A refusal
                        // shows on the list of sources.
                        var request = HistoryImportRunRequest(profileId: "", source: "plex")
                        request.sourceId = source
                        request.plexSessionId = sessionId
                        self.flow = .choosing
                        await self.startRun(request)
                    } else {
                        self.flow = .choosePlexServer(sessionId: sessionId, servers: status.servers)
                    }
                    return
                } catch where Self.isTransient(error) {
                    // plex.tv unreachable for a moment: the PIN still counts.
                    continue
                } catch {
                    // A PIN that expired or was used (400) ends the sign-in.
                    self.show(error)
                    self.flow = .choosing
                    return
                }
            }
        }
    }

    func choosePlexServer(_ server: HistoryImportPlexServer) async {
        guard case .choosePlexServer(let sessionId, _) = flow else { return }
        var request = HistoryImportRunRequest(profileId: "", source: "plex")
        request.plexSessionId = sessionId
        request.plexServerId = server.clientIdentifier
        await startRun(request)
    }

    func chooseEmbyServer(_ server: HistoryImportEmbyServer) async {
        guard case .chooseEmbyServer(let sessionId, _) = flow else { return }
        var request = HistoryImportRunRequest(profileId: "", source: "emby")
        request.connectSessionId = sessionId
        request.serverId = server.serverId
        await startRun(request)
    }

    // MARK: Runs

    private func startRun(_ request: HistoryImportRunRequest) async {
        await work {
            let run = try await $0.start(request)
            started = true
            await answered($0)
            flow = .importing(run)
            if !run.terminal { followRun(id: run.id) }
        }
    }

    private func followRun(id: String) {
        guard isActive else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self, interval] in
            var failures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, let api = self.api, case .importing = self.flow else { return }
                do {
                    let run = try await api.run(id: id)
                    failures = 0
                    self.flow = .importing(run)
                    if run.terminal { return }
                } catch {
                    // The run keeps going on the server; stop reading after a
                    // run of failures or once the profile changed.
                    failures += 1
                    if failures >= 5 || !Self.isTransient(error) { return }
                }
            }
        }
    }

    // MARK: Watch services

    private func connectService(key: String, name: String) async {
        if providers[key]?.connectionConfigSchema?.contains(where: \.required) == true {
            flow = .needsWeb(name: name)
            return
        }
        await work {
            let connection = try await $0.connection(key)
            if connection.connected {
                try await turnOnImports(key: key, name: name)
            } else if connection.authMethod == "api_key" {
                flow = .apiKey(key: key, name: name)
            } else {
                let auth = try await $0.deviceCode(key)
                flow = .deviceCode(key: key, name: name, auth: auth)
                pollDevice(key: key, name: name, auth: auth)
            }
        }
    }

    private func pollDevice(key: String, name: String, auth: WatchProviderDeviceAuth) {
        guard isActive else { return }
        pollTask?.cancel()
        // The provider's interval, never faster than the screen's own.
        var wait = max(Duration.seconds(max(auth.intervalSeconds, 1)), interval)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: wait)
                guard let self, let api = self.api, case .deviceCode = self.flow else { return }
                do {
                    let connection = try await api.poll(key, authSessionId: auth.id)
                    guard connection.connected else { continue }
                    await self.work { _ in try await self.turnOnImports(key: key, name: name) }
                    if case .deviceCode = self.flow {
                        // Connected, but the imports couldn't be turned on:
                        // back to the list, with the error showing.
                        self.flow = .choosing
                    }
                    return
                } catch let APIv2Error.problem(problem) where problem.status == 409 {
                    // Not approved yet (`conflict`); a decline is `not_permitted`.
                    continue
                } catch let APIv2Error.problem(problem) where problem.status == 429 {
                    // `slow_down`: back off.
                    wait = wait * 2
                    continue
                } catch where Self.isTransient(error) {
                    continue
                } catch {
                    self.show(error)
                    self.flow = .choosing
                    return
                }
            }
        }
    }

    func submitAPIKey() async {
        guard case .apiKey(let key, let name) = flow, !apiKeyText.isEmpty else { return }
        await work {
            let connection = try await $0.apiKey(key, key: apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines))
            guard connection.connected else { throw APIv2Error.incompleteCatalogRead }
            try await turnOnImports(key: key, name: name)
        }
    }

    /// Every import the service can do, then a sync.
    private func turnOnImports(key: String, name: String) async throws {
        guard let api else { return }
        let connection = try await api.connection(key)
        let wanted = connection.capabilities
        for attempt in 0..<2 {
            let (settings, etag) = try await api.settings(key)
            let allOn = (!wanted.importWatched || settings.importWatchedEnabled)
                && (!wanted.importProgress || settings.importProgressEnabled)
                && (!wanted.importFavorites || settings.importFavoritesEnabled)
                && (!wanted.importWatchlist || settings.importWatchlistEnabled)
                && (!wanted.importRatings || settings.importRatingsEnabled)
            if allOn { break }
            guard let etag else { throw APIv2Error.incompleteCatalogRead }
            do {
                try await api.enableImports(key, capabilities: wanted, etag: etag)
                break
            } catch let APIv2Error.problem(problem) where problem.status == 412 && attempt == 0 {
                // Changed meanwhile: read the switches again once.
                continue
            }
        }
        started = true
        await answered(api)
        let run = try? await api.sync(key)
        flow = .serviceSyncing(name: name, run: run)
        followSync(key: key, name: name)
    }

    private func followSync(key: String, name: String) {
        guard isActive else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self, interval] in
            for _ in 0..<60 where !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, let api = self.api, case .serviceSyncing = self.flow else { return }
                guard let latest = try? await api.syncRuns(key).first else { continue }
                self.flow = .serviceSyncing(name: name, run: latest)
                if latest.completedAt != nil { return }
            }
        }
    }

    // MARK: Helpers

    private func answered(_ api: any WatchHistoryAPI) async {
        guard !taskRecorded else { return }
        do {
            try await api.recordAnswered()
            taskRecorded = true
        } catch {
            Self.logger.error("Watch history task answer failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func work(_ body: (any WatchHistoryAPI) async throws -> Void) async {
        guard let api else { return }
        isWorking = true
        errorText = nil
        defer { isWorking = false }
        do {
            try await body(api)
        } catch {
            show(error)
        }
    }

    /// The server's own words for a refusal (personal imports off, a run
    /// already going, credentials the source rejected), else a general line.
    private func show(_ error: Error) {
        Self.logger.error("Watch history step failed: \(String(describing: type(of: error)), privacy: .public)")
        if case APIv2Error.problem(let problem) = error, !problem.detail.isEmpty {
            errorText = problem.localized(problem.detail)
        } else {
            errorText = AppLanguage.string(.historyImportFailed)
        }
    }

    func stop() {
        isActive = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// The screen showed again: polls resume where the flow stands.
    func resume() {
        isActive = true
        switch flow {
        case .plexSignIn(let pin): pollPlex(sessionId: pin.sessionId)
        case .deviceCode(let key, let name, let auth): pollDevice(key: key, name: name, auth: auth)
        case .importing(let run) where !run.terminal: followRun(id: run.id)
        default: break
        }
    }

    /// Worth trying again: no answer, or the server or a provider briefly
    /// unavailable.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case APIv2Error.problem(let problem) = error { return problem.status == 503 || problem.status == 429 }
        if case APIv2Error.httpStatus(let status) = error { return status == 503 || status == 429 }
        return false
    }
}

/// The step's "You can import from" list: an administrator's servers by
/// name, one line for the person's own servers, then watch services.
enum WatchHistoryStepSources {
    static func names(_ options: [WatchHistoryOption]) -> [LocalizedStringResource] {
        var names: [LocalizedStringResource] = []
        var ownServers = false
        for option in options {
            switch option {
            case .adminSource(_, let name, _, _), .watchService(_, let name):
                names.append(.verbatim(name))
            case .ownPlex, .embyConnect, .embyServer, .jellyfinServer:
                if !ownServers { names.append(.onboardingIntroWatchHistoryOwnServers) }
                ownServers = true
            }
        }
        return names
    }
}
