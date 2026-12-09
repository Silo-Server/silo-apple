import Foundation

/// Bare-bones authenticated GET helper for the Top Shelf extension.
///
/// The main app's `HTTPClient` owns a lot we don't need here: in-flight
/// request cancellation, cookie storage, logging, persisted token rotation.
/// The extension runs for a few seconds with no UI to refresh into, so each
/// call is a single `URLSession.data(for:)` with pre-attached headers and a
/// 5 s timeout.
///
/// Access tokens expire after the server's `auth.access_token_expiry` (8 h by
/// default), so a Top Shelf run long after the app last ran sees a 401. The
/// client then refreshes once from the stored refresh token, in memory only,
/// and retries. The new pair is never written to the shared Keychain: the app
/// owns it. Refresh tokens are not single-use; the server checks the signature
/// and the session and consumes nothing, so the app's token stays valid. A
/// 401 that survives the refresh means the session is gone; the caller
/// returns no content and the system shows the static top-shelf image.
///
/// Lives in Shared so the test bundles can reach it.
struct TopShelfHTTPClient {
    enum Error: Swift.Error {
        case notAuthenticated
        case invalidURL
        case unexpectedStatus(Int)
        /// A Home row read answered another `section_type` than the layout.
        case sectionTypeChanged
    }

    let defaults: SharedDefaults
    let accounts: AccountStore
    let session: URLSession
    /// Read once by `authenticated()` so each request skips the keychain.
    private var credentials: Credentials?

    /// The account and profile a set of credentials was read for.
    private struct Scope: Equatable {
        let serverID: String
        let localAccountID: String
        let profileID: String?
        let accountEpoch: String?
    }

    private struct Credentials {
        let scope: Scope
        let serverURL: String
        let tokens: AccessTokenSlot
        let profileID: String?
        let profileToken: String?
    }

    /// The access token every copy of one authenticated client sends, so
    /// requests that hit the same expired token share a single refresh.
    private actor AccessTokenSlot {
        private(set) var accessToken: String
        private let refreshToken: String?
        private var refresh: Task<String?, Never>?

        init(accessToken: String, refreshToken: String?) {
            self.accessToken = accessToken
            self.refreshToken = refreshToken
        }

        /// The token to retry with after `rejected` drew a 401, or nil when
        /// the one refresh this client may make failed or already produced
        /// `rejected`.
        func replacement(
            for rejected: String,
            refreshing perform: @escaping @Sendable (String) async -> String?
        ) async -> String? {
            if refresh == nil, let refreshToken {
                refresh = Task { await perform(refreshToken) }
            }
            guard let fresh = await refresh?.value, fresh != rejected else { return nil }
            accessToken = fresh
            return fresh
        }
    }

    /// Refuses HTTPS-to-HTTP redirects, which would resend the bearer and the
    /// refresh token unencrypted.
    static let defaultSession = URLSession(configuration: .default,
                                           delegate: InsecureRedirectRefusingDelegate.shared,
                                           delegateQueue: nil)

    init(defaults: SharedDefaults = .shared,
         keychain: SharedKeychain = SharedKeychain(),
         session: URLSession = TopShelfHTTPClient.defaultSession) {
        self.defaults = defaults
        self.accounts = AccountStore(keychain: keychain, defaults: defaults)
        self.session = session
    }

    /// The current device user's active account: the one this user (on
    /// Apple TV, this Apple TV user) selected on their active server. Never
    /// another account on that server, such as the one another Apple TV user
    /// used last. Nil without a selection, while it needs signing in again,
    /// and when it can't be read.
    private func activeAccount() -> Account? {
        guard let scope = AccountScope.current(defaults: defaults),
              let account = try? accounts.account(scope.localAccountId, onServer: scope.serverId),
              account.isSignedIn else { return nil }
        return account
    }

    var isPersonalizedContentAllowed: Bool {
        guard let account = activeAccount() else { return false }
        let state = ProfileLaunchState.load(from: defaults)
        return TopShelfProfilePolicy.allowsPersonalizedContent(
            state: state,
            localAccountID: account.localAccountId,
            activeProfileID: defaults.string(forKey: SharedStorage.profileIdKey),
            accountEpoch: account.epoch?.uuidString,
            hasStoredProfileToken: accounts.profileToken(
                for: account.localAccountId, onServer: account.serverId
            ) != nil
        )
    }

    /// True while personalized content is allowed and the active account and
    /// profile are still the ones this copy's credentials were read for, so
    /// a profile switch mid-request cannot publish the previous profile's shelf.
    var isCurrentScope: Bool {
        guard let credentials, isPersonalizedContentAllowed else { return false }
        return currentScope() == credentials.scope
    }

    private func currentScope() -> Scope? {
        guard let account = activeAccount() else { return nil }
        return scope(of: account)
    }

    private func scope(of account: Account) -> Scope {
        Scope(
            serverID: account.serverId,
            localAccountID: account.localAccountId,
            profileID: defaults.string(forKey: SharedStorage.profileIdKey),
            accountEpoch: account.epoch?.uuidString
        )
    }

    /// A copy carrying the active account's credentials, or nil without an
    /// access token. Check `isPersonalizedContentAllowed` first.
    func authenticated() -> TopShelfHTTPClient? {
        guard let account = activeAccount(),
              let accessToken = account.accessToken,
              let serverURL = defaults.string(forKey: SharedStorage.serverUrlKey),
              !serverURL.isEmpty,
              // The bearer only goes to the address the account was saved
              // for. The app stores both normalized (`ServerRegistry.normalize`).
              serverURL == account.origin
        else { return nil }
        let scope = self.scope(of: account)
        var client = self
        client.credentials = Credentials(
            scope: scope,
            serverURL: serverURL,
            tokens: AccessTokenSlot(
                accessToken: accessToken,
                refreshToken: account.refreshToken
            ),
            profileID: scope.profileID,
            profileToken: accounts.profileToken(for: account.localAccountId, onServer: account.serverId)
        )
        return client
    }

    /// Negotiate the same large-image contract as the main tvOS app. Older
    /// servers and transient failures return an empty query, preserving the
    /// extension's existing fallback behavior.
    func fetchImageSizeQuery() async -> [String: String] {
        let capability: ImageSizeCapabilityResponse? = try? await get(
            "/api/v2/images/capabilities"
        )
        return ImageSizeSelection.queryEntries(
            capability: capability,
            prefersLargeImages: true
        )
    }

    /// The Continue Watching and Next Up rows, in display order. Reads the
    /// layout, then only those rows: the whole of Home runs to about 1 MB on
    /// a large server, too much for the extension's memory limit. A row read
    /// answers at the row's own limit, as the full list does, so the shelf's
    /// sort and cap pick the same cards; `item_limit` would cut each row in
    /// the server's order first.
    ///
    /// A row whose read fails, or whose type no longer matches the layout (an
    /// admin can retype a section and keep its id), is left out and counted,
    /// as the full list answers a failed row empty. When every row fails, the
    /// first row's error is thrown, as is a failed layout read, a scope
    /// change during any read, or cancellation.
    func fetchHomeSections(imageSizeQuery: [String: String]) async throws -> TopShelfSectionsResponse {
        let layout: TopShelfHomeLayout = try await get("/api/v2/home/layout")
        let entries = layout.sections.filter { TopShelfRow.isShown($0.sectionType) }
        let results = try await withThrowingTaskGroup(of: (Int, Result<TopShelfSection, Swift.Error>).self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask { (index, try await fetchRow(entry, imageSizeQuery: imageSizeQuery)) }
            }
            // Layout order, whichever read finishes first: rows without
            // progress timestamps keep this order through the shelf's sort.
            var results = [Result<TopShelfSection, Swift.Error>?](repeating: nil, count: entries.count)
            for try await (index, result) in group { results[index] = result }
            return results.compactMap { $0 }
        }
        // A row that failed after a scope change was never scope-checked.
        guard isCurrentScope else { throw Error.notAuthenticated }
        let sections = results.compactMap { try? $0.get() }
        if sections.isEmpty, case .failure(let error)? = results.first { throw error }
        return TopShelfSectionsResponse(sections: sections, failedSectionCount: results.count - sections.count)
    }

    /// One row read's outcome. Throws only what ends the whole read: a scope
    /// change or cancellation.
    private func fetchRow(
        _ entry: TopShelfHomeLayout.Entry,
        imageSizeQuery: [String: String]
    ) async throws -> Result<TopShelfSection, Swift.Error> {
        guard let segment = CatalogPathSegment.encode(entry.id) else { return .failure(Error.invalidURL) }
        do {
            let row: TopShelfSection = try await get(
                "/api/v2/home/sections/\(segment)/items",
                query: imageSizeQuery
            )
            return row.sectionType == entry.sectionType ? .success(row) : .failure(Error.sectionTypeChanged)
        } catch Error.notAuthenticated {
            throw Error.notAuthenticated
        } catch _ where Task.isCancelled {
            throw CancellationError()
        } catch {
            return .failure(error)
        }
    }

    /// The Recommendations screen's rows, with their cards.
    func fetchRecommendations(imageSizeQuery: [String: String]) async throws -> TopShelfDiscoverResponse {
        try await get("/api/v2/recommendations/discover", query: imageSizeQuery)
    }

    func fetchSeasons(
        seriesId: String,
        imageSizeQuery: [String: String]
    ) async throws -> TopShelfSeasonsResponse {
        guard let segment = CatalogPathSegment.encode(seriesId) else { throw Error.invalidURL }
        return try await get(
            "/api/v2/catalog/series/\(segment)/seasons",
            query: imageSizeQuery
        )
    }

    func fetchItemDetail(
        contentId: String,
        imageSizeQuery: [String: String]
    ) async throws -> TopShelfItemDetail {
        guard let segment = CatalogPathSegment.encode(contentId) else { throw Error.invalidURL }
        return try await get(
            "/api/v2/catalog/items/\(segment)",
            query: imageSizeQuery
        )
    }

    // MARK: - Private

    private func get<T: Decodable>(
        _ path: String,
        query: [String: String] = [:]
    ) async throws -> T {
        // Rechecked per request and after every await: a timed profile policy
        // can expire, or the account or profile change, while a request or
        // the token refresh is in flight.
        guard isCurrentScope, let credentials else { throw Error.notAuthenticated }
        guard let url = Self.url(credentials.serverURL, path: path, query: query) else {
            throw Error.invalidURL
        }

        let token = await credentials.tokens.accessToken
        var (data, http) = try await send(url, credentials: credentials, bearer: token)
        let serverURL = credentials.serverURL
        if http.statusCode == 401 {
            // Never spend a refresh token the app may have signed out of.
            guard isCurrentScope else { throw Error.notAuthenticated }
            if let fresh = await credentials.tokens.replacement(for: token, refreshing: { [session] refreshToken in
                await Self.refreshedAccessToken(serverURL: serverURL, refreshToken: refreshToken, session: session)
            }) {
                guard isCurrentScope else { throw Error.notAuthenticated }
                (data, http) = try await send(url, credentials: credentials, bearer: fresh)
            }
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Error.unexpectedStatus(http.statusCode)
        }
        guard isCurrentScope else { throw Error.notAuthenticated }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.userInfo[ArtworkURLResolver.serverURLKey] = http.url ?? url
        return try decoder.decode(T.self, from: data)
    }

    private func send(
        _ url: URL,
        credentials: Credentials,
        bearer: String
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        if let profileID = credentials.profileID {
            request.setValue(profileID, forHTTPHeaderField: "X-Profile-Id")
        }
        if let profileToken = credentials.profileToken {
            request.setValue(profileToken, forHTTPHeaderField: "X-Profile-Token")
        }
        return try await Self.send(request, session: session)
    }

    private static func send(
        _ request: URLRequest,
        session: URLSession
    ) async throws -> (Data, HTTPURLResponse) {
        var request = request
        AppLanguage.applyHeader(to: &request)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Error.unexpectedStatus(0)
        }
        return (data, http)
    }

    private static func url(_ serverURL: String, path: String, query: [String: String] = [:]) -> URL? {
        guard var components = URLComponents(string: serverURL) else { return nil }
        let base = components.percentEncodedPath
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        components.percentEncodedPath = trimmed + path
        if !query.isEmpty {
            components.queryItems = query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url
    }

    private struct RefreshBody: Encodable { let refreshToken: String }
    private struct RefreshedTokens: Decodable { let accessToken: String }

    /// `POST /api/v2/auth/refresh` without a bearer. Only the access token is
    /// kept; nil on any failure, which leaves the original 401 standing.
    private static func refreshedAccessToken(
        serverURL: String,
        refreshToken: String,
        session: URLSession
    ) async -> String? {
        guard let url = url(serverURL, path: "/api/v2/auth/refresh") else { return nil }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? encoder.encode(RefreshBody(refreshToken: refreshToken))
        guard let (data, http) = try? await send(request, session: session),
              (200..<300).contains(http.statusCode) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode(RefreshedTokens.self, from: data))?.accessToken
    }
}
