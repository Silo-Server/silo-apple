import Foundation
import Observation

/// Network seam for approving a TV's sign-in code from this device, against
/// one saved server named explicitly (it need not be the active one).
protocol TVApprovalAPI: Sendable {
    /// A bearer for the saved server, renewed first when it has expired or
    /// is about to, or why there is none.
    func bearer(serverId: String) async -> ApproverBearer
    /// The same for one saved account on the server; nil is the account
    /// requests there use.
    func bearer(serverId: String, localAccountId: String?) async -> ApproverBearer
    func lookup(serverURL: String, bearer: String, code: String) async throws -> DeviceLookupResponse
    func approve(serverURL: String, bearer: String, code: String) async throws
    func verifySecondFactor(serverURL: String, bearer: String, answer: SecondFactorAnswer) async throws
    func deny(serverURL: String, bearer: String, code: String) async throws
    /// Who approving would sign the TV in as.
    func accountName(serverURL: String, bearer: String) async -> String?
    /// The name saved with the account, for when the server doesn't say.
    func savedAccountName(serverId: String, localAccountId: String) -> String?
    /// What "Not you?" on the card can offer on the server.
    func accountSwitch(serverURL: String) async -> TVApprovalAccountSwitch
}

extension TVApprovalAPI {
    func bearer(serverId: String, localAccountId: String?) async -> ApproverBearer {
        await bearer(serverId: serverId)
    }

    func savedAccountName(serverId: String, localAccountId: String) -> String? {
        (try? AccountStore.shared.account(localAccountId, onServer: serverId))?.username
    }
}

/// What signing in with another account from "Not you?" on the approval card
/// can promise. The phone keeps every account it has; the difference is
/// what the sign-in lets the person choose.
enum TVApprovalAccountSwitch: Equatable, Sendable {
    /// The server lists a browser provider and advertises `select_account`:
    /// the provider is asked to let the person choose an account.
    case chooseAccount
    /// No browser provider: the password form that follows lets the person
    /// choose the account.
    case switchAccount
    /// A browser provider without `select_account`, a server that takes no
    /// password (its network provider signs the same device owner back in),
    /// or discovery that could not be read: the provider may sign the same
    /// person straight back in.
    case signOut

    /// The rule for a server's discovery; nil is discovery that could not
    /// be read.
    init(_ options: SignInOptions?) {
        guard let options else { self = .signOut; return }
        if options.browserProviders.isEmpty {
            self = options.acceptsPasswords ? .switchAccount : .signOut
        } else {
            self = options.supportsSelectAccount ? .chooseAccount : .signOut
        }
    }
}

struct LiveTVApprovalAPI: TVApprovalAPI {
    var devices = PairingDeviceAPI()

    func bearer(serverId: String) async -> ApproverBearer {
        await HTTPClient.shared.freshAccessToken(serverId: serverId)
    }

    func bearer(serverId: String, localAccountId: String?) async -> ApproverBearer {
        guard let localAccountId else { return await bearer(serverId: serverId) }
        return await HTTPClient.shared.freshAccessToken(serverId: serverId, localAccountId: localAccountId)
    }

    func lookup(serverURL: String, bearer: String, code: String) async throws -> DeviceLookupResponse {
        try await devices.lookup(serverURL: serverURL, bearer: bearer, userCode: code)
    }

    func approve(serverURL: String, bearer: String, code: String) async throws {
        try await devices.approve(serverURL: serverURL, bearer: bearer, userCode: code)
    }

    func verifySecondFactor(serverURL: String, bearer: String, answer: SecondFactorAnswer) async throws {
        try await devices.verifySecondFactor(serverURL: serverURL, bearer: bearer, answer: answer)
    }

    func deny(serverURL: String, bearer: String, code: String) async throws {
        try await devices.deny(serverURL: serverURL, bearer: bearer, userCode: code)
    }

    func accountName(serverURL: String, bearer: String) async -> String? {
        let account: APIv2Account? = try? await HTTPClient.shared.getWithBearer(
            serverURL: serverURL, path: "/api/v2/account/me", bearer: bearer, timeout: ServerIdentity.probeTimeout
        )
        return account.flatMap { ServerIdentity.usable($0.username) }
    }

    func accountSwitch(serverURL: String) async -> TVApprovalAccountSwitch {
        TVApprovalAccountSwitch(await SiloAPI.shared.apiV2Client.signInOptions(serverURL: serverURL))
    }
}

/// One TV sign-in request as the approval card shows it.
struct TVApprovalRequest: Equatable, Sendable {
    /// The code grouped for display (`4821 7730`).
    let code: String
    let deviceName: String?
    /// "Apple TV", "Android TV", or nil when the platform is unknown.
    let platformLabel: String?
    let serverName: String
    let serverHost: String
    let accountName: String?
    /// Partially masked address the request came from.
    let networkHint: String?
    /// When the TV started the request; absent from older servers.
    var requestedAt: Date? = nil
}

/// Approving a TV from the phone: look the code up on one chosen server,
/// show what approving grants, then approve ("Sign in TV") or deny ("Not
/// now"), and follow the request until the TV has collected its session.
///
/// The code is looked up only on the server the user chose. Nothing here
/// tries other servers; the caller offers them when the code isn't found.
@MainActor
@Observable
final class TVApprovalModel {
    enum Phase: Equatable {
        case idle
        case lookingUp
        case review(TVApprovalRequest)
        case approving(TVApprovalRequest)
        /// Approved. `tvSignedIn` flips once the TV collected its session.
        case approved(TVApprovalRequest, tvSignedIn: Bool)
        /// The approve answer was lost: the server may have taken it or still
        /// be applying it. The card follows the request until the server
        /// says, and this model approves nothing else meanwhile.
        case unconfirmed(TVApprovalRequest)
        /// "Not now" is being sent.
        case declining(TVApprovalRequest)
        /// This device declined the request.
        case declined
        /// Someone else declined the request (another phone or the web page).
        case declinedElsewhere
        /// The TV withdrew the request: it left the screen, signed in with a
        /// password, or showed a new code.
        case canceled
        /// The chosen server has no pending request with this code.
        case notFound(serverName: String)
        case expired
        case alreadyUsed
        /// This device is no longer signed in to the chosen server.
        case needsSignIn(serverName: String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// A neutral note on the review, after the person closed the code step.
    private(set) var note: String?
    /// What signing in with another account from "Not you?" can promise on
    /// this server; nothing until the lookup has read the server's discovery.
    private(set) var accountSwitch: TVApprovalAccountSwitch = .signOut
    /// Whether that sign-in asks the provider for an account choice.
    var offersAccountChoice: Bool { accountSwitch == .chooseAccount }
    let server: ServerEntry
    /// The saved account that approves; nil is the account requests on the
    /// server use.
    let localAccountId: String?
    let code: String

    private let api: any TVApprovalAPI
    private let secondFactor: SecondFactorGuard
    private let watchInterval: Duration
    private let watchLimit: Int
    private var watchTask: Task<Void, Never>?
    /// The card as the running approval sees it: gone once it closed.
    @ObservationIgnored private var owner: SecondFactorOwner?
    /// The bearer the review was read with. Approving with another one (it
    /// was renewed, or the saved session changed) first checks that it still
    /// signs in the account the card showed.
    private var reviewedBearer: String?

    init(
        server: ServerEntry,
        code: String,
        localAccountId: String? = nil,
        api: any TVApprovalAPI = LiveTVApprovalAPI(),
        secondFactor: SecondFactorGuard = .live,
        watchInterval: Duration = .seconds(3),
        watchLimit: Int = 40
    ) {
        self.server = server
        self.localAccountId = localAccountId
        self.code = DeviceUserCode.normalized(code)
        self.api = api
        self.secondFactor = secondFactor
        self.watchInterval = watchInterval
        self.watchLimit = watchLimit
    }

    private var serverName: String { server.displayName }

    /// Whether an approval's outcome is unknown: sent and not answered, or
    /// answered with nothing. No lookup reopens the review meanwhile.
    private var approvalInDoubt: Bool {
        switch phase {
        case .approving, .unconfirmed: return true
        default: return false
        }
    }

    func lookUp() async {
        guard !approvalInDoubt else { return }
        phase = .lookingUp
        guard let bearer = await bearerOrFailure() else { return }
        do {
            let lookup = try await api.lookup(serverURL: server.url, bearer: bearer, code: code)
            guard lookup.temporary != true, lookup.clientPurpose.map({ $0 == "device_login" }) ?? true else {
                phase = .failed(AppLanguage.string(.tvPairApprovalNotForTv))
                return
            }
            switch lookup.status ?? "pending" {
            case "pending":
                let api = self.api, serverURL = server.url
                async let account = api.accountName(serverURL: serverURL, bearer: bearer)
                async let accountSwitch = api.accountSwitch(serverURL: serverURL)
                self.accountSwitch = await accountSwitch
                reviewedBearer = bearer
                let savedName = localAccountId.flatMap { api.savedAccountName(serverId: server.id, localAccountId: $0) }
                phase = .review(request(from: lookup, account: await account ?? savedName))
            case "approved", "consumed":
                phase = .alreadyUsed
            case "denied":
                phase = .declinedElsewhere
            case "canceled":
                phase = .canceled
            default: // expired
                phase = .expired
            }
        } catch {
            phase = failure(for: error, notFound: .notFound(serverName: serverName))
        }
    }

    func approve() async {
        guard case .review(let request) = phase else { return }
        phase = .approving(request)
        note = nil
        let owner = SecondFactorOwner.replacing(&owner)
        guard let bearer = await bearerOrFailure() else { return }
        if bearer != reviewedBearer {
            // The TV gets a session for whoever this bearer belongs to. If
            // that is not the account the card showed, show the card again.
            let account = await api.accountName(serverURL: server.url, bearer: bearer)
            guard let account, account == request.accountName else {
                // Nothing was sent, so the review can be read again.
                phase = .lookingUp
                await lookUp()
                return
            }
        }
        do {
            var bearer = bearer
            try await secondFactor.run(for: owner, subject: SecondFactorGuard.subject(account: request.accountName,
                                                                                      server: request.serverName),
                                       until: { [weak self] in await self?.requestEnds() },
                                       verify: { [api, server, localAccountId] answer in
                // A recovery code works once: not for a TV that stopped waiting.
                if answer.method == .recoveryCode, (try? await self.requestHasEnded()) == true { owner.end() }
                // Entering a code can outlast the bearer. The same saved
                // account's next one then answers and repeats.
                if localAccountId != nil,
                   case .token(let renewed) = await api.bearer(serverId: server.id, localAccountId: localAccountId),
                   !renewed.isEmpty { bearer = renewed }
                guard !owner.isGone else { throw CancellationError() }
                try await api.verifySecondFactor(serverURL: server.url, bearer: bearer, answer: answer)
            }) {
                try await api.approve(serverURL: server.url, bearer: bearer, code: code)
            }
            phase = .approved(request, tvSignedIn: false)
            watch(request, bearer: bearer)
        } catch let error as SecondFactorError where error == .canceled || error == .notShown {
            phase = .review(request)
            note = error.message
        } catch SecondFactorError.superseded {
            // Say what became of the request.
            phase = .lookingUp
            await lookUp()
        } catch {
            // An approval is sent once. A 404 after a successful lookup
            // means the request expired in between.
            guard error is URLError else {
                phase = failure(for: error, notFound: .expired)
                return
            }
            // The answer was lost, not the approval: follow the request
            // until the server says what happened. The phone never sends
            // approve again by itself.
            phase = .unconfirmed(request)
            watch(request, bearer: bearer)
        }
    }

    /// "Not now": deny the request. The TV stops waiting and says the
    /// sign-in was declined. `declined` shows only once the server took it.
    func decline() async {
        guard case .review(let request) = phase else { return }
        phase = .declining(request)
        guard let bearer = await bearerOrFailure() else { return }
        do {
            try await api.deny(serverURL: server.url, bearer: bearer, code: code)
            phase = .declined
        } catch {
            phase = failure(for: error, notFound: .expired)
        }
    }

    /// Returns once the request no longer waits for an approval. The server
    /// decides how long that is, 30 minutes at most: this returns then too,
    /// so a server that can't be reached isn't asked forever. Asks less often
    /// after the first minute; lookups are rate-limited.
    private func requestEnds() async {
        let start = ContinuousClock.now
        let end = start + watchInterval * 600
        var pause = watchInterval
        while true {
            try? await Task.sleep(until: min(.now + pause, end), clock: .continuous)
            guard !Task.isCancelled, .now < end else { return }
            pause = start.duration(to: .now) < watchInterval * 20 ? watchInterval : watchInterval * 5
            do {
                if try await requestHasEnded() { return }
            } catch APIv2Error.problem(let problem) {
                pause = max(pause, .seconds(problem.retryAfter ?? 0))
            } catch {}
        }
    }

    /// Whether the request no longer waits for an approval, or the server
    /// refuses to say. Uses the bearer of now: entering a code can outlast one.
    private func requestHasEnded() async throws -> Bool {
        switch await api.bearer(serverId: server.id, localAccountId: localAccountId) {
        case .token(let bearer) where !bearer.isEmpty:
            do {
                let status = try await api.lookup(serverURL: server.url, bearer: bearer, code: code).status
                return status.map { $0 != "pending" } ?? false
            } catch APIv2Error.problem(let problem) where [401, 403, 404, 410].contains(problem.status) {
                return true
            }
        case .token, .rejected: return true
        case .providerUnavailable, .unreachable: return false
        }
    }

    func stop() {
        owner?.end()
        watchTask?.cancel()
        watchTask = nil
    }

    /// Follow the request until the TV collected its session, so the card
    /// can say "Your TV is signed in", or, after a lost approve answer,
    /// until the server shows whether it took the approval. Bounded;
    /// lookups are rate-limited.
    private func watch(_ request: TVApprovalRequest, bearer: String) {
        watchTask?.cancel()
        let api = self.api, server = self.server, code = self.code
        let interval = watchInterval, limit = watchLimit
        watchTask = Task { @MainActor [weak self] in
            for _ in 0..<limit {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                let status = try? await api.lookup(serverURL: server.url, bearer: bearer, code: code).status
                guard let self else { return }
                switch self.phase {
                case .approved, .unconfirmed: break
                default: return
                }
                switch status {
                case "approved"?:
                    if case .unconfirmed = self.phase { self.phase = .approved(request, tvSignedIn: false) }
                    continue
                case "consumed"?:
                    self.phase = .approved(request, tvSignedIn: true)
                    return
                case "denied"?:
                    self.phase = .declinedElsewhere
                    return
                case "canceled"?:
                    self.phase = .canceled
                    return
                case "expired"?:
                    self.phase = .expired
                    return
                default:
                    continue
                }
            }
        }
    }

    private func request(from lookup: DeviceLookupResponse, account: String?) -> TVApprovalRequest {
        TVApprovalRequest(
            code: DeviceUserCode.display(ServerIdentity.usable(lookup.userCode) ?? code),
            deviceName: ServerIdentity.usable(lookup.deviceName),
            platformLabel: Self.platformLabel(lookup.devicePlatform),
            serverName: ServerIdentity.usable(lookup.serverName) ?? serverName,
            serverHost: TVSignInPresentation.host(of: server.url),
            accountName: account,
            networkHint: ServerIdentity.usable(lookup.ipAddressHint),
            requestedAt: lookup.requestedAt
        )
    }

    /// The server's bearer, or nil after setting the phase that says why
    /// there is none. Only a session the server refused asks the person to
    /// sign in again; an outage keeps the session and says so.
    private func bearerOrFailure() async -> String? {
        switch await api.bearer(serverId: server.id, localAccountId: localAccountId) {
        case .token(let token) where !token.isEmpty:
            return token
        case .token, .rejected:
            phase = .needsSignIn(serverName: serverName)
        case .providerUnavailable:
            phase = .failed(ExternalSignInError.reasonText("provider_unavailable"))
        case .unreachable:
            phase = .failed(unreachableMessage)
        }
        return nil
    }

    private var unreachableMessage: String { AppLanguage.string(.tvPairApprovalUnreachable(serverName)) }

    private func failure(for error: Error, notFound: Phase) -> Phase {
        if let requirement = UpdateRequirement(error) { return .failed(requirement.message) }
        if let message = SecondFactorError.message(for: error) { return .failed(message) }
        let status: Int?
        switch error {
        case APIv2Error.problem(let problem): status = problem.status
        case APIv2Error.httpStatus(let code): status = code
        default: status = nil
        }
        switch status {
        case 404?: return notFound
        case 410?: return .expired
        case 409?: return .alreadyUsed
        case 401?: return .needsSignIn(serverName: serverName)
        case 429?: return .failed(AppLanguage.string(.tvSignInErrorRateLimited))
        case 503? where Self.isProviderUnavailable(error):
            return .failed(ExternalSignInError.reasonText("provider_unavailable"))
        default:
            if error is URLError { return .failed(unreachableMessage) }
            return .failed(AppLanguage.string(.tvPairApprovalServerFailed(serverName)))
        }
    }

    nonisolated static func isProviderUnavailable(_ error: Error) -> Bool {
        if case APIv2Error.problem(let problem) = error { return problem.identifier == "provider_unavailable" }
        return false
    }

    /// The TV family named by the request's platform.
    nonisolated static func platformLabel(_ platform: String?) -> String? {
        switch platform?.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "tvos"?: return "Apple TV"
        case "androidtv"?, "android_tv"?, "googletv"?, "google_tv"?: return "Android TV"
        case "roku"?: return "Roku"
        default: return nil
        }
    }
}
