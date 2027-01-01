import Foundation

/// Thin service layer for auth / profile operations backed by the native
/// Swift `HTTPClient`.
///
/// Shares the same token/profile storage as `SiloAPI` via
/// ``TokenStore/shared``. Server metadata lives in `ServerRegistry`; active
/// profile identity is a separate current-user request scope coordinated with
/// `ProfileLaunchPreferences`.
final class AuthService: @unchecked Sendable {
    static let shared = AuthService()
    private let defaults: SharedDefaults
    private let serverIdentityResolver: ServerIdentityResolver
    private let serverRegistry: ServerRegistry
    private let launchPreferences: ProfileLaunchPreferences
    private let restoredSessionValidator: RestoredSessionValidator
    private let contractProbe: APIv2Probe
    private let apiV2Client: APIv2Client
    private let httpClient: HTTPClient
    private let tokenStore: TokenStore
    private let accounts: AccountStore
    private let purgeDiagnostics: @Sendable (String) async -> Bool
    /// Turns the signed-out account's push registration off
    /// (`ApplePushRegistrationCoordinator.unregister(signingOutActiveAccount:)`).
    private let unregisterPush: @Sendable (String) async -> Void
    /// Turns it back on after a sign-out that did not happen (`ApplePushRegistrationCoordinator.restore`).
    private let restorePush: @Sendable (String) async -> Void
    private let isAppOnScreen: @MainActor @Sendable () -> Bool

    enum SignOutAuthorization: Equatable, Sendable {
        case allowed(account: RefreshAccountIdentity?)
        case refused
    }

    /// What `signOut()` did, and which account it removed so callers can
    /// delete the local data keyed by it.
    struct SignOutResult: Equatable, Sendable {
        let outcome: SignOutOutcome
        /// Nil when nothing was signed out (`.refused`) or the server had no
        /// saved account.
        let localAccountId: String?
    }

    enum SignOutOutcome: Equatable, Sendable {
        /// Credentials were cleared and the canonical record was invalidated.
        case completed
        /// Credentials were invalidated, but local diagnostics could not be erased.
        case diagnosticsCleanupFailed
        /// Nothing was changed: the sign-out was not authorised or the
        /// active identity changed while it ran.
        case refused
        /// Process-local credentials were cleared but the canonical record
        /// could not be invalidated, so the session can return after a
        /// relaunch. The caller should leave the signed-in UI but must not
        /// report a durable sign-out.
        case localOnly
    }

    init(
        serverIdentityResolver: ServerIdentityResolver = ServerIdentityResolver(),
        serverRegistry: ServerRegistry = .shared,
        launchPreferences: ProfileLaunchPreferences = .shared,
        restoredSessionValidator: RestoredSessionValidator = .live,
        contractProbe: APIv2Probe = APIv2Probe(),
        apiV2Client: APIv2Client = SiloAPI.shared.apiV2Client,
        httpClient: HTTPClient = .shared,
        tokenStore: TokenStore = .shared,
        defaults: SharedDefaults = .shared,
        accounts: AccountStore = .shared,
        purgeDiagnostics: @escaping @Sendable (String) async -> Bool = { serverID in
            #if os(iOS) || os(tvOS)
            return DiagnosticsCoordinator.shared.purgeDiagnosticsForServerRegistryID(serverID)
            #else
            return true
            #endif
        },
        unregisterPush: @escaping @Sendable (String) async -> Void = { serverID in
            #if os(iOS)
            // Only the signed-out account's: another account on the server
            // may hold the installation.
            await ApplePushRegistrationCoordinator.shared.unregister(serverID: serverID, signingOutActiveAccount: true)
            #endif
        },
        restorePush: @escaping @Sendable (String) async -> Void = { serverID in
            #if os(iOS)
            await ApplePushRegistrationCoordinator.shared.restore(serverID: serverID)
            #endif
        },
        isAppOnScreen: @escaping @MainActor @Sendable () -> Bool = { ProfileLaunchPreferences.isAppOnScreen }
    ) {
        self.serverIdentityResolver = serverIdentityResolver
        self.serverRegistry = serverRegistry
        self.launchPreferences = launchPreferences
        self.restoredSessionValidator = restoredSessionValidator
        self.contractProbe = contractProbe
        self.apiV2Client = apiV2Client
        self.httpClient = httpClient
        self.tokenStore = tokenStore
        self.defaults = defaults
        self.accounts = accounts
        self.purgeDiagnostics = purgeDiagnostics
        self.unregisterPush = unregisterPush
        self.restorePush = restorePush
        self.isAppOnScreen = isAppOnScreen
    }

    /// Runs the v2 contract probe for `serverId` and records the verdict.
    /// The generation is issued before the await so an older probe that
    /// finishes after a newer one cannot overwrite its verdict; the monitor
    /// also drops the result unless `serverId` is still the active server.
    /// Only `.v2` and `.updateServer` change the verdict; a transport or HTTP
    /// failure leaves the previous one in place (a timeout is not an old
    /// server). Nothing here throws: the verdict closes the v2 gate, and
    /// gated calls then report that the server needs an update.
    private func recordContractVerdict(serverId: String, serverURL: String) async {
        let generation = await ConnectionMonitor.shared.beginContractProbe(serverId: serverId)
        let result = await contractProbe.probe(serverURL: serverURL)
        await ConnectionMonitor.shared.noteContractProbe(result, serverId: serverId, generation: generation)
    }

    // MARK: - Stored State Accessors

    /// Active server URL. Read-only: changing the active server goes
    /// through `ServerRegistry.switchTo`, which mirrors the URL to the
    /// legacy `UserDefaults["serverUrl"]` slot for sync readers.
    var serverUrl: String { ServerRegistry.shared.activeServerUrl }

    /// Active request profile. Mutations must use the transition APIs below so
    /// profile ID, verification proof, caches, diagnostics, and Top Shelf stay
    /// on one identity boundary.
    var profileId: String? { defaults.string(forKey: SharedStorage.profileIdKey) }

    var hasServer: Bool { serverRegistry.hasActiveServer }

    /// The active server's signed-in account, read from `AccountStore` as
    /// `TokenStore` reads it. Nil when signed out, when it needs signing in
    /// again, and when it can't be read.
    var activeAccount: Account? {
        guard let server = serverRegistry.activeServer,
              let account = try? accounts.activeAccount(onServer: server.id),
              account.isSignedIn, account.origin == ServerRegistry.normalize(url: server.url) else { return nil }
        return account
    }

    /// The server's user ID for the active account. Nil when signed out or
    /// for a migrated account no verified read has named yet.
    var accountID: String? { activeAccount?.serverUserId }

    var isLoggedIn: Bool { activeAccount != nil }

    /// The account open on the active server: `activeAccount` while it is
    /// also the selected one. Nil after signing out of the account in use,
    /// even when another account on the server stays signed in: requests
    /// use none until that one is chosen (spec §4.4).
    var openAccount: Account? {
        guard let account = activeAccount,
              scope?.localAccountId == account.localAccountId else { return nil }
        return account
    }

    var hasProfile: Bool { profileId != nil }

    /// The server, account and profile selected now.
    var scope: AccountScope? { AccountScope.current(defaults: defaults) }

    // MARK: - Server Check

    /// Probe a candidate server: set it as the active server URL,
    /// identify it via native branding, register the entry, and
    /// return the setup status so the caller can decide between initial
    /// setup and login.
    ///
    /// Candidate probes use their explicit URL and no active credentials.
    /// Global registry/default/token routing changes only after setup status
    /// succeeds. If both optional identity probes fail, the display name
    /// falls back to the URL. A v1-only server fails the setup read with
    /// `APIv2Error.serverUpdateRequired`, so it is never committed.
    ///
    /// A plain-HTTP candidate that redirects to HTTPS on its own host, or on
    /// its name completed with a domain (an overlay provider's bare name), is
    /// committed as that HTTPS origin: the redirect answers reads only, so
    /// saving the typed URL would fail sign-in.
    ///
    /// Cancelling the calling task stops the probes and throws with nothing
    /// saved. Once setup status has answered it is too late: the check goes
    /// on to save the server and make it active, as if nobody had cancelled.
    func checkServer(url: String) async throws -> APIv2SetupStatus {
        var normalized = ServerRegistry.normalize(url: url)
        if normalized.lowercased().hasPrefix("http://"),
           let secure = await OverlayNameResolver(timeout: ServerIdentity.probeTimeout).secureOrigin(redirectedFrom: normalized) {
            normalized = secure
        }
        try Task.checkCancellation()
        let id = ServerRegistry.serverId(for: normalized)

        // Probe the candidate by explicit URL without touching the active
        // defaults or credential slot. This prevents candidate discovery from
        // exposing a global A/B routing mixture to unrelated requests.
        let fetchedName = await serverIdentityResolver.fetchServerName(serverURL: normalized)
        try Task.checkCancellation()
        // Best effort: an older server has no identity and the entry simply
        // stays unmatched across addresses until it is upgraded.
        let verifiedServerId = await serverIdentityResolver.fetchServerIdentity(serverURL: normalized)
        try Task.checkCancellation()

        // Commit only after the candidate proves it can serve setup status.
        let status = try await apiV2Client.setupStatus(serverURL: normalized)
        try Task.checkCancellation()

        // Success: upsert the registry entry and make it active.
        let entry = ServerEntry(
            id: id,
            url: normalized,
            fetchedName: fetchedName,
            lastUsedAt: Date(),
            verifiedServerId: verifiedServerId
        )
        // The candidate has answered, so a cancellation from here on is too
        // late: saving it and making it active run in a task of their own and
        // finish as they would for a check nobody cancelled. A switch that
        // stopped partway would leave the server saved but not active.
        let saved = try await Task {
            // A saved entry for the same origin keeps its own id.
            guard let saved = serverRegistry.addOrUpdate(entry) else {
                throw ServerRegistryError.persistenceFailed
            }
            if serverRegistry.activeServerId != saved.id {
                guard await serverRegistry.switchTo(serverId: saved.id) else {
                    throw ServerRegistryError.persistenceFailed
                }
            }
            return saved
        }.value
        // Now that the candidate is the active server, establish the v2
        // contract verdict the pilot gate reads. Recorded after the switch so
        // a candidate that is not committed never touches the active verdict.
        // A cancelled caller cuts this read short and still hears that the
        // server is active; the app reads the verdict again when it reacts
        // to the new active server (`refreshActiveServerName`).
        await recordContractVerdict(serverId: saved.id, serverURL: saved.url)

        return status
    }

    /// Refreshes the active registry entry from the server's native branding.
    /// The identity check prevents a slow response from one server renaming a
    /// different server after the user switches destinations.
    func refreshActiveServerName() async {
        guard let server = serverRegistry.activeServer else { return }
        let serverId = server.id
        // Refreshing the cached identity is the other moment the contract
        // verdict is (re)established: server switch, foreground return, and
        // unreachable->reachable recovery all come through here.
        await recordContractVerdict(serverId: serverId, serverURL: server.url)
        guard serverRegistry.activeServerId == serverId else { return }
        await refreshVerifiedServerId(for: server)
        guard serverRegistry.activeServerId == serverId else { return }
        guard let name = await serverIdentityResolver.fetchServerName(serverURL: server.url),
              serverRegistry.activeServerId == serverId else {
            return
        }
        serverRegistry.updateFetchedName(for: serverId, fetchedName: name)
    }

    /// Re-runs the contract probe for the active server and records the
    /// verdict under the usual generation and active-server rules. The
    /// restored-session validator calls this when a v2 read succeeds while
    /// the verdict still says v1-only, so an in-place upgrade clears it.
    func recheckActiveServerContract() async {
        guard let server = serverRegistry.activeServer else { return }
        await recordContractVerdict(serverId: server.id, serverURL: server.url)
    }

    /// Learns (or re-learns) the deployment identity behind a saved server so
    /// SiloRemote and companion pairing can recognise it at other addresses.
    /// Servers added before the identity contract pick it up here on their
    /// next activation or foreground refresh.
    func refreshVerifiedServerId(for server: ServerEntry) async {
        guard let identity = await serverIdentityResolver.fetchServerIdentity(serverURL: server.url) else {
            return
        }
        serverRegistry.updateVerifiedServerId(for: server.id, verifiedServerId: identity)
    }

    /// The active server's verified deployment identity, learned now when the
    /// entry has none yet. Browser sign-in checks the app redirect's `server`
    /// against it, so a flow finished by another server is refused. Nil when
    /// the server cannot say, and when the active server changed meanwhile.
    func verifiedIdentityOfActiveServer() async -> String? {
        guard let server = serverRegistry.activeServer else { return nil }
        if let known = ServerIdentity.usable(server.verifiedServerId) { return known }
        await refreshVerifiedServerId(for: server)
        guard serverRegistry.activeServerId == server.id else { return nil }
        return ServerIdentity.usable(serverRegistry.activeServer?.verifiedServerId)
    }

    /// What the login screen offers on the active server: browser providers
    /// and whether the password form shows. Never throws; nil when discovery
    /// could not be read (see `APIv2Client.signInOptions(serverURL:)`).
    func signInOptions() async -> SignInOptions? {
        let url = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return .passwordOnly }
        return await apiV2Client.signInOptions(serverURL: url)
    }

    /// Whether the login screen offers "Forgot password?" on the active
    /// server: it emails reset links on request. False on a server that
    /// predates the capability; nil when it could not be read.
    func passwordResetAvailable() async -> Bool? {
        let url = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return false }
        return await apiV2Client.passwordResetAvailable(serverURL: url)
    }

    /// Asks the active server to email a reset link to the account `login`
    /// names (`POST /api/v2/password-resets`). Succeeds whether or not an
    /// account matched.
    func requestPasswordReset(login: String) async throws {
        try await apiV2Client.requestPasswordReset(login: login)
    }

    /// Validate a Keychain-restored account without changing the remembered
    /// server entry. Temporary failures return `indeterminate`; only the
    /// existing HTTP refresh policy may invalidate a terminally rejected
    /// credential while the account probe is in flight.
    func validateRestoredSession(
        expected: RefreshAccountIdentity
    ) async -> RestoredSessionValidationResult {
        await restoredSessionValidator.validate(expected: expected)
    }

    // MARK: - Authentication

    /// Password sign-in through `POST /api/v2/auth/login`. The token pair
    /// names the account it authenticates, so the session is installed with
    /// that verified account id. A v1-only server is refused before the
    /// request leaves the device (`APIv2Error.serverUpdateRequired`).
    ///
    /// Throws `PendingSecondFactor` when the password was right and the
    /// account uses two-step sign-in; `completeSecondFactor` goes on from it.
    ///
    /// `support` is the read the sign-in screen started. Without one for this
    /// server it starts now. A sign-in waits a second for either, then goes on
    /// as it did before two-step sign-in. Once `form` is gone, it does not send
    /// the password again.
    func login(username: String, password: String, support: SecondFactorSupport? = nil,
               form: SecondFactorOwner? = nil) async throws {
        try await signIn { [apiV2Client] expectedAccount in
            let url = expectedAccount.serverURL
            let read = if let support, support.serverURL == url { support } else {
                apiV2Client.secondFactorSupport(serverURL: url)
            }
            let known = await read.signIn(within: APIv2Client.submitCapabilityWait)
            func send(asksSecondFactor: Bool) async throws -> APIv2LoginTokens {
                try await apiV2Client.login(username: username, password: password,
                    asksSecondFactor: asksSecondFactor, expectedAccount: expectedAccount)
            }
            do {
                do {
                    return try await send(asksSecondFactor: known == true)
                } catch APIv2Error.problem(let problem) where known == nil && problem.identifier == "local_login_disabled" {
                    // A server refuses an app that can't take the code in the
                    // same words. Find out which it is before saying so.
                    let takesCode = await apiV2Client.acceptsSecondFactor(serverURL: url)
                    guard await form?.isGone != true else { throw SecondFactorError.superseded }
                    switch takesCode {
                    case true?: return try await send(asksSecondFactor: true)
                    case false?: throw APIv2Error.problem(problem)
                    case nil: throw SecondFactorError.unreachable
                    }
                }
            } catch APIv2Error.problem(let problem) where problem.identifier == "second_factor_required" {
                guard let challenge = problem.secondFactor?.challenge, !challenge.isEmpty else {
                    throw APIv2Error.problem(problem)
                }
                let methods = SecondFactorMethod.known(in: problem.secondFactor?.methods)
                guard !methods.isEmpty else { throw SecondFactorError.noKnownMethod }
                throw PendingSecondFactor(challenge: challenge, methods: methods, expectedAccount: expectedAccount)
            }
        }
    }

    /// Starts to read what the active server says about two-step sign-in.
    func secondFactorSupport() async -> SecondFactorSupport? {
        await tokenStore.refreshAccountIdentity().map { apiV2Client.secondFactorSupport(serverURL: $0.serverURL) }
    }

    /// Answers the second step of a password sign-in and installs the session
    /// as `login` does. `mayInstall` is asked once the server accepted the
    /// code: false when the person left meanwhile, and then nothing is
    /// installed.
    func completeSecondFactor(_ pending: PendingSecondFactor, answer: SecondFactorAnswer,
                              mayInstall: @MainActor () -> Bool) async throws {
        let tokens = try await apiV2Client.completeLoginSecondFactor(pending, answer: answer)
        guard await mayInstall() else { throw CancellationError() }
        try await install(tokens, expectedAccount: pending.expectedAccount)
    }

    /// Network identity sign-in (`signInWithNetworkIdentity`) through
    /// `provider`, a network provider discovery listed for the active server:
    /// `{}` posted to its sign-in path on the saved base URL, with no password
    /// and no bearer. The provider's network says who owns this device. The
    /// token pair is installed exactly as a password sign-in's.
    func signInWithNetworkIdentity(_ provider: APIv2AuthProvider) async throws {
        guard let apiPath = NetworkSignIn.apiPath(of: provider) else {
            throw HTTPError.invalidURL(provider.networkSignInPath ?? "")
        }
        try await signIn { [apiV2Client] expectedAccount in
            try await apiV2Client.signInWithNetworkIdentity(apiPath: apiPath, expectedAccount: expectedAccount)
        }
    }

    /// A sign-in that answers a token pair for the active server, installed
    /// under the account identity captured before the request was sent.
    private func signIn(
        _ request: (RefreshAccountIdentity) async throws -> APIv2LoginTokens
    ) async throws {
        guard let expectedAccount = await tokenStore.refreshAccountIdentity() else {
            throw HTTPError.serverUrlNotConfigured
        }
        try await install(try await request(expectedAccount), expectedAccount: expectedAccount)
    }

    private func install(_ tokens: APIv2LoginTokens, expectedAccount: RefreshAccountIdentity) async throws {
        try await installSession(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            accountID: tokens.user.id,
            username: tokens.user.username,
            expectedAccount: expectedAccount
        )
    }

    /// A new login clears the prior profile. Failed installation restores the
    /// previous session before releasing the identity transition.
    ///
    /// `accountID` is the account the server said the tokens authenticate
    /// (v2 `TokenPair.user.id`); it binds the session so durable account work
    /// can capture it. Signing in as a saved account refreshes it. Any other
    /// account on the server stays beside it (`signInReplacesOtherAccounts`).
    @discardableResult
    func installSession(
        accessToken: String,
        refreshToken: String,
        accountID: String,
        username: String? = nil,
        expectedAccount: RefreshAccountIdentity
    ) async throws -> AccountSignInResult {
        guard let transitionLease = await httpClient.beginIdentityTransition() else {
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
            await httpClient.cancelInFlightRequests()
            try Task.checkCancellation()
            // The owner check, proof deletion and any rollback belong to
            // the same TokenStore turn as the account write.
            let result = try await tokenStore.installAccountSession(
                accessToken: accessToken,
                refreshToken: refreshToken,
                accountID: accountID,
                username: username,
                replacingOtherAccounts: Self.signInReplacesOtherAccounts,
                expectedAccount: expectedAccount
            )
            launchPreferences.clearRememberedProfile(
                forAccounts: [result.account.localAccountId] + result.removedAccountIds
            )
            await clearAllCaches()
            await httpClient.endIdentityTransition(transitionLease)
            return result
        } catch {
            await httpClient.endIdentityTransition(transitionLease)
            throw error
        }
    }

    /// Whether a sign-in replaces the server's other saved accounts. Every
    /// platform keeps them all: Change Account lists each one.
    static var signInReplacesOtherAccounts: Bool { false }

    // MARK: - Profiles

    /// The active account's profiles. Each fresh list is also cached on the
    /// account with its profile limit, so the profile picker can draw it
    /// offline and the profile menu knows whether another profile fits.
    func getProfiles() async throws -> [UserProfile] {
        let expectedAccount = await tokenStore.refreshAccountIdentity()
        let list = try await SiloAPI.shared.householdProfileList()
        if let expectedAccount,
           await tokenStore.updateCachedProfiles(
               list.profiles.map(AccountProfile.init), maxProfiles: list.maxProfiles, expected: expectedAccount
           ) {
            // The profile menu draws its profile row from the saved account.
            await AccountDirectory.shared.reload()
        }
        return list.profiles
    }

    // MARK: - Temporary password

    /// `GET /api/v2/account/me`, which a session holding a temporary
    /// password may read.
    func currentAccount() async throws -> APIv2Account {
        try await apiV2Client.currentUser()
    }

    /// The active account's limits for a new password, from the server's
    /// capability document; the server's documented defaults when that
    /// can't be read.
    func passwordRequirements() async -> PasswordRequirements {
        guard let expectedAccount = await tokenStore.refreshAccountIdentity(),
              let capability = try? await apiV2Client.passwordCapability(expectedAccount: expectedAccount) else {
            return .serverDefault
        }
        return PasswordRequirements(capability)
    }

    /// Replaces the active account's password. For an account holding a
    /// temporary password, `refreshSessionAfterPasswordChange` must follow
    /// before anything else succeeds.
    func changePassword(current: String, new: String) async throws {
        guard let expectedAccount = await tokenStore.refreshAccountIdentity() else {
            throw HTTPError.requestIdentityChanged
        }
        try await apiV2Client.changePassword(current: current, new: new, expectedAccount: expectedAccount)
    }

    /// Swaps the access token that changed a temporary password for one the
    /// server no longer restricts. False when the refresh did not complete.
    func refreshSessionAfterPasswordChange() async -> Bool {
        (try? await httpClient.refreshActiveSession()) ?? false
    }

    func selectProfile(
        profileId: String,
        pin: String? = nil,
        requiresPIN: Bool = false,
        rememberSelection: Bool = true,
        pickerAccount: RefreshAccountIdentity? = nil
    ) async throws {
        guard let expectedAccount = await TokenStore.shared.refreshAccountIdentity() else {
            throw ProfileTransitionError.noActiveAccount
        }
        // An external picker must not replace a choice made on the phone
        // while its account or profile list was loading.
        if let pickerAccount, pickerAccount != expectedAccount {
            throw ProfileTransitionError.identityChanged
        }
        guard !(await TokenStore.shared.hasTemporaryScope()) else {
            throw ProfileTransitionError.temporaryIdentityActive
        }

        let profileToken = try await SiloAPI.shared.verifyProfileSelection(
            profileId: profileId,
            pin: pin
        )
        if requiresPIN, profileToken == nil {
            throw ProfileTransitionError.missingPINProof
        }
        if pickerAccount != nil, profileToken == nil {
            // Closing playback and flushing the previous profile can take
            // seconds. Confirm eligibility after that work, before publishing
            // an identity that local downloads and the phone can use.
            let profiles = try await apiV2Client.householdProfiles()
            guard let target = profiles.first(where: { $0.id == profileId }) else {
                throw ProfileTransitionError.identityChanged
            }
            guard !target.hasPin else { throw ProfileTransitionError.missingPINProof }
        }
        try await activateProfile(
            profileID: profileId,
            profileToken: profileToken,
            requiresPIN: requiresPIN,
            rememberSelection: rememberSelection,
            expectedAccount: expectedAccount,
            requiringNoOpenProfile: pickerAccount != nil
        )
        await MainActor.run { SessionConfiguration.shared.seed() }
    }

    /// Checks the open profile's PIN and replaces its stored proof with the
    /// one the server returns for it, for an action that PIN gates while the
    /// profile stays open (Add Profile in the profile menu). The same server
    /// check `selectProfile` makes, without its reset of profile-scoped
    /// state: the identity is unchanged, only its proof, which goes stale
    /// when the PIN is set or changed on another device after the profile
    /// was opened. Nothing remembered changes.
    ///
    /// The profile can be closed or replaced while the server checks the PIN
    /// (Every Time on a return from the background). The token store commits
    /// the proof only if that profile is still the open one, so a late
    /// answer never puts it back.
    ///
    /// - Parameter verify: the server's check of the PIN, returning the
    ///   profile's new proof. Tests replace it.
    func renewOpenProfileProof(
        profileId: String,
        pin: String,
        verify: @Sendable (_ profileId: String, _ pin: String) async throws -> String? = {
            try await SiloAPI.shared.verifyProfileSelection(profileId: $0, pin: $1)
        }
    ) async throws {
        guard let expectedAccount = await tokenStore.refreshAccountIdentity() else {
            throw ProfileTransitionError.noActiveAccount
        }
        guard !(await tokenStore.hasTemporaryScope()) else {
            throw ProfileTransitionError.temporaryIdentityActive
        }
        // No PIN is sent for a profile that isn't open. Whether it still is
        // when the answer arrives is the token store's check.
        guard await tokenStore.getProfileId() == profileId else {
            throw ProfileTransitionError.identityChanged
        }
        let answer: String?
        do {
            answer = try await verify(profileId, pin)
        } catch HTTPError.authorityChanged, HTTPError.requestIdentityChanged {
            // The request's owner fence saw the profile change first.
            throw ProfileTransitionError.identityChanged
        }
        guard let proof = answer else {
            throw ProfileTransitionError.missingPINProof
        }
        guard await tokenStore.renewProfileProof(proof, forProfile: profileId, expectedAccount: expectedAccount) else {
            throw ProfileTransitionError.identityChanged
        }
    }

    /// Resolve the active server's launch policy. Returns `true` only when a
    /// complete remembered identity was restored; callers otherwise present
    /// Who's Watching, or Change Account at a cold launch that requires a
    /// choice while several accounts are saved, retaining the account session.
    func resolveActiveProfileForSession() async -> Bool {
        guard let transitionLease = await HTTPClient.shared.beginIdentityTransition() else {
            return false
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileWillChange()
        #endif
        await HTTPClient.shared.cancelInFlightRequests()
        let resolved = await resolveActiveProfileForSession(holding: transitionLease)
        await HTTPClient.shared.endIdentityTransition(transitionLease)
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileDidChange()
        #endif
        return resolved
    }

    /// Resolve launch policy while a server transition already owns the HTTP
    /// identity gate. The gate stays closed until the destination's profile
    /// ID and proof have been committed (or deliberately cleared).
    func resolveActiveProfileForSession(
        holding transitionLease: HTTPIdentityTransitionLease
    ) async -> Bool {
        guard await httpClient.isIdentityTransitionActive(transitionLease) else {
            return false
        }
        guard let expectedAccount = await tokenStore.refreshAccountIdentity(),
              let localAccountID = expectedAccount.localAccountId,
              let accountEpoch = await tokenStore.getOrCreateAccountEpoch() else {
            return false
        }
        let profileToken = await tokenStore.getProfileToken()
        let knownProfileIDs: Set<String>? = await MainActor.run {
            ResponseCache.shared
                .get(CacheKey.profiles, as: [UserProfile].self)
                .map { Set($0.map(\.id)) }
        }
        let resolution = launchPreferences.state.resolution(
            forAccount: localAccountID,
            accountEpoch: accountEpoch,
            hasStoredProfileToken: profileToken != nil,
            knownProfileIDs: knownProfileIDs
        )
        if case .needsSelection = resolution,
           let remembered = launchPreferences.rememberedProfile(forAccount: localAccountID),
           knownProfileIDs?.contains(remembered.profileID) == false {
            launchPreferences.clearRememberedProfile(forAccount: localAccountID)
        }

        switch resolution {
        case .needsSelection:
            let committed = await tokenStore.deactivateProfile(
                expectedAccount: expectedAccount
            )
            if committed {
                // Cold return records may require the profile picker. Keep
                // them until the selected identity can validate ownership;
                // explicit in-app profile changes clear them before this path.
                await clearPerProfileCaches(preservingTrailerReturn: true, preservingWatchPartyRecent: true)
            }
            return false

        case .restore(let remembered):
            let committed = await tokenStore.activateProfile(
                profileID: remembered.profileID,
                profileToken: remembered.requiredPINAtSelection ? profileToken : nil,
                expectedAccount: expectedAccount
            )
            if committed {
                // With nobody at the screen the interval away goes on, and
                // opening the app settles it.
                let isOnScreen = await isAppOnScreen()
                guard !isOnScreen || launchPreferences.clearBackgroundedAt() else {
                    _ = await tokenStore.deactivateProfile(
                        expectedAccount: expectedAccount,
                        expectedProfileID: remembered.profileID
                    )
                    await clearPerProfileCaches()
                    return false
                }
                // Restore the same remembered identity without discarding its
                // pending trailer handoff or its authority-scoped recent party.
                await clearPerProfileCaches(preservingTrailerReturn: true, preservingWatchPartyRecent: true)
                return true
            } else {
                _ = await tokenStore.deactivateProfile(
                    expectedAccount: expectedAccount
                )
                return false
            }
        }
    }

    /// Persist an explicit switch request before clearing request identity so
    /// killing the app on the picker cannot make Automatic silently restore
    /// the previous profile.
    /// `expectedProfileID` refuses the switch if another profile opened
    /// meanwhile.
    func beginExplicitProfileSelection(
        expectedProfileID: String? = nil,
        pickerAccount: RefreshAccountIdentity? = nil
    ) async -> Bool {
        await PlayerSettings.shared.flushPendingDeviceSettings()
        return await deactivateProfile(
            markSelectionRequired: true,
            expectedProfileID: expectedProfileID,
            pickerAccount: pickerAccount
        )
    }

    #if os(tvOS)
    /// The open profile and its proof, captured in one actor turn, for
    /// reopening it if the person backs out of the picker. Nil while a
    /// temporary remote-playback identity owns requests: the switch ends it
    /// first, and the profile to reopen is the persistent one underneath.
    func openProfileForSwitch() async -> ClosedProfile? {
        guard let open = await TokenStore.shared.captureOrdinaryRequestAuth(),
              case .persistentServer = open.credentialOwner,
              let profileID = open.profileId else { return nil }
        return ClosedProfile(account: open.account, profileID: profileID, profileToken: open.profileToken)
    }

    /// Reopens the profile an explicit switch closed, with the proof it had,
    /// when the person leaves the picker without choosing (Apple TV Back).
    /// Commits as a selection does, so the next cold launch follows the
    /// launch setting again instead of the switch's pending picker.
    func reopenProfile(_ closed: ClosedProfile) async throws {
        guard !(await TokenStore.shared.hasTemporaryScope()) else {
            throw ProfileTransitionError.temporaryIdentityActive
        }
        // The switch kept the remembered record, which says whether this
        // profile needed its PIN when it was chosen.
        let remembered = launchPreferences.rememberedProfile(forAccount: closed.account.localAccountId)
        let requiresPIN: Bool
        if let remembered, remembered.profileID == closed.profileID {
            requiresPIN = remembered.requiredPINAtSelection
        } else {
            requiresPIN = closed.profileToken != nil
        }
        try await activateProfile(
            profileID: closed.profileID,
            profileToken: closed.profileToken,
            requiresPIN: requiresPIN,
            rememberSelection: true,
            expectedAccount: closed.account,
            // A profile chosen meanwhile wins over a late Back.
            requiringNoOpenProfile: true
        )
        await MainActor.run { SessionConfiguration.shared.seed() }
    }
    #endif

    /// Clear active profile identity while retaining the account session.
    /// This path owns the HTTP transition barrier for launch, explicit switch,
    /// and temporary profile-management cleanup.
    func deactivateProfile(
        markSelectionRequired: Bool = false,
        expectedProfileID: String? = nil,
        pickerAccount: RefreshAccountIdentity? = nil
    ) async -> Bool {
        guard !(await TokenStore.shared.hasTemporaryScope()) else { return false }
        if let expectedProfileID, profileId != expectedProfileID { return false }
        let expectedAccount = await TokenStore.shared.refreshAccountIdentity()
        if let pickerAccount, pickerAccount != expectedAccount { return false }
        let localAccountID = expectedAccount?.localAccountId

        if markSelectionRequired, let localAccountID {
            guard launchPreferences.markSelectionRequired(forAccount: localAccountID) else {
                return false
            }
        }

        return await LiveTVStore.retiringStream(of: tokenStore) { [self] in
            guard let transitionLease = await HTTPClient.shared.beginIdentityTransition() else {
                if markSelectionRequired, let localAccountID {
                    launchPreferences.clearSelectionRequired(forAccount: localAccountID)
                }
                return false
            }
            #if os(iOS) || os(tvOS)
            DiagnosticsCoordinator.activeProfileWillChange()
            #endif
            await HTTPClient.shared.cancelInFlightRequests()
            let committed = await TokenStore.shared.deactivateProfile(
                expectedAccount: expectedAccount,
                expectedProfileID: expectedProfileID
            )
            if committed {
                await clearPerProfileCaches()
            } else if markSelectionRequired, let localAccountID {
                launchPreferences.clearSelectionRequired(forAccount: localAccountID)
            }
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            #if os(iOS) || os(tvOS)
            DiagnosticsCoordinator.activeProfileDidChange()
            #endif
            return committed
        }
    }

    private func activateProfile(
        profileID: String,
        profileToken: String?,
        requiresPIN: Bool,
        rememberSelection: Bool,
        expectedAccount: RefreshAccountIdentity,
        requiringNoOpenProfile: Bool = false
    ) async throws {
        guard serverRegistry.activeServerId != nil else {
            throw ProfileTransitionError.noActiveServer
        }
        guard let localAccountID = expectedAccount.localAccountId,
              let accountEpoch = await TokenStore.shared.getOrCreateAccountEpoch() else {
            throw ProfileTransitionError.accountEpochUnavailable
        }
        guard let transitionLease = await HTTPClient.shared.beginIdentityTransition() else {
            throw CancellationError()
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileWillChange()
        #endif
        await HTTPClient.shared.cancelInFlightRequests()
        guard !Task.isCancelled,
              await TokenStore.shared.activateProfile(
                profileID: profileID,
                profileToken: profileToken,
                expectedAccount: expectedAccount,
                requiringNoOpenProfile: requiringNoOpenProfile
              ) else {
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            #if os(iOS) || os(tvOS)
            DiagnosticsCoordinator.activeProfileDidChange()
            #endif
            if Task.isCancelled { throw CancellationError() }
            throw ProfileTransitionError.identityChanged
        }
        if rememberSelection {
            guard launchPreferences.remember(
                profileID: profileID,
                requiresPIN: requiresPIN,
                accountEpoch: accountEpoch,
                forAccount: localAccountID
            ) else {
                _ = await TokenStore.shared.deactivateProfile(
                    expectedAccount: expectedAccount,
                    expectedProfileID: profileID
                )
                await HTTPClient.shared.endIdentityTransition(transitionLease)
                #if os(iOS) || os(tvOS)
                DiagnosticsCoordinator.activeProfileDidChange()
                #endif
                throw ProfileTransitionError.accountEpochUnavailable
            }
        }
        // Preserve cold return records through the picker. After authentication,
        // their owner checks accept only the same account and profile.
        // Explicit profile switches already clear them during deactivation.
        await clearPerProfileCaches(preservingTrailerReturn: true, preservingWatchPartyRecent: true)
        await HTTPClient.shared.endIdentityTransition(transitionLease)
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileDidChange()
        #endif
    }

    /// Reconcile a fresh account-level profile list with the current request
    /// identity. A removed profile returns to Who's Watching without touching
    /// the still-valid account tokens.
    func reconcileAvailableProfiles(_ profiles: [UserProfile]) async {
        guard let activeProfileID = profileId,
              !profiles.contains(where: { $0.id == activeProfileID }) else {
            return
        }
        await recoverFromInvalidProfile(expectedProfileID: activeProfileID)
    }

    /// Recovery for `HTTPClient`'s `.siloProfileVerificationRequired`: the
    /// server stopped accepting the active profile's proof (for example after
    /// an admin changed the account's access), but the account session is
    /// still valid. Delivery is asynchronous, so the event is applied only
    /// while the account that sent the rejected request is still current,
    /// and only to the selection that sent it.
    func recoverFromProfileVerificationRequired(_ event: ProfileVerificationRequiredEvent) async {
        guard await tokenStore.refreshAccountIdentity() == event.account else { return }
        await recoverFromInvalidProfile(
            expectedProfileID: event.profileID,
            expectedProfileSelection: event.profileSelection
        )
    }

    /// Recover from the server's profile-specific 403/404 responses. The
    /// expected ID prevents a late failed request from clearing a profile the
    /// user selected after that request started. A caller that knows which
    /// selection was rejected also passes `expectedProfileSelection`, so a
    /// recovery that waited behind the user selecting the same profile again
    /// leaves that new selection in place.
    func recoverFromInvalidProfile(
        expectedProfileID: String,
        expectedProfileSelection: UUID? = nil
    ) async {
        guard profileId == expectedProfileID else { return }
        let expectedAccount = await tokenStore.refreshAccountIdentity()
        guard let transitionLease = await httpClient.beginIdentityTransition() else {
            return
        }
        // Several failures can start a recovery for the same profile (the
        // Home prefetch and the global 403 signal, or one observer per
        // window). Leases queue, so a later caller gets here only after the
        // first finished; it must not cancel the requests Who's Watching has
        // started since, nor clear a selection made meanwhile.
        var isStillCurrent = profileId == expectedProfileID
        if isStillCurrent, let expectedProfileSelection {
            isStillCurrent = await tokenStore.isCurrentProfileSelection(expectedProfileSelection)
        }
        guard isStillCurrent else {
            await httpClient.endIdentityTransition(transitionLease)
            return
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileWillChange()
        #endif
        await httpClient.cancelInFlightRequests()
        let committed = await tokenStore.deactivateProfile(
            expectedAccount: expectedAccount,
            expectedProfileID: expectedProfileID,
            expectedProfileSelection: expectedProfileSelection
        )
        if committed {
            if let localAccountID = expectedAccount?.localAccountId {
                launchPreferences.clearRememberedProfile(forAccount: localAccountID)
            }
            await clearPerProfileCaches()
        }
        await httpClient.endIdentityTransition(transitionLease)
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileDidChange()
        #endif
        guard committed else { return }
        await MainActor.run {
            NotificationCenter.default.post(
                name: .siloProfileSelectionRequired,
                object: expectedProfileID
            )
        }
    }

    /// Drop every cached response that's profile-scoped. Called while
    /// restoring or changing profile identity so userData (watched, favorites,
    /// watchlist, home recommendations) doesn't leak between accounts.
    @MainActor
    private func clearPerProfileCaches(preservingTrailerReturn: Bool = false, preservingWatchPartyRecent: Bool = false) {
        StartupContentPrefetcher.resetProfileScopedPrefetches()
        for prefix in CacheKey.perProfilePrefixes {
            ResponseCache.shared.clearMemory(withPrefix: prefix)
        }
        // Profiles are account-scoped and are the offline source for Who's
        // Watching. Keep that list across profile transitions; server/account
        // boundaries still clear it through `clearAllCaches()`.
        resetIdentityScopedStores(forgetWatchPartyRecent: !preservingWatchPartyRecent,
                                  preservingTrailerReturn: preservingTrailerReturn)
    }

    /// The in-memory stores both cache boundaries reset, after their own
    /// prefetch and response-cache clearing.
    @MainActor
    private func resetIdentityScopedStores(forgetWatchPartyRecent: Bool, preservingTrailerReturn: Bool) {
        PersonalStateHolds.shared.reset()
        // Overlay prefs are stored at profile scope (`ui.card_overlays`),
        // so the next profile must re-read them.
        OverlayPrefsStore.shared.clear()
        AdvisoryAgePreferenceStore.shared.clear()
        // Profile's preferred subtitle language drives detail-page track
        // ordering; drop it so the next profile re-hydrates its own.
        ProfilePrefsStore.shared.clear()
        // Server-wide AI capability + per-user ASR quota are reset on every
        // profile switch; `selectProfile` re-fetches after the switch lands.
        AICapabilities.shared.reset()
        // Hero cards' landed translations belong to this profile's language.
        CardDescriptionTranslation.shared.reset()
        ImageSizeCapability.shared.reset()
        WatchPartySession.shared.leave(forgetRecent: forgetWatchPartyRecent)
        SessionConfiguration.shared.invalidate()
        // Channels, guide, favorites and the last channel are the outgoing
        // profile's.
        LiveTVFeatureStore.shared.reset()
        LiveTVStore.shared.reset()
        ShuffleFeatureStore.shared.reset()
        RatingSourcesStore.shared.reset()
        // Theme music and its capability belong to the outgoing profile.
        ThemeMusicCenter.shared.reset()
        ThemeMusicPreferences.shared.reset()
        CurrentProfileStore.shared.reset()
        SubtitleProvidersStore.shared.reset()
        RequestsEventBus.shared.reset()
        #if os(tvOS)
        ItemDetailCache.shared.clearAll()
        if !preservingTrailerReturn {
            // The identity check in TrailerReturnPolicy already refuses a record
            // across identities; deleting here keeps the outgoing identity's
            // browsing out of plaintext defaults on a shared device.
            TVTrailerReturnStore.shared.clear()
        }
        #endif
    }

    // MARK: - Device Login (QR sign-in)

    /// Opens a pairing request through `POST /api/v2/auth/device/start`
    /// (`non_retryable`: one dispatch, no bearer). A v1-only server is refused
    /// with `APIv2Error.serverUpdateRequired`.
    func startDeviceLogin(
        deviceName: String,
        devicePlatform: String,
        expectedAccount: RefreshAccountIdentity
    ) async throws -> DeviceLoginStartResponse {
        try await apiV2Client.startDeviceLogin(
            DeviceLoginStartRequest(deviceName: deviceName, devicePlatform: devicePlatform),
            expectedAccount: expectedAccount
        )
    }

    /// Polls the pairing request through `POST /api/v2/auth/device/poll`.
    /// Terminal statuses answer 200 with a status field; a 404 problem means
    /// the request no longer exists. Tokens arrive once, on the first
    /// `approved` answer, so the caller must install them from this value.
    func pollDeviceLogin(
        deviceCode: String,
        expectedAccount: RefreshAccountIdentity
    ) async throws -> APIv2DevicePoll {
        try await apiV2Client.pollDeviceLogin(deviceCode: deviceCode, expectedAccount: expectedAccount)
    }

    /// `GET /api/v2/auth/device/capability`, read without credentials.
    func deviceLoginCapability(expectedAccount: RefreshAccountIdentity) async throws -> APIv2DeviceCapability {
        try await apiV2Client.deviceLoginCapability(expectedAccount: expectedAccount)
    }

    // MARK: - Sign Out

    /// Clear local credentials under the identity gate. Remote revocation uses
    /// only the outgoing credential and cannot delay logout or alter a new login.
    /// A channel that is playing delays it by up to
    /// `LiveTVStreamPlayer.retirementLimit`.
    func signOutWithOutcome() async -> SignOutOutcome {
        await signOut().outcome
    }

    /// Signs out of the active server's account and reports which account
    /// it removed. Cleanup can suspend before entering this method. A new
    /// login to the same saved account supersedes that cleanup request.
    func signOut(expecting expected: Account? = nil) async -> SignOutResult {
        let refused = SignOutResult(outcome: .refused, localAccountId: nil)
        let serverID = serverRegistry.activeServerId
        // Pin the login before the first suspension, even when a damaged
        // URL prevents a full request capture.
        let generation = tokenStore.ownerSnapshot.credentialGenerationID
        let sameLogin: @Sendable () -> Bool = {
            self.serverRegistry.activeServerId == serverID &&
                self.tokenStore.ownerSnapshot.credentialGenerationID == generation
        }
        let capturedAuth = await tokenStore.captureOrdinaryRequestAuth()
        guard sameLogin(), case .allowed(let account) = Self.signOutAuthorization(
            activeServerId: serverID, capturedAuth: capturedAuth
        ) else { return refused }
        if let expected {
            guard account?.localAccountId == expected.localAccountId,
                  account?.serverId == expected.serverId, account?.serverURL == expected.origin,
                  accounts.stillOwnsLogin(expected) else { return refused }
        }
        // Signing out leaves the server's registration for this device in
        // place, so its pushes stop the same way as for a removal: a
        // retirement, retried after the credentials are gone, or a session
        // `off` for an older server, which is why this runs first. A refused
        // sign-out keeps the server signed in, so its pushes are turned back
        // on.
        if let serverID { await unregisterPush(serverID) }
        // A channel gives its session back first: what follows starts with
        // this login's last requests.
        return await LiveTVStore.retiringStream(of: tokenStore) { [self] in
            // A new login can reuse the saved account ID during the push wait.
            // Check the generation at detachment and again at withdrawal, before
            // the HTTP transition closes dispatch.
            let directAccountID = account?.localAccountId
            if let serverID {
                guard await DirectConnections.shared.signOut(
                    registryServerID: serverID, localAccountID: directAccountID,
                    expectedGeneration: generation, onlyIf: sameLogin
                ) else {
                    await restorePush(serverID)
                    return refused
                }
            }
            defer {
                if let serverID {
                    DirectConnections.signOutEnded(registryServerID: serverID, localAccountID: directAccountID)
                }
            }
            guard sameLogin(), let lease = await httpClient.beginIdentityTransition() else {
                if let serverID { await restorePush(serverID) }
                return refused
            }
            // A replacement may have held the lease ahead of us.
            if sameLogin() { await httpClient.cancelInFlightRequests() }
            // The withdrawals above are this login's last requests. The server
            // may answer them by refusing it, which is no reason to keep it.
            guard !Task.isCancelled, sameLogin(), await tokenStore.stillHolds(account) else {
                await httpClient.endIdentityTransition(lease)
                if let serverID { await restorePush(serverID) }
                return refused
            }
            #if os(iOS) || os(tvOS)
            DiagnosticsCoordinator.activeProfileWillChange()
            #endif
            guard let signedOut = await tokenStore.signOutActiveAccount(ifCurrent: account) else {
                await httpClient.endIdentityTransition(lease)
                #if os(iOS) || os(tvOS)
                DiagnosticsCoordinator.activeProfileDidChange()
                #endif
                if let serverID { await restorePush(serverID) }
                return refused
            }
            var diagnosticsRemoved = true
            if let localAccountID = signedOut.localAccountId {
                launchPreferences.clearRememberedProfile(forAccount: localAccountID)
            }
            if let serverID {
                diagnosticsRemoved = await purgeDiagnostics(serverID)
            }
            await clearAllCaches()
            await httpClient.endIdentityTransition(lease)
            if let capturedAuth {
                Task { await httpClient.revokeSession(capturedAuth) }
            }
            let outcome: SignOutOutcome
            if !signedOut.durable {
                outcome = .localOnly
            } else if diagnosticsRemoved {
                outcome = .completed
            } else {
                outcome = .diagnosticsCleanupFailed
            }
            return SignOutResult(outcome: outcome, localAccountId: signedOut.localAccountId)
        }
    }

    /// Decide whether a captured credential can authorize local sign-out.
    /// Missing capture data is allowed so a damaged URL/defaults mirror cannot
    /// strand Keychain credentials. A temporary playback overlay is refused:
    /// its owner must end that generation before persistent state is touched.
    static func signOutAuthorization(
        activeServerId: String?,
        capturedAuth: CapturedOrdinaryRequestAuth?
    ) -> SignOutAuthorization {
        if capturedAuth?.credentialOwner == .temporary {
            return .refused
        }
        guard let activeServerId, !activeServerId.isEmpty else {
            return .allowed(account: capturedAuth?.account)
        }
        guard let capturedAuth else {
            return .allowed(account: nil)
        }
        guard capturedAuth.credentialOwner == .persistentServer(
            serverId: activeServerId
        ), capturedAuth.account.serverId == activeServerId else {
            return .refused
        }
        return .allowed(account: capturedAuth.account)
    }

    /// Wipe every cached response. Sign-out boundary: tokens are gone,
    /// the next session must start clean.
    @MainActor
    private func clearAllCaches() {
        StartupContentPrefetcher.resetAllPrefetches()
        ResponseCache.shared.clearAll()
        resetIdentityScopedStores(forgetWatchPartyRecent: true, preservingTrailerReturn: false)
    }

    /// A remote-playback handoff changes server/account/profile without
    /// touching the persistent registry. Treat both entry and restoration as
    /// full auth boundaries so cached user data cannot cross identities.
    /// The owner's on-disk snapshots are kept, and while `temporaryIdentityActive`
    /// none are written or read: the persisted profile still names the owner.
    @MainActor
    func clearCachesForTemporaryIdentityChange(temporaryIdentityActive: Bool) {
        StartupContentPrefetcher.resetAllPrefetches()
        ResponseCache.shared.clearMemory()
        ResponseCache.shared.snapshotsSuspended = temporaryIdentityActive
        resetIdentityScopedStores(forgetWatchPartyRecent: true, preservingTrailerReturn: false)
    }

    /// A server switch is the same hard identity boundary as sign-out for
    /// process-wide response and prefetch caches, even when both servers are
    /// already authenticated and the router's auth state does not change.
    @MainActor
    func clearCachesForServerChange() {
        clearAllCaches()
    }

    /// Another account on the same server: nothing in memory crosses the
    /// boundary, but the saved snapshots stay, since they are kept per
    /// server, account and profile and each account reads only its own.
    @MainActor
    func clearCachesForAccountChange() {
        StartupContentPrefetcher.resetAllPrefetches()
        ResponseCache.shared.clearMemory()
        resetIdentityScopedStores(forgetWatchPartyRecent: true, preservingTrailerReturn: false)
    }
}

/// A profile Switch Profile closed: its account and the proof it held.
struct ClosedProfile {
    let account: RefreshAccountIdentity
    let profileID: String
    let profileToken: String?
}
