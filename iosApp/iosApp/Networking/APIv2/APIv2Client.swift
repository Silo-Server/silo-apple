import Foundation

/// A v2 request was refused because its owner changed before the request
/// reached the URL session. Nothing was sent.
struct APIv2OwnerChangedBeforeDispatch: LocalizedError, Sendable {
    var errorDescription: String? {
        AppLanguage.string(.errorsAppleRequestOwnerChangedBeforeStart)
    }
}

/// A v2 request was cancelled before it reached the URL session. Nothing was sent.
struct APIv2CancelledBeforeDispatch: Error, Sendable {}

/// Errors raised by the v2 request layer.
enum APIv2Error: LocalizedError, Sendable {
    /// The connected server is v1-only: the recorded `APIv2Probe` verdict
    /// refused the call before it left the device, or a v2 route answered with
    /// the legacy listener's plain 404. Never routed to a v1 path instead.
    case serverUpdateRequired
    case invalidSubtitleResponse
    case invalidNotificationContinuation
    case incompleteAuthResponse
    case incompleteRequestList
    /// A conditional resource read answered without a usable strong `ETag`.
    case missingEntityTag
    case incompleteCollection
    case incompleteHomeLayout
    case invalidCatalogQuery
    case invalidCatalogContinuation
    case invalidPersonalListContinuation
    /// A favorites or watchlist read ran past its page budget.
    case incompletePersonalList
    case incompleteCatalogRead
    case unsupportedCatalogReadValue
    /// A settings write answered with a row other than the one it addressed.
    /// The server did something, but not provably what was asked.
    case unexpectedSettingReceipt
    /// The server answered with an `application/problem+json` document.
    case problem(APIv2Problem)
    /// A non-2xx status whose body was not a problem document.
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidSubtitleResponse: return AppLanguage.string(.errorsAppleV2InvalidSubtitleResponse)
        case .invalidNotificationContinuation: return AppLanguage.string(.errorsAppleV2InvalidNotificationContinuation)
        case .incompleteAuthResponse: return AppLanguage.string(.errorsAppleV2IncompleteAuthResponse)
        case .invalidPersonalListContinuation:
            return AppLanguage.string(.errorsAppleV2InvalidPersonalListContinuation)
        case .incompletePersonalList:
            return AppLanguage.string(.errorsAppleV2IncompletePersonalList)
        case .unsupportedCatalogReadValue:
            return AppLanguage.string(.errorsAppleV2UnsupportedCatalogReadValue)
        case .incompleteCatalogRead:
            return AppLanguage.string(.errorsAppleV2IncompleteCatalogRead)
        case .unexpectedSettingReceipt:
            return AppLanguage.string(.errorsAppleV2UnexpectedSettingReceipt)
        case .invalidCatalogQuery:
            return AppLanguage.string(.errorsAppleV2InvalidCatalogQuery)
        case .invalidCatalogContinuation:
            return AppLanguage.string(.errorsAppleV2InvalidCatalogContinuation)
        case .incompleteCollection:
            return AppLanguage.string(.errorsAppleV2IncompleteCollection)
        case .incompleteHomeLayout:
            return "The server returned an incomplete section layout."
        case .missingEntityTag:
            return AppLanguage.string(.errorsAppleV2MissingEntityTag)
        case .incompleteRequestList:
            return AppLanguage.string(.errorsAppleV2IncompleteRequestList)
        case .serverUpdateRequired:
            return UpdateRequirement.serverMessage
        case .problem(let problem):
            if UpdateRequirement.isClientUpgradeRequired(problem) { return UpdateRequirement.appMessage }
            return problem.localized(problem.detail.isEmpty ? problem.title : problem.detail)
        case .httpStatus(let status):
            return AppLanguage.string(.errorsAppleV2HttpStatus("\(status)"))
        }
    }
}

/// The v2 operations. Every path here is `/api/v2`; nothing in this file may
/// name a v1 path, and a failed v2 call is never replayed against another API
/// major.
///
/// Ownership fences (`docs/native-api-v2.md`): every method that acts for a
/// captured owner refuses to start when that owner is no longer current, and
/// discards the response when the owner changed while the request was in
/// flight. The leading check lives in the method's validation guard so the
/// refusal happens before any path is built; the awaited request itself runs
/// inside `TokenStore.withOwnerFence`, which re-checks the same owner before
/// and after the await and throws `HTTPError.authorityChanged` on a mismatch.
/// `HTTPClient` performs one more pre-dispatch check against `expectedAuth`
/// immediately before the bytes leave the device.
struct APIv2Client: Sendable {
    // Internal, not private, so the per-domain `APIv2Client+<Domain>.swift`
    // extensions build on the same transport, fences and error mapping.
    let http: HTTPClient
    let tokenStore: TokenStore
    /// Whether the active server was found to be v1-only. Checked on every
    /// call so the probe's verdict blocks requests.
    private let isUpdateRequired: @Sendable () async -> Bool

    init(
        http: HTTPClient = .shared,
        tokenStore: TokenStore = .shared,
        isUpdateRequired: @escaping @Sendable () async -> Bool = {
            await ConnectionMonitor.readServerUpdateRequired()
        }
    ) {
        self.http = http
        self.tokenStore = tokenStore
        self.isUpdateRequired = isUpdateRequired
    }

    // MARK: getSetupStatus (public)

    /// Probes a candidate server by explicit URL without credentials.
    ///
    /// Deliberately not gated on the active session's verdict: that verdict
    /// describes the active server, not this candidate. Gating here would make
    /// it impossible to add an updated server while the active one is
    /// update-required. The candidate's own contract probe, which the caller
    /// runs first and which throws on `.updateServer`, is the gate for
    /// explicit-URL operations.
    func setupStatus(serverURL: String) async throws -> APIv2SetupStatus {
        try await mapErrors {
            try await http.getUnauthenticated(serverURL: serverURL, path: "/api/v2/system/setup")
        }
    }

    // MARK: getCurrentUser (authenticated)

    func currentUser() async throws -> APIv2Account {
        try await gate()
        guard let captured = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        let value: APIv2Account = try await tokenStore.withOwnerFence(captured) {
            try await mapErrors { try await http.get("/api/v2/account/me") }
        }
        // The binding needs the credentials that are current now (a shared
        // refresh may have rotated the access token during the read), so it
        // re-captures through the comparator instead of reusing `captured`.
        guard let current = await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: captured) else {
            throw HTTPError.authorityChanged
        }
        try await tokenStore.bindVerifiedAccount(value.id, username: value.username, expected: current)
        return value
    }

    /// Account discovery is valid before selecting a household profile.
    func userLibraries() async throws -> [APIv2UserLibrary] {
        let collection: APIv2CatalogReadCollection<APIv2UserLibrary> = try await requestGet("/api/v2/user/libraries")
        return try collection.completeItems()
    }

    // MARK: updateProfile (profile_scoped, no profile header required)

    /// Updates the profile the captured owner currently has selected. The
    /// owner is captured here and the request is bound to it, so a profile or
    /// account switch during the call refuses the patch instead of applying
    /// it under the replacement.
    func updateProfile(id: String, patch: APIv2ProfilePatch) async throws -> APIv2Profile {
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        return try await updateProfile(id: id, patch: patch, auth: auth)
    }

    /// Onboarding may update only the profile that owned the displayed flow.
    func updateProfile(id: String, patch: APIv2ProfilePatch,
                       auth: CapturedOrdinaryRequestAuth) async throws -> APIv2Profile {
        try await gate()
        guard id == auth.profileId,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(patch)
        let path = "/api/v2/profiles/\(try catalogPathSegment(id))"
        let identity = Self.requestIdentity(auth, profile: id)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "PATCH", path: path, body: body,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        let profile = try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(APIv2Profile.self, from: response.data)
        guard profile.id == id else { throw APIv2Error.incompleteCatalogRead }
        return profile
    }

    // MARK: Owner-bound calls

    /// A read bound to the owner current at capture: the response is
    /// discarded if the account, credential owner, or profile changed while
    /// the request was in flight.
    func requestGet<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        try await householdRequest("GET", path: path, query: query, status: 200)
    }

    func settingsRead(_ path: String, query: [URLQueryItem] = [], profileID: String? = nil,
                      expectedIdentity: HTTPRequestIdentity? = nil, profileRequired: Bool = false) async throws -> Data {
        try await settingsResponse(
            path, query: query, profileID: profileID,
            expectedIdentity: expectedIdentity, profileRequired: profileRequired
        ).data
    }

    /// `settingsRead` with the response's URL, for a reply whose
    /// server-relative paths are resolved while decoding.
    func settingsResponse(_ path: String, query: [URLQueryItem] = [], profileID: String? = nil,
                          expectedIdentity: HTTPRequestIdentity? = nil,
                          profileRequired: Bool = false) async throws -> HTTPRawResponse {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        if profileRequired && auth.profileId == nil { throw SettingsAPIError.profileRequired }
        if let profileID, profileID != auth.profileId { throw HTTPError.requestIdentityChanged }
        let identity = auth.profileId.map { Self.requestIdentity(auth, profile: $0) }
        try Self.requireSettingsIdentity(expectedIdentity, matches: identity)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, repeatedQuery: query,
                    headers: auth.profileId == nil ? ["X-Profile-Id": ""] : [:],
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteCatalogRead }
        return response
    }

    /// The settings value writes (`APIv2Client+Settings.swift`), under the same
    /// owner rules as `settingsRead`. `profileID` must be the profile the
    /// captured session has selected: the household-parent `profile_id` query
    /// override is never sent, so a write captured for one profile cannot land
    /// on another. The status and receipt checks belong to each operation.
    func settingsWrite(_ method: String, path: String, query: [String: String], body: Data?,
                       profileID: String, expectedIdentity: HTTPRequestIdentity? = nil,
                       quietStatuses: Set<Int> = []) async throws -> HTTPRawResponse {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        guard let profile = auth.profileId else { throw SettingsAPIError.profileRequired }
        guard profile == profileID else { throw HTTPError.requestIdentityChanged }
        let identity = Self.requestIdentity(auth, profile: profile)
        try Self.requireSettingsIdentity(expectedIdentity, matches: identity)
        return try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, query: query, body: body,
                    quietStatuses: quietStatuses, requestIdentity: identity,
                    expectedAccount: auth.account, expectedAuth: auth)
            }
        }
    }

    /// Refuses a settings request whose caller pinned an identity that is no
    /// longer the captured one. The captured account URL is normalized; a
    /// caller's identity may carry the registry spelling, which HTTPClient
    /// normalizes the same way.
    private static func requireSettingsIdentity(_ expected: HTTPRequestIdentity?,
                                                matches identity: HTTPRequestIdentity?) throws {
        guard let expected else { return }
        let normalizedExpected = HTTPRequestIdentity(
            serverId: expected.serverId,
            serverURL: ServerRegistry.normalize(url: expected.serverURL),
            profileId: expected.profileId,
            clientFamily: expected.clientFamily,
            // A caller that pinned no account accepts the captured one.
            localAccountId: expected.localAccountId ?? identity?.localAccountId
        )
        if normalizedExpected != identity { throw HTTPError.requestIdentityChanged }
    }

    /// `updateAudioPreference` / `updateSubtitlePreference`: replaces the
    /// acting profile's remembered track for one series (or movie) id. The
    /// operation is `natural_idempotent` and answers 204; the body schema is
    /// closed, so `body` encodes snake_case with nil members omitted.
    @discardableResult
    func writeTrackPreference<Body: Encodable>(kind: TrackPreferenceKind, seriesId: String, body: Body,
                                              auth: CapturedOrdinaryRequestAuth) async throws -> Date? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try await mutateTrackPreference(kind: kind, seriesId: seriesId, method: "PUT",
                                               body: encoder.encode(body), auth: auth)
    }

    /// `deleteAudioPreference` / `deleteSubtitlePreference`. The server
    /// answers 204 whether or not a preference existed.
    @discardableResult
    func deleteTrackPreference(kind: TrackPreferenceKind, seriesId: String,
                               auth: CapturedOrdinaryRequestAuth) async throws -> Date? {
        try await mutateTrackPreference(kind: kind, seriesId: seriesId, method: "DELETE", body: nil, auth: auth)
    }

    /// `getAudioPreference` / `getSubtitlePreference`: the stored row, nil
    /// on the 404 for a series with none, and the response's `Date` header,
    /// which places the row's `updated_at` against this device's clock.
    func readTrackPreference<Body: TrackPrefBody>(_: Body.Type, seriesId: String,
                                                  auth: CapturedOrdinaryRequestAuth) async throws
        -> (row: TrackPrefRow<Body>?, serverDate: Date?) {
        try await gate()
        guard !seriesId.isEmpty,
              let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        let path = "/api/v2/\(Body.kind.rawValue)-prefs/\(try catalogPathSegment(seriesId))"
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, quietStatuses: [404],
                    requestIdentity: identity, acceptedStatuses: [404], expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        let serverDate = raw.header("date").flatMap(Self.httpDate.date(from:))
        if raw.statusCode == 404 {
            let problem = try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: raw.data)
            guard problem.status == 404, problem.identifier == "not_found" else {
                throw APIv2Error.problem(problem)
            }
            return (nil, serverDate)
        }
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return (try HTTPClient.makeJSONDecoder().decode(TrackPrefRow<Body>.self, from: raw.data), serverDate)
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    /// Answers the response's `Date` header, a server time the change is
    /// stamped no later than.
    private func mutateTrackPreference(kind: TrackPreferenceKind, seriesId: String, method: String, body: Data?,
                                       auth: CapturedOrdinaryRequestAuth) async throws -> Date? {
        try await gate()
        guard !seriesId.isEmpty,
              let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        let segment = try catalogPathSegment(seriesId)
        let identity = Self.requestIdentity(auth, profile: profile)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: "/api/v2/\(kind.rawValue)-prefs/\(segment)",
                    body: body, requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard response.statusCode == 204 else { throw APIv2Error.httpStatus(response.statusCode) }
        return response.header("date").flatMap(Self.httpDate.date(from:))
    }

    /// Whether `auth` still describes the current owner. Goes through the one
    /// comparator; callers scheduling AI work check this before dispatch.
    func matchesAIAuthority(_ auth: CapturedOrdinaryRequestAuth) async -> Bool {
        await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil
    }

    /// The owner an AI action runs for, captured before its first await.
    func captureAIAuthority() async throws -> CapturedOrdinaryRequestAuth {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        return auth
    }

    private func householdRequest<T: Decodable>(_ method: String, path: String, query: [String: String] = [:],
                                                body: Data? = nil, status: Int, namesProfile: Bool = true) async throws -> T {
        let response = try await householdResponse(method, path: path, query: query, body: body, namesProfile: namesProfile)
        guard response.statusCode == status else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(T.self, from: response.data)
    }

    /// `namesProfile: false` sends an empty `X-Profile-Id` even while a
    /// profile is active, as the profile picker does before one is chosen.
    /// The profile's PIN proof stays attached: on a playback handoff the
    /// server declares the bound profile itself and checks that proof.
    private func householdResponse(_ method: String, path: String, query: [String: String] = [:], body: Data? = nil,
                                   acceptedStatuses: Set<Int> = [], namesProfile: Bool = true) async throws -> HTTPRawResponse {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        let identity = namesProfile ? auth.profileId.map { Self.requestIdentity(auth, profile: $0) } : nil
        return try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, query: query, body: body,
                    headers: identity == nil ? ["X-Profile-Id": ""] : [:],
                    requestIdentity: identity, acceptedStatuses: acceptedStatuses,
                    expectedAccount: auth.account, expectedAuth: auth)
            }
        }
    }

    func householdProfiles() async throws -> [UserProfile] {
        try await householdProfileList().profiles
    }

    /// The household's profiles together with the optional profile members
    /// this server accepts on create and update. The list belongs to the
    /// account, and the server answers 404 when a request names a deleted
    /// profile, so this read sends no profile ID.
    func householdProfileList() async throws -> HouseholdProfileList {
        let collection: APIv2ProfileCollection = try await householdRequest("GET", path: "/api/v2/profiles", status: 200,
            namesProfile: false)
        let rows = try collection.completeItems()
        guard Set(rows.map(\.id)).count == rows.count else { throw APIv2Error.incompleteCollection }
        return HouseholdProfileList(profiles: rows.map(\.asUserProfile),
            requestsAllowedSupported: collection.requestsAllowedSupported == true,
            maxProfiles: collection.maxProfiles)
    }

    func createHouseholdProfile(_ body: CreateProfileRequestBody) async throws -> UserProfile {
        guard body.allowedLibraryIds.allSatisfy({ $0 > 0 }) else { throw APIv2Error.invalidCatalogQuery }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let wire = APIv2ProfileCreate(name: body.name, avatar: body.avatar, pin: body.pin,
            isChild: body.isChild, maxContentRating: body.maxContentRating,
            libraryRestrictionsEnabled: body.libraryRestrictionsEnabled, allowedLibraryIds: body.allowedLibraryIds.map(String.init),
            requestsAllowed: body.requestsAllowed)
        let row: APIv2Profile = try await householdRequest("POST", path: "/api/v2/profiles", body: encoder.encode(wire), status: 201)
        return row.asUserProfile
    }

    func verifyHouseholdPIN(id: String, pin: String) async throws -> VerifyPinResponse {
        let segment = try catalogPathSegment(id)
        let data = try JSONEncoder().encode(VerifyPinRequest(pin: pin))
        let response = try await householdResponse("POST", path: "/api/v2/profiles/\(segment)/verify-pin", body: data,
            acceptedStatuses: [429])
        // 429 is the lockout after repeated wrong PINs; `Retry-After` (seconds)
        // says how long it lasts.
        if response.statusCode == 429 {
            throw ProfileTransitionError.pinLockedOut(retryAfter: response.header("retry-after").flatMap(TimeInterval.init))
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(VerifyPinResponse.self, from: response.data)
    }

    /// `getOnboardingState`, then `getOnboardingFlow` when `surface` is set,
    /// both under one captured owner. The state's strong `ETag` is the only
    /// validator a later `onboardingWrite` may send.
    func onboardingRead(surface: String? = nil) async throws -> APIv2OnboardingSession {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(), let profile = auth.profileId else { throw HTTPError.requestIdentityChanged }
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/onboarding/state",
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let state = try HTTPClient.makeJSONDecoder().decode(OnboardingState.self, from: raw.data)
        let tag = try Self.entityTag(raw.header("ETag"))
        var flow: OnboardingFlow?
        if let surface {
            let response = try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(method: "GET", path: "/api/v2/onboarding/flow", query: ["surface": surface],
                        requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
                }
            }
            guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
            flow = try HTTPClient.makeJSONDecoder().decode(OnboardingFlow.self, from: response.data)
            guard flow?.tourId == state.tourId else { throw OnboardingProgressError.tourChanged }
        }
        return APIv2OnboardingSession(auth: auth, tag: tag, state: state, flow: flow)
    }

    /// `updateOnboardingProgress` under the session's owner and tag. The
    /// operation is `non_retryable`: it is dispatched once, and a 412 (stale
    /// tag), 428, 409 (tour no longer current) or lost response is never
    /// re-sent here. The caller must read the state again before its next
    /// write, and must replace its session with the one returned.
    func onboardingWrite(_ body: OnboardingProgressRequest,
                         session: APIv2OnboardingSession) async throws -> APIv2OnboardingSession {
        try await gate()
        let auth = session.auth
        guard body.tourId == session.state.tourId,
              let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(body)
        let tag = session.tag
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "PUT", path: "/api/v2/onboarding/progress", body: data,
                    headers: ["If-Match": tag], requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let state = try HTTPClient.makeJSONDecoder().decode(OnboardingState.self, from: raw.data)
        // A receipt for another tour, or a finished write that did not finish
        // the tour, is not proof the requested change was applied.
        guard state.tourId == body.tourId,
              !(body.completed || body.skipped) || state.done else {
            throw OnboardingProgressError.unexpectedReceipt
        }
        return APIv2OnboardingSession(auth: auth,
            tag: try Self.entityTag(raw.header("ETag")), state: state, flow: session.flow)
    }

    // MARK: Personal collections

    /// One personal-collection request for `auth`'s profile, used by
    /// `APIv2Client+Collections.swift`. `ifMatch` is the strong tag of the
    /// editor read the write is based on. The answer must carry exactly
    /// `status`; anything else throws.
    ///
    /// An owner change is reported by when it was caught:
    /// `APIv2OwnerChangedBeforeDispatch` when the request never reached the
    /// URL session (this guard, the fence's entry check, or `HTTPClient`'s
    /// dispatch gate), and `HTTPError.requestIdentityChanged` or
    /// `.authorityChanged` when it was sent and its answer discarded.
    func collectionRequest(_ method: String, path: String, query: [String: String] = [:], body: Data? = nil,
                           ifMatch: String? = nil, status: Int,
                           auth: CapturedOrdinaryRequestAuth) async throws -> HTTPRawResponse {
        try await gate()
        let dispatch = HTTPDispatchRecord()
        let raw: HTTPRawResponse
        do {
            guard let profile = auth.profileId, !profile.isEmpty,
                  await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
                throw HTTPError.requestIdentityChanged
            }
            let identity = Self.requestIdentity(auth, profile: profile)
            raw = try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(method: method, path: path, query: query, body: body,
                        headers: ifMatch.map { ["If-Match": $0] } ?? [:], requestIdentity: identity,
                        expectedAccount: auth.account, expectedAuth: auth, dispatchRecord: dispatch)
                }
            }
        } catch HTTPError.requestIdentityChanged where !dispatch.didDispatch {
            throw APIv2OwnerChangedBeforeDispatch()
        } catch HTTPError.authorityChanged where !dispatch.didDispatch {
            throw APIv2OwnerChangedBeforeDispatch()
        }
        guard raw.statusCode == status else { throw APIv2Error.httpStatus(raw.statusCode) }
        return raw
    }

    // MARK: Catalog contract

    func catalogPage(query: APIv2CatalogQuery, operation: APIv2CatalogOperation = .get,
                     auth suppliedAuth: CapturedOrdinaryRequestAuth? = nil) async throws -> APIv2CatalogResult {
        try await gate()
        guard let auth = await ownerOrCurrent(suppliedAuth), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        return try await fetchCatalogPage(query: query, operation: operation, cursor: nil, seen: [],
            identity: identity, auth: auth)
    }

    func nextCatalogPage(_ continuation: APIv2CatalogContinuation) async throws -> APIv2CatalogResult {
        try await fetchCatalogPage(query: continuation.query, operation: continuation.operation,
            cursor: continuation.cursor, seen: continuation.seen,
            identity: continuation.identity, auth: continuation.auth)
    }

    private func fetchCatalogPage(query: APIv2CatalogQuery, operation: APIv2CatalogOperation,
        cursor: String?, seen: Set<String>, identity: HTTPRequestIdentity,
        auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogResult {
        try await gate()
        guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        var parameters = try query.getParameters()
        var body: Data?
        if operation == .query {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            body = try encoder.encode(APIv2CatalogQueryBody(query: query, cursor: cursor))
            parameters = query.artwork
        } else {
            guard (parameters["groups"]?.utf8.count ?? 0) <= 32768 else { throw APIv2Error.invalidCatalogQuery }
            if let cursor { parameters["cursor"] = cursor }
        }
        let method = operation == .get ? "GET" : "POST"
        let path = operation == .get ? "/api/v2/catalog" : "/api/v2/catalog/query"
        let requestQuery = parameters
        let requestBody = body
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, query: requestQuery, body: requestBody,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        // The continuation below is handed back to the caller; check the owner
        // once more immediately before minting it.
        guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.authorityChanged
        }
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        let page = try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(APIv2CatalogPage.self, from: response.data)
        var continuation: APIv2CatalogContinuation?
        if page.page.hasMore {
            guard let next = page.page.nextCursor, !next.isEmpty, !seen.contains(next) else {
                throw APIv2Error.invalidCatalogContinuation
            }
            continuation = APIv2CatalogContinuation(query: query, operation: operation, cursor: next,
                seen: seen.union([next]), identity: identity, auth: auth)
        } else if let next = page.page.nextCursor, !next.isEmpty {
            throw APIv2Error.invalidCatalogContinuation
        }
        return APIv2CatalogResult(auth: auth, value: page, continuation: continuation)
    }

    /// The letter index of a title-ordered browse, bound to the caller's
    /// captured owner like the pages it positions.
    func catalogLetters(_ query: APIv2CatalogLettersQuery, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogLetters {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(query)
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "POST", path: "/api/v2/catalog/letters", body: body,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2CatalogLetters.self, from: raw.data)
    }

    /// Facets depend on the viewer's library access, so the read is bound to
    /// the caller's captured owner like the other catalog reads.
    func catalogFilters(libraryId: String?, includeTechnical: Bool = true,
                        auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogFilters {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        var query: [String: String] = [:]
        if let libraryId { query["library_id"] = libraryId }
        if !includeTechnical { query["skip_technical"] = "true" }
        let requestQuery = query
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/catalog/filters", query: requestQuery,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2CatalogFilters.self, from: raw.data)
    }

    func catalogSearchCapabilities(auth suppliedAuth: CapturedOrdinaryRequestAuth? = nil) async throws -> APIv2CatalogSearchCapabilities {
        try await gate()
        guard let auth = await ownerOrCurrent(suppliedAuth), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/catalog/search/capabilities",
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2CatalogSearchCapabilities.self, from: raw.data)
    }

    /// The Collections tab as the captured profile sees it: curated
    /// collections, their groups, and the profile's opted-in personal ones.
    func libraryCollectionTab(libraryId: String, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2LibraryCollectionTab {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/library/\(try catalogPathSegment(libraryId))/collections"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let tab = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2LibraryCollectionTab.self, from: raw.data)
        guard tab.libraryId == libraryId else { throw APIv2Error.incompleteCatalogRead }
        return tab
    }

    // MARK: Membership and personal reads

    /// Membership and watched-state mutations dispatch once, are never
    /// replayed after a refresh, and apply only under the captured owner.
    func setWatchedState(id: String, included: Bool, auth: CapturedOrdinaryRequestAuth) async throws {
        try await setMembership(method: included ? "POST" : "DELETE", collection: "watched", id: id, auth: auth)
    }

    func setFavoriteMembership(id: String, included: Bool, auth: CapturedOrdinaryRequestAuth) async throws {
        try await setMembership(method: included ? "PUT" : "DELETE", collection: "favorites", id: id, auth: auth)
    }

    func setWatchlistMembership(id: String, included: Bool, auth: CapturedOrdinaryRequestAuth) async throws {
        try await setMembership(method: included ? "PUT" : "DELETE", collection: "watchlist", id: id, auth: auth)
    }

    /// Marks or clears Not interested on a movie or series. The server
    /// refuses episodes and seasons with 422.
    func setNotInterested(id: String, included: Bool, auth: CapturedOrdinaryRequestAuth) async throws {
        try await setMembership(method: included ? "PUT" : "DELETE", collection: "not-interested", id: id, auth: auth)
    }

    private func setMembership(method: String, collection: String, id: String,
                               auth: CapturedOrdinaryRequestAuth) async throws {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: "/api/v2/\(collection)/\(try catalogPathSegment(id))",
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 204 else { throw APIv2Error.httpStatus(raw.statusCode) }
    }

    /// Membership reads return an entry on 200 and absence on 404, never legacy 204.
    func personalMembership(id: String, watchlist: Bool, auth: CapturedOrdinaryRequestAuth?) async throws -> Bool {
        try await gate()
        guard let auth, let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/\(watchlist ? "watchlist" : "favorites")/\(try catalogPathSegment(id))"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, quietStatuses: [404],
                    requestIdentity: identity, acceptedStatuses: [404], expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        if raw.statusCode == 404 {
            let problem = try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: raw.data)
            guard problem.status == 404, problem.identifier == "not_found" else {
                throw APIv2Error.problem(problem)
            }
            return false
        }
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        struct Entry: Decodable { let itemId: String; let addedAt: String }
        let entry = try HTTPClient.makeJSONDecoder().decode(Entry.self, from: raw.data)
        guard entry.itemId == id, !entry.addedAt.isEmpty else { throw APIv2Error.incompleteCatalogRead }
        return true
    }

    func discover(artwork: [String: String], auth: CapturedOrdinaryRequestAuth) async throws -> [APIv2DiscoverRow] {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/recommendations/discover", query: artwork,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let collection = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogReadCollection<APIv2DiscoverRow>.self, from: raw.data)
        let rows = try collection.completeItems()
        guard rows.allSatisfy({ row in
            Set(row.items.map(\.contentId)).count == row.items.count &&
                row.items.allSatisfy { !$0.contentId.isEmpty }
        }) else { throw APIv2Error.incompleteCatalogRead }
        return rows
    }

    func dismissHomeItem(id: String, progressUpdatedAt: String?, seriesId: String?,
                         auth: CapturedOrdinaryRequestAuth?) async throws {
        guard let auth, let profile = auth.profileId, !profile.isEmpty else { throw HTTPError.requestIdentityChanged }
        try await gate()
        guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let surface: String
        if let progressUpdatedAt, !progressUpdatedAt.isEmpty { surface = "continue_watching" }
        else if let seriesId, !seriesId.isEmpty { surface = "next_up" }
        else { throw APIv2Error.incompleteCatalogRead }
        struct Body: Encodable { let progressUpdatedAt: String?; let seriesId: String? }
        // The server matches `progress_updated_at` exactly, so send the card's value unchanged.
        let body = Body(progressUpdatedAt: surface == "continue_watching" ? progressUpdatedAt : nil,
                        seriesId: surface == "next_up" ? seriesId : nil)
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(body)
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/home/dismissals/\(surface)/\(try catalogPathSegment(id))"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "PUT", path: path, body: data,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 204 else { throw APIv2Error.httpStatus(raw.statusCode) }
    }

    /// `itemLimit` cuts every row to that many cards; send it only to a
    /// server that advertises it (see ``SectionItemLimitSupport``).
    func librarySections(id: Int, artwork: [String: String], itemLimit: Int? = nil,
                         auth: CapturedOrdinaryRequestAuth) async throws -> APIv2LibrarySectionsRead {
        try await gate()
        guard id > 0, let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/library/\(id)/sections",
                    query: Self.sectionsQuery(artwork: artwork, itemLimit: itemLimit),
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return APIv2LibrarySectionsRead(libraryId: id, auth: auth, response: try Self.decodeSections(raw))
    }

    /// `itemLimit` as in ``librarySections(id:artwork:itemLimit:auth:)``.
    func homeSections(artwork: [String: String], itemLimit: Int? = nil,
                      auth: CapturedOrdinaryRequestAuth) async throws -> APIv2HomeSectionsRead {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/home/sections",
                    query: Self.sectionsQuery(artwork: artwork, itemLimit: itemLimit),
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return APIv2HomeSectionsRead(auth: auth, response: try Self.decodeSections(raw))
    }

    private static func sectionsQuery(artwork: [String: String], itemLimit: Int?) -> [String: String] {
        var query = artwork
        if let itemLimit { query["item_limit"] = String(itemLimit) }
        return query
    }

    /// `GET /api/v2/home/capabilities`.
    func homeCapabilities(auth: CapturedOrdinaryRequestAuth) async throws -> APIv2HomeCapabilities {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty else { throw HTTPError.requestIdentityChanged }
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/home/capabilities",
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2HomeCapabilities.self, from: raw.data)
    }

    /// A sections document whose ids are unique and non-empty.
    private static func decodeSections(_ raw: HTTPRawResponse) throws -> SectionsResponse {
        struct Wire: Decodable { let sections: [ResolvedSection] }
        let value = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(Wire.self, from: raw.data)
        guard Set(value.sections.map(\.id)).count == value.sections.count,
              value.sections.allSatisfy({ !$0.id.isEmpty }) else { throw APIv2Error.incompleteCatalogRead }
        return SectionsResponse(sections: value.sections)
    }

    func calendar(start: String, end: String, filter: String, timezone: String,
                  auth: CapturedOrdinaryRequestAuth) async throws -> CalendarResponse {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/calendar", query: ["start": start, "end": end, "filter": filter, "timezone": timezone],
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(CalendarResponse.self, from: raw.data)
    }

    func similarCards(id: String, limit: Int, artwork: [String: String], auth: CapturedOrdinaryRequestAuth) async throws -> [BrowseItem] {
        try await gate()
        guard (1...50).contains(limit), let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/recommendations/similar/\(try catalogPathSegment(id))"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: artwork.merging(["limit": String(limit)]) { $1 },
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let collection = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogReadCollection<BrowseItem>.self, from: raw.data)
        let cards = try collection.completeItems()
        guard cards.count <= limit, Set(cards.map(\.contentId)).count == cards.count,
              cards.allSatisfy({ !$0.contentId.isEmpty }) else { throw APIv2Error.incompleteCatalogRead }
        return cards
    }

    // MARK: Catalog detail and hierarchy reads

    func refreshTrailers(id: String, auth: CapturedOrdinaryRequestAuth) async throws -> TrailerRefreshResponse {
        let raw = try await trailerRequest(id: id, refresh: true, auth: auth)
        let response = try HTTPClient.makeJSONDecoder().decode(TrailerRefreshResponse.self, from: raw.data)
        guard (raw.statusCode == 202 && response.status == "queued") ||
              (raw.statusCode == 200 && ["cooldown", "disabled"].contains(response.status)) else {
            throw APIv2Error.incompleteCatalogRead
        }
        return response
    }

    func catalogItem(id: String, libraryId: String? = nil, artwork: [String: String], auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogRead.CatalogItemDetail {
        let raw = try await trailerRequest(id: id, refresh: false, libraryId: libraryId, artwork: artwork, auth: auth)
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let item = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogRead.CatalogItemDetail.self, from: raw.data)
        guard item.contentId == id else { throw APIv2Error.incompleteCatalogRead }
        return item
    }

    private func trailerRequest(id: String, refresh: Bool, libraryId: String? = nil, artwork: [String: String] = [:],
                                auth: CapturedOrdinaryRequestAuth) async throws -> HTTPRawResponse {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/catalog/items/\(try catalogPathSegment(id))" + (refresh ? "/trailers/refresh" : "")
        let query = refresh ? [:] : catalogReadScope(libraryId: libraryId, artwork: artwork)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: refresh ? "POST" : "GET", path: path, query: query,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        return raw
    }

    func catalogItem(id: String, libraryId: String? = nil, fileId: String? = nil,
                     artwork: [String: String] = [:]) async throws -> APIv2CatalogRead.CatalogItemDetail {
        var query = catalogReadScope(libraryId: libraryId, artwork: artwork)
        if let fileId { query["file_id"] = fileId }
        return try await catalogRead("/api/v2/catalog/items/\(try catalogPathSegment(id))", query: query)
    }

    func catalogSeasons(seriesId: String, libraryId: String? = nil,
                        artwork: [String: String] = [:], includeArtwork: Bool? = nil) async throws -> [APIv2CatalogRead.Season] {
        var query = catalogReadScope(libraryId: libraryId, artwork: artwork)
        if let includeArtwork { query["include_artwork"] = String(includeArtwork) }
        let response: APIv2CatalogReadCollection<APIv2CatalogRead.Season> = try await catalogRead(
            "/api/v2/catalog/series/\(try catalogPathSegment(seriesId))/seasons",
            query: query)
        return try response.completeItems()
    }

    /// What `GET /api/v2/capabilities/unavailable-episodes` reports: whether
    /// the server lists a season's fileless episodes (`available`), and a
    /// series' fileless seasons (`unavailable_seasons`). A missing route
    /// (older servers) throws, which callers read as unavailable.
    func unavailableEpisodesSupport() async throws -> UnavailableEpisodesSupport {
        let data = try await settingsRead("/api/v2/capabilities/unavailable-episodes", profileRequired: true)
        let capability = try HTTPClient.makeJSONDecoder().decode(APIv2UnavailableEpisodesCapability.self, from: data)
        let episodes = capability.state == "available" && capability.allowed != false
        return UnavailableEpisodesSupport(episodes: episodes, seasons: episodes && capability.unavailableSeasons == true)
    }

    /// The series' seasons that no library has a file for, missing or
    /// upcoming as of `today` (`YYYY-MM-DD`, the viewer's local date).
    func catalogUnavailableSeasons(seriesId: String, libraryId: String? = nil, today: String,
                                   artwork: [String: String] = [:]) async throws -> [UnavailableSeason] {
        var query = catalogReadScope(libraryId: libraryId, artwork: artwork)
        query["today"] = today
        let response: APIv2CatalogReadCollection<UnavailableSeason> = try await catalogRead(
            "/api/v2/catalog/items/\(try catalogPathSegment(seriesId))/unavailable-seasons",
            query: query)
        return try response.completeItems()
    }

    /// Every listed, dated episode of the season that has no file, aired or
    /// not, in the season episode list's shape.
    func catalogUnavailableEpisodes(seasonId: String, libraryId: String? = nil,
                                    artwork: [String: String] = [:]) async throws -> [APIv2CatalogRead.Episode] {
        let response: APIv2CatalogReadCollection<APIv2CatalogRead.Episode> = try await catalogRead(
            "/api/v2/catalog/items/\(try catalogPathSegment(seasonId))/unavailable-episodes",
            query: catalogReadScope(libraryId: libraryId, artwork: artwork))
        return try response.completeItems()
    }

    /// What a missing card offers for the season (`requestable` with the
    /// createRequest body, `requested`, or `none`), and the owner it was
    /// read for: a Request the card shows goes out for that owner only.
    func catalogRequestState(seasonId: String, libraryId: String? = nil) async throws -> EpisodeGapSeasonRead {
        let read: (value: EpisodeGapSeasonRequest, owner: CapturedOrdinaryRequestAuth) = try await catalogOwnedRead(
            "/api/v2/catalog/items/\(try catalogPathSegment(seasonId))/request-state",
            query: catalogReadScope(libraryId: libraryId, artwork: [:]))
        return EpisodeGapSeasonRead(answer: read.value, owner: read.owner)
    }

    func catalogEpisodes(seriesId: String, seasonNumber: Int, libraryId: String? = nil,
                         artwork: [String: String] = [:]) async throws -> [APIv2CatalogRead.Episode] {
        guard seasonNumber >= 0 else { throw APIv2Error.invalidCatalogQuery }
        let response: APIv2CatalogReadCollection<APIv2CatalogRead.Episode> = try await catalogRead(
            "/api/v2/catalog/series/\(try catalogPathSegment(seriesId))/seasons/\(seasonNumber)/episodes",
            query: catalogReadScope(libraryId: libraryId, artwork: artwork))
        return try response.completeItems()
    }

    func catalogEpisodes(seriesId: String, seasonNumber: Int, libraryId: String? = nil, artwork: [String: String],
                         auth: CapturedOrdinaryRequestAuth) async throws -> [APIv2CatalogRead.Episode] {
        try await gate()
        guard seasonNumber >= 0 else { throw APIv2Error.invalidCatalogQuery }
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/catalog/series/\(try catalogPathSegment(seriesId))/seasons/\(seasonNumber)/episodes"
        let query = catalogReadScope(libraryId: libraryId, artwork: artwork)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: query,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let response = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogReadCollection<APIv2CatalogRead.Episode>.self, from: raw.data)
        return try response.completeItems()
    }

    func catalogSeasons(seriesId: String, libraryId: String? = nil, artwork: [String: String], includeArtwork: Bool? = nil,
                         auth: CapturedOrdinaryRequestAuth) async throws -> [APIv2CatalogRead.Season] {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/catalog/series/\(try catalogPathSegment(seriesId))/seasons"
        var query = catalogReadScope(libraryId: libraryId, artwork: artwork)
        if let includeArtwork { query["include_artwork"] = String(includeArtwork) }
        let requestQuery = query
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: requestQuery,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let response = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogReadCollection<APIv2CatalogRead.Season>.self, from: raw.data)
        return try response.completeItems()
    }

    /// `refreshPerson` is `non_retryable`: it is dispatched once and never
    /// replayed after a token refresh. A 202 only means the refresh was queued;
    /// callers observe the result by re-reading the person.
    func refreshPerson(id: String, auth: CapturedOrdinaryRequestAuth) async throws {
        let response = try await personRequest(id: id, method: "POST", auth: auth)
        guard response.statusCode == 202 else { throw APIv2Error.httpStatus(response.statusCode) }
        struct Queued: Decodable { let status: String; let personId: String }
        let wire = try HTTPClient.makeJSONDecoder().decode(Queued.self, from: response.data)
        guard wire.status == "queued", wire.personId == id else { throw APIv2Error.incompleteCatalogRead }
    }

    func catalogPerson(id: String, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogRead.Person {
        let response = try await personRequest(id: id, method: "GET", auth: auth)
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        let person = try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(APIv2CatalogRead.Person.self, from: response.data)
        guard person.id == id else { throw APIv2Error.incompleteCatalogRead }
        return person
    }

    /// People whose names match `query`, exact names first. `mediaScope`
    /// limits them to credits the profile can see in that scope; `nil`
    /// searches every scope. Only send it when search capabilities advertise
    /// `people_media_scope`.
    func searchPeople(query: String, limit: Int, mediaScope: String?,
                      auth: CapturedOrdinaryRequestAuth) async throws -> [APIv2CatalogRead.Person] {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        var params = ["q": query, "limit": String(limit)]
        if let mediaScope { params["media_scope"] = mediaScope }
        let requestQuery = params
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/catalog/people", query: requestQuery,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url)
            .decode(APIv2CatalogReadCollection<APIv2CatalogRead.Person>.self, from: raw.data).items
    }

    private func personRequest(id: String, method: String, auth: CapturedOrdinaryRequestAuth) async throws -> HTTPRawResponse {
        try await gate()
        let path = "/api/v2/catalog/people/\(try catalogPathSegment(id))" + (method == "POST" ? "/refresh" : "")
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        return response
    }

    private func catalogReadScope(libraryId: String?, artwork: [String: String]) -> [String: String] {
        var query = artwork
        if let libraryId { query["library_id"] = libraryId }
        return query
    }

    /// Every path-building site percent-encodes through here. `/`, `?`, `#`
    /// and `%` are never allowed through unencoded, and `.`/`..` never become
    /// a segment.
    func catalogPathSegment(_ value: String) throws -> String {
        guard let escaped = CatalogPathSegment.encode(value) else {
            throw APIv2Error.invalidCatalogQuery
        }
        return escaped
    }

    private func catalogRead<Value: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> Value {
        try await catalogOwnedRead(path, query: query).value
    }

    /// A catalog read and the owner it was captured for.
    private func catalogOwnedRead<Value: Decodable>(
        _ path: String, query: [String: String] = [:]
    ) async throws -> (value: Value, owner: CapturedOrdinaryRequestAuth) {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        let response = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: query, requestIdentity: identity,
                    expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        let value = try HTTPClient.makeJSONDecoder(artworkServerURL: response.url).decode(Value.self, from: response.data)
        return (value, auth)
    }

    // MARK: Active account/device authentication

    /// `login` is `non_retryable` and public: one dispatch with no bearer, and
    /// a 401 is the wrong-credentials answer, never a refresh trigger.
    func login(username: String, password: String, expectedAccount: RefreshAccountIdentity) async throws -> APIv2LoginTokens {
        let body = try JSONEncoder().encode(LoginRequest(username: username, password: password))
        return try await postForLoginTokens(path: "/api/v2/auth/login", body: body, expectedAccount: expectedAccount)
    }

    /// One public dispatch that answers a login token pair (`login`,
    /// `completeOAuthLogin`, `signInWithNetworkIdentity`): refused when the
    /// active account changed while it ran, and when the pair or its account
    /// is missing.
    func postForLoginTokens(path: String, body: Data,
                            expectedAccount: RefreshAccountIdentity) async throws -> APIv2LoginTokens {
        try await gate()
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: path, body: body, expectedAccount: expectedAccount)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteAuthResponse }
        let value = try HTTPClient.makeJSONDecoder().decode(APIv2LoginTokens.self, from: response.data)
        guard !value.accessToken.isEmpty, !value.refreshToken.isEmpty,
              !value.user.id.isEmpty else { throw APIv2Error.incompleteAuthResponse }
        return value
    }

    func startDeviceLogin(_ input: DeviceLoginStartRequest, expectedAccount: RefreshAccountIdentity) async throws -> DeviceLoginStartResponse {
        try await gate()
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: "/api/v2/auth/device/start", body: encoder.encode(input), expectedAccount: expectedAccount)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 201 else { throw APIv2Error.incompleteAuthResponse }
        return try HTTPClient.makeJSONDecoder().decode(APIv2DeviceStart.self, from: response.data).presentation
    }

    /// The validated wire poll. Tokens are present only on the first
    /// `approved` answer; the caller installs them from this value.
    func pollDeviceLogin(deviceCode: String, expectedAccount: RefreshAccountIdentity) async throws -> APIv2DevicePoll {
        try await gate()
        let body = try JSONSerialization.data(withJSONObject: ["device_code": deviceCode])
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: "/api/v2/auth/device/poll", body: body, expectedAccount: expectedAccount)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteAuthResponse }
        return try HTTPClient.makeJSONDecoder().decode(APIv2DevicePoll.self, from: response.data).validated()
    }

    /// `GET /api/v2/auth/device/capability`, read without credentials: which
    /// device sign-in features this server offers.
    func deviceLoginCapability(expectedAccount: RefreshAccountIdentity) async throws -> APIv2DeviceCapability {
        try await gate()
        let response = try await mapErrors {
            try await http.requestData(method: "GET", path: "/api/v2/auth/device/capability", expectedAccount: expectedAccount,
                sendsProfile: false)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteAuthResponse }
        return try HTTPClient.makeJSONDecoder().decode(APIv2DeviceCapability.self, from: response.data)
    }

    /// The approving side of a SiloRemote handoff reads and decides under
    /// the caller's captured owner: `expectedAuth`, when given, refuses the
    /// dispatch once the credential or profile behind it has changed.
    func deviceLookup(code: String, identity: HTTPRequestIdentity, expectedAccount: RefreshAccountIdentity,
                      expectedAuth: CapturedOrdinaryRequestAuth? = nil) async throws -> DeviceLookupResponse {
        try await gate()
        let response = try await mapErrors {
            try await http.requestData(method: "GET", path: "/api/v2/auth/device", query: ["code": code], requestIdentity: identity,
                expectedAccount: expectedAccount, expectedAuth: expectedAuth)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteAuthResponse }
        return try HTTPClient.makeJSONDecoder().decode(APIv2DeviceLookup.self, from: response.data).presentation
    }

    /// `approve-handoff` and `deny` are `domain_identity`: the code names the
    /// request, so the usual refresh and resend is safe.
    func decideDeviceLogin(code: String, approveHandoff: Bool, identity: HTTPRequestIdentity, expectedAccount: RefreshAccountIdentity,
                           expectedAuth: CapturedOrdinaryRequestAuth? = nil) async throws {
        try await gate()
        let body = try JSONSerialization.data(withJSONObject: ["code": code])
        let path = approveHandoff ? "/api/v2/auth/device/approve-handoff" : "/api/v2/auth/device/deny"
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: path, body: body, requestIdentity: identity,
                expectedAccount: expectedAccount, expectedAuth: expectedAuth)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else { throw APIv2Error.incompleteAuthResponse }
        let value = try HTTPClient.makeJSONDecoder().decode(APIv2DeviceDecision.self, from: response.data)
        guard value.status == (approveHandoff ? "approved" : "denied") else { throw APIv2Error.incompleteAuthResponse }
    }

    /// Ends the login session that `expectedAccount` currently holds. The
    /// request carries the bearer only: v2 logout does not accept
    /// `X-Profile-Id`, so a temporary scope's profile proof is left off too.
    /// `natural_idempotent`, so the usual 401 refresh and resend is safe.
    func logout(expectedAccount: RefreshAccountIdentity) async throws {
        try await gate()
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: "/api/v2/auth/logout",
                expectedAccount: expectedAccount, sendsProfile: false)
        }
        guard response.statusCode == 204 else { throw APIv2Error.incompleteAuthResponse }
    }

    // MARK: Initial playback

    /// One playback request under a captured owner. Fenced before and after
    /// the await; callers check the status they expect.
    func playbackRequest(method: String, suffix: String, body: Data? = nil,
                         auth: CapturedOrdinaryRequestAuth,
                         timeout: HTTPTimeout = .standard) async throws -> HTTPRawResponse {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty else { throw HTTPError.requestIdentityChanged }
        let identity = Self.requestIdentity(auth, profile: profile)
        return try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: "/api/v2/playback" + suffix, body: body,
                    timeout: timeout, requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
    }

    func watchDetail(id: String, libraryId: String? = nil, artwork: [String: String], auth: CapturedOrdinaryRequestAuth) async throws -> WatchDetail {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/watch/\(try catalogPathSegment(id))"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: catalogReadScope(libraryId: libraryId, artwork: artwork),
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try WatchDetail(v2: HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogRead.WatchDetail.self, from: raw.data))
    }

    /// The seek-bar previews of one of an item's files, for versions whose
    /// `trickplay_available` is true.
    func watchTrickplay(id: String, fileId: Int, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2CatalogRead.WatchTrickplay {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        let path = "/api/v2/watch/\(try catalogPathSegment(id))/trickplay"
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: path, query: ["file_id": String(fileId)],
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2CatalogRead.WatchTrickplay.self, from: raw.data)
    }

    func playbackCapabilities(auth: CapturedOrdinaryRequestAuth) async throws -> APIv2PlaybackCapabilities {
        let raw = try await playbackRequest(method: "GET", suffix: "/capabilities", auth: auth)
        guard raw.statusCode == 200 else { throw PlaybackSequencedError.invalidResponse }
        return try HTTPClient.makeJSONDecoder().decode(APIv2PlaybackCapabilities.self, from: raw.data)
    }

    static let loginSessionsPath = "/api/v2/auth/sessions"

    static func loginSessionsQuery(cursor: String?) -> [String: String] {
        var query = ["limit": "200"]
        if let cursor { query["cursor"] = cursor }
        return query
    }

    #if os(iOS)
    func notificationSync(cursor: String?, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2NotificationSyncPage {
        try await gate()
        guard let profile = auth.profileId, !profile.isEmpty,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try Task.checkCancellation()
        let identity = Self.requestIdentity(auth, profile: profile)
        var query = ["limit": String(APIv2NotificationSyncPage.defaultLimit)]
        if let cursor, !cursor.isEmpty { query["cursor"] = cursor }
        let requestQuery = query
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: "GET", path: "/api/v2/notifications/sync", query: requestQuery,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let page = try HTTPClient.makeJSONDecoder().decode(APIv2NotificationSyncPage.self, from: raw.data)
        guard !page.syncCursor.isEmpty, page.unreadCount >= 0,
              page.items.count <= APIv2NotificationSyncPage.defaultLimit,
              page.items.allSatisfy({ !$0.id.isEmpty && $0.profileId == profile }),
              Set(page.items.map(\.id)).count == page.items.count,
              page.initialSnapshot == (cursor == nil),
              page.page.hasMore ? (page.page.nextCursor == page.syncCursor && page.syncCursor != cursor && !page.items.isEmpty) : page.page.nextCursor == nil else {
            throw APIv2Error.invalidNotificationContinuation
        }
        return page
    }

    func applePushRegistrationCapability(auth: CapturedOrdinaryRequestAuth) async throws -> APIv2ApplePushCapability {
        let data = try await applePushRequest(method: "GET", path: Self.applePushCapabilityPath, auth: auth)
        return try HTTPClient.makeJSONDecoder().decode(APIv2ApplePushCapability.self, from: data)
    }

    /// Sends one ordered installation intent. `installationKey` and
    /// `generation` come from `ApplePushInstallationJournal`, which owns their
    /// sequence; an exact replay passes the same three values again. The body
    /// is encoded with sorted keys so a replay sends the same bytes.
    ///
    /// Throws `ApplePushRegistrationError.invalidReceipt` when the server's
    /// receipt does not describe this generation and payload.
    func registerApplePush(_ body: APIv2ApplePushRegistrationBody, installationKey: String, generation: Int64,
                           auth: CapturedOrdinaryRequestAuth,
                           beforeDispatch: (@Sendable () async throws -> Void)? = nil)
        async throws -> APIv2ApplePushRegistrationReceipt {
        let data = try await applePushRequest(method: "POST", path: Self.applePushRegistrationPath,
            body: Self.applePushRegistrationBody(body),
            headers: Self.applePushInstallationHeaders(installationKey: installationKey, generation: generation),
            auth: auth, beforeDispatch: beforeDispatch)
        return try Self.applePushReceipt(from: data, generation: generation, body: body)
    }

    /// Clears this account's installation for `deviceID` on the server
    /// (`resetApplePushInstallation`), after a registration was refused with
    /// `push_installation_key_mismatch`. `installationKey` is the key the
    /// next registration sends; the server leaves an installation already
    /// bound to it alone, so a repeated reset is safe.
    func resetApplePushInstallation(deviceID: String, installationKey: String,
                                    auth: CapturedOrdinaryRequestAuth,
                                    beforeDispatch: (@Sendable () async throws -> Void)? = nil)
        async throws -> APIv2ApplePushResetReceipt {
        let data = try await applePushRequest(method: "POST", path: Self.applePushResetPath,
            body: Self.applePushResetBody(deviceID: deviceID),
            headers: Self.applePushResetHeaders(installationKey: installationKey), auth: auth,
            beforeDispatch: beforeDispatch)
        return try Self.applePushResetReceipt(from: data)
    }

    /// One page of the account's login sessions (`listSessions`), with the
    /// caller's own session. The push registrar compares two saved
    /// addresses' sessions to prove they reach one backend.
    func loginSessions(cursor: String?, auth: CapturedOrdinaryRequestAuth) async throws -> APIv2LoginSessionPage {
        let data = try await applePushRequest(method: "GET", path: Self.loginSessionsPath,
            query: Self.loginSessionsQuery(cursor: cursor), auth: auth)
        return try HTTPClient.makeJSONDecoder().decode(APIv2LoginSessionPage.self, from: data)
    }

    static let applePushCapabilityPath = "/api/v2/devices/push/apple/capabilities"
    static let applePushRegistrationPath = "/api/v2/devices/push/apple"
    static let applePushRetirementPath = "/api/v2/devices/push/apple/retire"
    static let applePushResetPath = "/api/v2/devices/push/apple/reset"

    /// Its own session: a retirement goes to a server that may no longer be
    /// saved, outside `HTTPClient`'s identity gate and credentials.
    static let applePushRetirementSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration,
                          delegate: InsecureRedirectRefusingDelegate.shared,
                          delegateQueue: nil)
    }()

    /// Tells `serverURL` to drop this device's Apple push registration
    /// (`retireApplePushInstallation`). No session: the installation key
    /// proves the device, and `generation`, allocated by
    /// `ApplePushInstallationJournal` and persisted before this is called,
    /// orders the retirement against registrations. Replaying the same
    /// generation is safe.
    ///
    /// Returns on 200, including when the server held no registration.
    /// Throws `APIv2Error` for any other status, as the registration
    /// transports do, and `ApplePushRegistrationError.invalidReceipt` for a
    /// 200 that does not describe this generation.
    static func retireApplePushInstallation(serverURL: String, deviceID: String, installationKey: String,
                                            generation: Int64,
                                            session: URLSession = APIv2Client.applePushRetirementSession) async throws {
        let request = try applePushRetirementRequest(serverURL: serverURL, deviceID: deviceID,
            installationKey: installationKey, generation: generation)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let problem = try? HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: data) {
                throw APIv2Error.problem(problem)
            }
            throw APIv2Error.httpStatus(status)
        }
        guard let receipt = try? HTTPClient.makeJSONDecoder().decode(APIv2ApplePushRetirementReceipt.self, from: data),
              receipt.generation == String(generation), receipt.removed else {
            throw ApplePushRegistrationError.invalidReceipt
        }
    }

    /// The retirement request: installation headers, device identity and a
    /// sorted-keys body, and no `Authorization` or profile headers.
    static func applePushRetirementRequest(serverURL: String, deviceID: String, installationKey: String,
                                           generation: Int64) throws -> URLRequest {
        let headers = try applePushInstallationHeaders(installationKey: installationKey, generation: generation)
        let base = ServerRegistry.normalize(url: serverURL)
        guard !deviceID.isEmpty, let url = URL(string: base + applePushRetirementPath) else {
            throw ApplePushRegistrationError.invalidInstallation
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        AppleDeviceIdentity.current.applyHeaders(to: &request)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = try encoder.encode(APIv2ApplePushRetirementBody(deviceId: deviceID))
        return request
    }

    /// The ordered-registration headers, refused before anything is sent
    /// when the journal handed over a value outside the contract.
    static func applePushInstallationHeaders(installationKey: String, generation: Int64) throws -> [String: String] {
        guard ApplePushInstallationJournal.isInstallationKey(installationKey), generation > 0 else {
            throw ApplePushRegistrationError.invalidInstallation
        }
        return ["X-Push-Installation-Key": installationKey, "X-Push-Generation": String(generation)]
    }

    /// The reset carries the installation key and no generation.
    static func applePushResetHeaders(installationKey: String) throws -> [String: String] {
        guard ApplePushInstallationJournal.isInstallationKey(installationKey) else {
            throw ApplePushRegistrationError.invalidInstallation
        }
        return ["X-Push-Installation-Key": installationKey]
    }

    static func applePushResetBody(deviceID: String) throws -> Data {
        guard !deviceID.isEmpty else { throw ApplePushRegistrationError.invalidInstallation }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(APIv2ApplePushResetBody(deviceId: deviceID))
    }

    static func applePushResetReceipt(from data: Data) throws -> APIv2ApplePushResetReceipt {
        try HTTPClient.makeJSONDecoder().decode(APIv2ApplePushResetReceipt.self, from: data)
    }

    /// Sorted keys, so a replay sends the same bytes whichever server
    /// session sends it.
    static func applePushRegistrationBody(_ body: APIv2ApplePushRegistrationBody) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(body)
    }

    static func applePushReceipt(from data: Data, generation: Int64,
                                 body: APIv2ApplePushRegistrationBody) throws -> APIv2ApplePushRegistrationReceipt {
        let receipt = try HTTPClient.makeJSONDecoder().decode(APIv2ApplePushRegistrationReceipt.self, from: data)
        guard receipt.generation == String(generation), !receipt.id.isEmpty, !receipt.serverDeviceId.isEmpty,
              receipt.pushMode == body.pushMode else {
            throw ApplePushRegistrationError.invalidReceipt
        }
        return receipt
    }

    /// `beforeDispatch` runs right before the request leaves, after the
    /// credential capture and any refresh.
    private func applePushRequest(method: String, path: String, query: [String: String] = [:], body: Data? = nil,
                                  headers: [String: String] = [:],
                                  auth: CapturedOrdinaryRequestAuth,
                                  beforeDispatch: (@Sendable () async throws -> Void)? = nil) async throws -> Data {
        try await gate()
        guard case .persistentServer = auth.credentialOwner, let profile = auth.profileId, !profile.isEmpty else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, query: query, body: body, headers: headers,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth,
                    beforeDispatch: beforeDispatch)
            }
        }
        try Task.checkCancellation()
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return raw.data
    }
    #endif

    // MARK: Owner-bound raw requests

    /// Captures the owner a multi-request sequence is bound to. Each
    /// `ownedRequest` in the sequence names it, so a server, account or
    /// profile switch refuses the remaining requests instead of sending them
    /// to the replacement.
    func captureRequestOwner() async throws -> CapturedOrdinaryRequestAuth {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        return auth
    }

    /// Whether `auth` still describes the current owner.
    func isCurrentOwner(_ auth: CapturedOrdinaryRequestAuth) async -> Bool {
        await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil
    }

    /// Sends one request with a caller-built body under `auth` and returns the
    /// undecoded 2xx response; the caller asserts the exact status. A non-2xx
    /// answer throws `APIv2Error`. Never retried here.
    ///
    /// An owner change is reported by when it was caught:
    /// `APIv2OwnerChangedBeforeDispatch` when the request never reached the
    /// URL session (this guard, the fence's entry check, or `HTTPClient`'s
    /// dispatch gate and owner checks), and `HTTPError.requestIdentityChanged`
    /// or `.authorityChanged` when the request was sent and its outcome
    /// discarded.
    func ownedRequest(method: String, path: String, body: Data? = nil, contentType: String = "application/json",
                      timeout: HTTPTimeout = .standard,
                      auth: CapturedOrdinaryRequestAuth) async throws -> HTTPRawResponse {
        try await gate()
        let dispatch = HTTPDispatchRecord()
        do {
            guard await isCurrentOwner(auth) else { throw HTTPError.requestIdentityChanged }
            let identity = auth.profileId.map { Self.requestIdentity(auth, profile: $0) }
            return try await tokenStore.withOwnerFence(auth) {
                try await mapErrors {
                    try await http.requestData(method: method, path: path, body: body, contentType: contentType,
                        headers: auth.profileId == nil ? ["X-Profile-Id": ""] : [:], timeout: timeout,
                        requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth,
                        dispatchRecord: dispatch)
                }
            }
        } catch HTTPError.requestIdentityChanged where !dispatch.didDispatch {
            throw APIv2OwnerChangedBeforeDispatch()
        } catch HTTPError.authorityChanged where !dispatch.didDispatch {
            throw APIv2OwnerChangedBeforeDispatch()
        } catch is CancellationError where !dispatch.didDispatch {
            throw APIv2CancelledBeforeDispatch()
        }
    }

    // MARK: Internals

    /// Refuses relative-URL (active-session) operations while the active
    /// server is known to be v1-only. Explicit-URL candidate probes skip this.
    func gate() async throws {
        if await isUpdateRequired() { throw APIv2Error.serverUpdateRequired }
    }

    /// The supplied owner, else the current one. Capturing only when nothing
    /// was supplied saves a TokenStore hop on every app call site.
    func ownerOrCurrent(_ auth: CapturedOrdinaryRequestAuth?) async -> CapturedOrdinaryRequestAuth? {
        if let auth { return auth }
        return await tokenStore.captureOrdinaryRequestAuth()
    }

    static func requestIdentity(_ auth: CapturedOrdinaryRequestAuth, profile: String) -> HTTPRequestIdentity {
        HTTPRequestIdentity(serverId: auth.account.serverId, serverURL: auth.account.serverURL,
            profileId: profile, clientFamily: AppleDeviceIdentity.current.clientFamily,
            localAccountId: auth.account.localAccountId)
    }

    /// A strong entity tag: quoted, non-empty, single line. Anything else is
    /// refused rather than echoed back as an `If-Match` precondition.
    static func entityTag(_ tag: String?) throws -> String {
        guard let tag, tag.count > 2, tag.first == "\"", tag.last == "\"",
              !tag.contains("\r"), !tag.contains("\n") else { throw APIv2Error.missingEntityTag }
        return tag
    }

    func mapErrors<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch HTTPError.http(let statusCode, let body) {
            if let body, let data = body.data(using: .utf8),
               let problem = try? HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: data) {
                throw APIv2Error.problem(problem)
            }
            // Every path here is `/api/v2`, so Go's plain 404 can only come
            // from a v1-only server's legacy listener.
            if statusCode == 404, APIv2Probe.isLegacyNotFound(body: body) {
                throw APIv2Error.serverUpdateRequired
            }
            throw APIv2Error.httpStatus(statusCode)
        }
    }
}

/// `GET /api/v2/capabilities/unavailable-episodes`.
private struct APIv2UnavailableEpisodesCapability: Decodable {
    let state: String
    let allowed: Bool?
    /// Servers that predate the unavailable-seasons list leave it out.
    let unavailableSeasons: Bool?
}
