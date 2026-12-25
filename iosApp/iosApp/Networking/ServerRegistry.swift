import Foundation
import OSLog
import Synchronization
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A single Silo server the user has added to the device.
///
/// The registry stores one of these per remembered server. Its accounts and
/// their tokens live in `AccountStore`, keyed by `id`, never in the entry
/// itself, and so does the profile each account opens with. The display
/// name is always server-administered through the advertised `fetchedName`.
struct ServerEntry: Codable, Identifiable, Equatable, Hashable {
    /// Stable client-derived ID: base64url of the normalized URL; reversible
    /// via `url(forServerId:)`.
    let id: String

    /// Normalized base URL (trailing slash stripped, whitespace trimmed).
    var url: String

    /// Advertised by native branding. Filled on first successful connect and
    /// refreshed on server activation.
    var fetchedName: String?

    /// When this server was last activated. Used only for sorting the
    /// list; not part of identity.
    var lastUsedAt: Date

    /// The deployment identity the server reported from
    /// `GET /api/v2/system/identity` at this URL. It lets one deployment be
    /// recognised across public, LAN, and network-plugin addresses without
    /// changing `id`, which still keys credentials and settings. Self-asserted:
    /// it groups and matches servers but never authorizes anything by itself.
    var verifiedServerId: String?

    /// Display label for lists/menus. Server-advertised name → URL.
    var displayName: String {
        if let name = fetchedName, !name.isEmpty { return name }
        return url
    }

    /// Read only while migrating the pre-profile-launch registry schema. New
    /// registry writes deliberately omit profile identity because the server
    /// list is shared across Apple TV users while profile choice is not.
    fileprivate(set) var legacyProfileId: String?

    init(
        id: String,
        url: String,
        fetchedName: String?,
        lastUsedAt: Date,
        verifiedServerId: String? = nil
    ) {
        self.id = id
        self.url = url
        self.fetchedName = fetchedName
        self.lastUsedAt = lastUsedAt
        self.legacyProfileId = nil
        self.verifiedServerId = ServerIdentity.usable(verifiedServerId)
    }

    /// This entry under `existing`'s id and URL.
    fileprivate func keepingIdentity(of existing: ServerEntry) -> ServerEntry {
        guard existing.id != id else { return self }
        var copy = ServerEntry(
            id: existing.id,
            url: existing.url,
            fetchedName: fetchedName,
            lastUsedAt: lastUsedAt,
            verifiedServerId: verifiedServerId
        )
        copy.legacyProfileId = legacyProfileId
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case url
        case fetchedName
        case profileId
        case lastUsedAt
        case verifiedServerId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        url = try container.decode(String.self, forKey: .url)
        fetchedName = try container.decodeIfPresent(String.self, forKey: .fetchedName)
        lastUsedAt = try container.decode(Date.self, forKey: .lastUsedAt)
        legacyProfileId = try container.decodeIfPresent(String.self, forKey: .profileId)
        verifiedServerId = ServerIdentity.usable(
            try container.decodeIfPresent(String.self, forKey: .verifiedServerId)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(url, forKey: .url)
        try container.encodeIfPresent(fetchedName, forKey: .fetchedName)
        // Retain pre-split profile identity only until its current-user
        // launch mapping has been durably written and read back. New entries
        // always leave this nil, so normal registry payloads contain no
        // profile identity.
        try container.encodeIfPresent(legacyProfileId, forKey: .profileId)
        try container.encode(lastUsedAt, forKey: .lastUsedAt)
        try container.encodeIfPresent(verifiedServerId, forKey: .verifiedServerId)
    }
}

/// Wire shape for the persisted registry. Kept as a separate struct so a
/// future schema bump can change keys without breaking `ServerEntry`.
private struct RegistryState: Codable {
    var activeServerId: String?
    var entries: [ServerEntry]
}

private struct SharedRegistryState: Codable {
    var entries: [ServerEntry]
}

enum ServerRegistryError: LocalizedError {
    case persistenceFailed

    var errorDescription: String? {
        AppLanguage.string(.errorsAppleServersPersistenceFailed)
    }
}

/// Owns the list of known Silo servers and which one is currently
/// active. Singleton via `.shared`; observed by SwiftUI via `@Observable`.
///
/// Per-server persistence splits across two stores:
/// - **UserDefaults** (`siloServerRegistry.v1`): the server list and
///   active ID on iOS/macOS. tvOS stores the shared list in the
///   user-independent Keychain and the active ID in current-user defaults.
/// - **`AccountStore`**: each server's accounts and their tokens, read for
///   the active server by `TokenStore.switchActiveServer`.
///
/// The registry is the single source of truth for URL + name.
/// `AccountStore` is the single source of truth for accounts and tokens.
/// They coordinate through `switchActiveServer` — the registry writes the
/// active ID and the active URL to UserDefaults, then tells TokenStore to
/// load that server's account. At launch the registry also runs
/// `AccountMigration`, which needs the server list.
@Observable
final class ServerRegistry {
    static let shared = ServerRegistry()

    private let activeServerSnapshot = Mutex<String?>(nil)

    /// Actor-safe identity snapshot for background coordinators. SwiftUI uses
    /// the observable instance property below, while async services use this
    /// lock-protected mirror instead of racing that mutable UI state.
    static var activeServerIDSnapshot: String? {
        shared.activeServerSnapshot.withLock { $0 }
    }

    static let defaultsKey = "siloServerRegistry.v1"
    static let migratedKey = "siloServerRegistry.migrated.v1"
    /// Pre-rename names of the two keys above; `adoptLegacyDefaultsKeys`
    /// moves them once.
    private static let legacyDefaultsKey = "continuumServerRegistry.v1"
    private static let legacyMigratedKey = "continuumServerRegistry.migrated.v1"
    private static let sharedTVRegistryAccount = SharedStorage.keychainAccountPrefix + "serverRegistry.v2"
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "ServerRegistry"
    )

    // Active server state. Synchronous reads from SwiftUI bodies and async
    // reads from HTTPClient both flow through these. Mutation always goes
    // through `persist()` to keep UserDefaults and `@Observable` views in
    // sync.
    private(set) var entries: [ServerEntry] = []
    private(set) var activeServerId: String? {
        didSet {
            let value = activeServerId
            activeServerSnapshot.withLock { $0 = value }
        }
    }

    private let defaults: SharedDefaults
    private let keychain: SharedKeychain
    private let accounts: AccountStore
    private let launchPreferences: ProfileLaunchPreferences
    /// False when the stored server list could not be read at launch, so an
    /// empty list is not evidence that no session needs migrating.
    private var serverListIsComplete = true
    /// False until `init` finishes. A breadcrumb reads
    /// `activeServerIDSnapshot`, which is `shared`, so one recorded while
    /// `shared` is still being built re-enters its initializer and traps.
    @ObservationIgnored private var initialized = false
    private let tokenStore: TokenStore
    private let httpClient: HTTPClient
    private let persistenceOverride: (([ServerEntry], String?) -> Bool)?
    /// Turns the server's push registration off (`ApplePushRegistrationCoordinator.unregister`).
    private let unregisterPush: @Sendable (String) async -> Void
    /// Turns it back on after a removal that did not happen (`ApplePushRegistrationCoordinator.restore`).
    private let restorePush: @Sendable (String) async -> Void

    init(
        defaults: SharedDefaults = .shared,
        keychain: SharedKeychain = SharedKeychain(),
        accounts: AccountStore? = nil,
        launchPreferences: ProfileLaunchPreferences = .shared,
        persistenceOverride: (([ServerEntry], String?) -> Bool)? = nil,
        tokenStore: TokenStore = .shared,
        httpClient: HTTPClient = .shared,
        unregisterPush: @escaping @Sendable (String) async -> Void = { serverID in
            #if os(iOS)
            await ApplePushRegistrationCoordinator.shared.unregister(serverID: serverID)
            #endif
        },
        restorePush: @escaping @Sendable (String) async -> Void = { serverID in
            #if os(iOS)
            await ApplePushRegistrationCoordinator.shared.restore(serverID: serverID)
            #endif
        }
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.accounts = accounts ?? AccountStore(keychain: keychain, defaults: defaults)
        self.launchPreferences = launchPreferences
        self.persistenceOverride = persistenceOverride
        self.tokenStore = tokenStore
        self.httpClient = httpClient
        self.unregisterPush = unregisterPush
        self.restorePush = restorePush
        Self.adoptLegacyDefaultsKeys(defaults)
        load()
        migrateLegacyIfNeeded()
        migrateLegacyProfileMappingsIfNeeded()
        migrateAccountsIfNeeded()
        mergeDuplicateServers()
        #if !os(tvOS)
        repairActiveServerMirror()
        #endif
        let initialActiveServerId = activeServerId
        activeServerSnapshot.withLock { $0 = initialActiveServerId }
        observeForegroundForDuplicateServerProof()
        scheduleDuplicateServerProof()
        initialized = true
    }

    // MARK: - Sync accessors (SwiftUI-safe)

    var activeServer: ServerEntry? {
        guard let id = activeServerId else { return nil }
        return entries.first(where: { $0.id == id })
    }

    var activeServerUrl: String { activeServer?.url ?? "" }
    var activeProfileId: String? { defaults.string(forKey: SharedStorage.profileIdKey) }
    var hasActiveServer: Bool { activeServer != nil }

    // MARK: - Lookups

    func entry(with id: String) -> ServerEntry? {
        entries.first(where: { $0.id == id })
    }

    /// Sort for the picker: active first, then most-recently-used.
    var sortedEntries: [ServerEntry] {
        entries.sorted { a, b in
            if a.id == activeServerId { return true }
            if b.id == activeServerId { return false }
            return a.lastUsedAt > b.lastUsedAt
        }
    }

    // MARK: - Mutations

    /// Insert or update an entry. A new address proven to reach a server
    /// saved under another address (`mergeDuplicateServers`) takes that
    /// entry's place, since the person just chose it; without a proof it is
    /// saved as its own entry. Returns the saved entry.
    @discardableResult
    func addOrUpdate(_ entry: ServerEntry) -> ServerEntry? {
        let previousEntries = entries
        let update = staging(entry)
        entries = update.entries
        guard persist() else {
            entries = previousEntries
            _ = persist()
            // "Add server" silently doing nothing is a top unreproducible
            // report; on tvOS this means the shared Keychain write failed.
            recordRegistryEvent(
                phase: "addServer",
                outcome: "failed",
                reason: "persistFailed"
            )
            return nil
        }
        registerDiagnosticsSensitiveHosts([update.entry])
        return finishSaving(update.entry, isExistingEntry: update.existing)
    }

    /// Build the proposed registry without publishing or writing any of it.
    private func staging(_ entry: ServerEntry) -> (entries: [ServerEntry], entry: ServerEntry, existing: Bool) {
        var next = entries
        var merged = entry
        let existingIndex = index(matching: entry.id)
        if let existingIndex {
            let existing = entries[existingIndex]
            // A saved entry for the same origin keeps its id and URL, which
            // key its credentials and settings, even when this one differs
            // only in scheme or host case.
            merged = entry.keepingIdentity(of: existing)
            if merged.fetchedName == nil || merged.fetchedName?.isEmpty == true {
                merged.fetchedName = existing.fetchedName
            }
            if merged.verifiedServerId == nil {
                merged.verifiedServerId = existing.verifiedServerId
            }
            next[existingIndex] = merged
        } else {
            next.append(merged)
        }
        return (next, merged, existingIndex != nil)
    }

    @discardableResult
    private func finishSaving(_ merged: ServerEntry, isExistingEntry: Bool) -> ServerEntry? {
        // Emitted after host registration, not before: this line carries no
        // hostname, but on the very first add there is a window where the
        // redactor does not yet know this host, and no diagnostics line should
        // be written inside it.
        recordRegistryEvent(
            phase: "addServer",
            outcome: "succeeded",
            reason: isExistingEntry ? "updatedExisting" : "addedNew"
        )
        // The list just written is what storage holds now. A migration that
        // launch deferred retries before this server is signed in to.
        serverListIsComplete = true
        migrateAccountsIfNeeded()
        if !isExistingEntry {
            // Saved again at an address merged away earlier: its own server now.
            accounts.forgetMergedServer(merged.id)
        }
        let survivors = mergeDuplicateServersAfterLaunch(preferring: isExistingEntry ? nil : merged.id)
        scheduleDuplicateServerProof()
        return self.entry(with: survivors[merged.id] ?? merged.id)
    }

    /// The saved entry for `serverId`'s origin: an exact id, else one whose
    /// scheme and host differ only in case (or that spells out a default port).
    func entry(matching serverId: String) -> ServerEntry? {
        index(matching: serverId).map { entries[$0] }
    }

    private func index(matching serverId: String) -> Int? {
        entries.firstIndex(where: { $0.id == serverId })
            ?? entries.firstIndex(where: { Self.serverIdsMatch($0.id, serverId) })
    }

    @discardableResult
    func updateFetchedName(for serverId: String, fetchedName: String?) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.id == serverId }) else { return false }
        // Runs on launch, every switch and every reachability recovery; skip
        // the persist (a Keychain round trip on tvOS) when nothing changed.
        guard let name = fetchedName, !name.isEmpty, entries[idx].fetchedName != name else { return true }
        let previousEntries = entries
        entries[idx].fetchedName = name
        guard persist() else {
            entries = previousEntries
            _ = persist()
            return false
        }
        return true
    }

    /// Records the deployment identity a server reported at its registry URL.
    /// A blank value is ignored: losing the identity is never an improvement
    /// over a stale one. A saved server under another address that reported
    /// the same identity, and is proven to be the same server, is merged with
    /// this one (`mergeDuplicateServers`), so `serverId` may be gone afterwards.
    @discardableResult
    func updateVerifiedServerId(for serverId: String, verifiedServerId: String?) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.id == serverId }),
              let identity = ServerIdentity.usable(verifiedServerId) else { return false }
        guard entries[idx].verifiedServerId != identity else { return true }
        let previousEntries = entries
        entries[idx].verifiedServerId = identity
        guard persist() else {
            entries = previousEntries
            _ = persist()
            return false
        }
        mergeDuplicateServersAfterLaunch()
        scheduleDuplicateServerProof()
        return true
    }

    /// The saved server that belongs to the deployment `verifiedServerId`,
    /// if any. Prefers the active server when it qualifies.
    func entry(verifiedServerId: String?) -> ServerEntry? {
        guard let identity = ServerIdentity.usable(verifiedServerId) else { return nil }
        if let active = activeServer, active.verifiedServerId == identity { return active }
        return sortedEntries.first { $0.verifiedServerId == identity }
    }

    // MARK: - Merging duplicate servers

    /// Folds saved entries proven to reach one server into one (spec §5):
    /// one server saved under two addresses, such as a LAN and a remote URL,
    /// shows as one server with every account once. Entries that report one
    /// `verifiedServerId` are only candidates, since that ID is
    /// self-asserted; a pair merges once `LoginSessionProof` has shown both
    /// addresses reach one backend (`ServerMerge.prove`), and until then
    /// they stay separate. Nothing here uses the network: the proof runs
    /// after launch (`scheduleDuplicateServerProof`), and its stored result
    /// lets a proven pair merge offline later.
    ///
    /// An `https` entry survives an `http` one, so no account moves to a
    /// cleartext address it hasn't used. Otherwise the entry the person just
    /// added survives (`preferring`), else the active one, else the most
    /// recently used. It keeps its id and URL, and the other address is
    /// dropped. Its accounts and local data move to the survivor
    /// (`AccountStore.planServerMerge`, `ServerMerge`): moves first, then the
    /// account index commits, then the registry, then the leftovers go, so a
    /// rerun after an interruption finishes the job.
    ///
    /// `whileRunning` skips a merge that moves, removes, or keeps the
    /// account in use: its downloads and session are loaded, and a merge
    /// under them would be overwritten. The stored proof keeps the pair
    /// proven, so the next launch merges it here in `init`, before anything
    /// loads. Returns, for each dropped id, the survivor's.
    @discardableResult
    func mergeDuplicateServers(preferring preferredId: String? = nil, whileRunning: Bool = false) -> [String: String] {
        var survivors: [String: String] = [:]
        let saved = (try? accounts.accounts()) ?? []
        let accountInUse = whileRunning ? AccountScope.current?.localAccountId : nil
        for (dropped, survivor) in duplicateServerCandidates(preferring: preferredId)
        where ServerMerge.cachedProof(dropped.id, survivor.id, accounts: saved) == .proven
            && merge(dropped, into: survivor, deferringAccount: accountInUse) {
            survivors[dropped.id] = survivor.id
        }
        // Records an interrupted merge left behind.
        accounts.finishServerMergeCleanup()
        return survivors
    }

    /// Saved entries that report one `verifiedServerId`, each paired with
    /// the entry it would merge into.
    private func duplicateServerCandidates(preferring preferredId: String? = nil) -> [(ServerEntry, ServerEntry)] {
        let identified = entries.filter { $0.verifiedServerId != nil }
        return Dictionary(grouping: identified, by: { $0.verifiedServerId ?? "" }).values.flatMap { group in
            // Survivors come from the `https` entries when there are any.
            let secure = group.filter(Self.isHTTPS)
            let eligible = secure.isEmpty ? group : secure
            guard group.count > 1,
                  let survivor = eligible.first(where: { $0.id == preferredId })
                    ?? eligible.first(where: { $0.id == activeServerId })
                    ?? eligible.max(by: { $0.lastUsedAt < $1.lastUsedAt }) else { return [(ServerEntry, ServerEntry)]() }
            return group.filter { $0.id != survivor.id }.map { ($0, survivor) }
        }
    }

    /// Proofs that found no answer (offline, or no server user signed in at
    /// both addresses) in this foreground, keyed by the pair and the
    /// sessions on it, so they are not asked again until the next launch,
    /// foreground, or sign-in. Proofs with an answer are stored.
    @ObservationIgnored private var unansweredProofs: Set<String> = []
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?
    /// Launch and a return to the foreground can ask at once; one pass runs.
    @ObservationIgnored private var provingDuplicateServers = false

    /// Runs the login-session proof for candidate pairs that have no stored
    /// answer, after launch and on every return to the foreground, then
    /// merges the proven ones. Never blocks the caller.
    func scheduleDuplicateServerProof() {
        Task { @MainActor [weak self] in await self?.proveDuplicateServers() }
    }

    private func proveDuplicateServers() async {
        guard !provingDuplicateServers else { return }
        provingDuplicateServers = true
        defer { provingDuplicateServers = false }
        let saved = (try? accounts.accounts()) ?? []
        var proved = false
        for (dropped, survivor) in duplicateServerCandidates()
        where ServerMerge.cachedProof(dropped.id, survivor.id, accounts: saved) == nil {
            let sessions = saved.filter { $0.serverId == dropped.id || $0.serverId == survivor.id }
                .map { "\($0.localAccountId):\($0.epoch?.uuidString ?? "")" }.sorted()
            let attempt = ([ServerMerge.pairKey(dropped.id, survivor.id)] + sessions).joined(separator: ",")
            guard !unansweredProofs.contains(attempt) else { continue }
            if await ServerMerge.prove(dropped.id, survivor.id, accounts: accounts, http: httpClient) == nil {
                unansweredProofs.insert(attempt)
            } else {
                proved = true
            }
        }
        if proved { mergeDuplicateServersAfterLaunch() }
    }

    private func observeForegroundForDuplicateServerProof() {
        #if os(macOS)
        let name = NSApplication.didBecomeActiveNotification
        #else
        let name = UIApplication.willEnterForegroundNotification
        #endif
        foregroundObserver = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            self?.unansweredProofs.removeAll()
            self?.scheduleDuplicateServerProof()
        }
    }

    /// `mergeDuplicateServers` while the app runs: the active server's
    /// account and downloads may have changed under the token store and the
    /// download manager, so both load them again.
    @discardableResult
    private func mergeDuplicateServersAfterLaunch(preferring preferredId: String? = nil) -> [String: String] {
        let survivors = mergeDuplicateServers(preferring: preferredId, whileRunning: true)
        guard !survivors.isEmpty else { return survivors }
        let tokenStore = tokenStore
        let activeId = activeServerId ?? ""
        Task { @MainActor in
            // The active entry itself was dropped for the one just added.
            await tokenStore.switchActiveServer(serverId: activeId)
            await tokenStore.reloadAfterServerMerge()
            #if !os(tvOS)
            await DownloadManager.shared.activateScopeIfNeeded()
            #endif
            AccountDirectory.shared.reload()
        }
        return survivors
    }

    private static func isHTTPS(_ entry: ServerEntry) -> Bool {
        URL(string: entry.url)?.scheme?.lowercased() == "https"
    }

    private func merge(_ dropped: ServerEntry, into survivor: ServerEntry, deferringAccount accountInUse: String? = nil) -> Bool {
        // Never onto a cleartext address from an `https` one.
        guard !Self.isHTTPS(dropped) || Self.isHTTPS(survivor) else { return false }
        let plan: AccountServerMerge
        do {
            plan = try accounts.planServerMerge(dropping: dropped.id, into: survivor.id)
            if let accountInUse, plan.touches(accountInUse) {
                // Left for the next launch (`mergeDuplicateServers`).
                recordRegistryEvent(phase: "mergeServer", outcome: "deferred", reason: "accountInUse")
                return false
            }
            guard ServerMerge.moveLocalData(plan, from: dropped, to: survivor) else {
                // Some downloads are still under the dropped server; keep
                // both entries until a later launch moves them.
                recordRegistryEvent(phase: "mergeServer", outcome: "deferred", reason: "downloadsNotMoved")
                return false
            }
            try accounts.commitServerMerge(plan, origin: ServerRegistry.normalize(url: survivor.url))
        } catch {
            // Nothing is committed; the next launch or identity check retries.
            Self.logger.error("Merging a duplicate server failed: \(String(describing: error), privacy: .public)")
            recordRegistryEvent(phase: "mergeServer", outcome: "failed", reason: "accountsUnavailable")
            return false
        }
        let previousEntries = entries
        let previousActiveServerID = activeServerId
        entries.removeAll { $0.id == dropped.id }
        if let index = entries.firstIndex(where: { $0.id == survivor.id }) {
            entries[index].lastUsedAt = max(entries[index].lastUsedAt, dropped.lastUsedAt)
            if entries[index].fetchedName?.isEmpty != false { entries[index].fetchedName = dropped.fetchedName }
        }
        // An address just added, or an `https` one, replaces the active
        // entry. Its accounts and profile moved with it, so the profile
        // stays selected.
        if activeServerId == dropped.id {
            activeServerId = survivor.id
            defaults.set(survivor.url, forKey: SharedStorage.serverUrlKey)
            defaults.set(survivor.id, forKey: SharedStorage.activeServerIdKey)
        }
        guard persist() else {
            // The accounts already moved; the dropped entry shows empty until
            // the next launch removes it.
            entries = previousEntries
            if activeServerId != previousActiveServerID {
                activeServerId = previousActiveServerID
                mirrorActiveServer()
            }
            _ = persist()
            recordRegistryEvent(phase: "mergeServer", outcome: "failed", reason: "persistFailed")
            return false
        }
        ServerMerge.removeLeftovers(plan, from: dropped, stillSaved: entries)
        launchPreferences.clearRememberedProfile(forAccounts: plan.removed.map(\.account.localAccountId))
        recordRegistryEvent(phase: "mergeServer", outcome: "succeeded", reason: "sameDeployment")
        return true
    }

    // MARK: - Server switching

    /// Activate a server: write the URL/active-ID mirrors and clear the
    /// profile id, then publish `activeServerId` and retarget TokenStore.
    /// Mirrors are written first so views reacting to the change read
    /// consistent defaults.
    @discardableResult
    func switchTo(
        serverId: String,
        resolveDestinationProfile: Bool = false
    ) async -> Bool {
        guard entries.contains(where: { $0.id == serverId }) else {
            Self.logger.error("switchTo called with unknown server id")
            recordRegistryEvent(
                phase: "switchServer",
                outcome: "failed",
                reason: "unknownServer"
            )
            return false
        }
        guard let transitionLease = await httpClient.beginIdentityTransition() else {
            // No lease means another identity transition owns the client. The
            // tap appears to do nothing, with no error surfaced anywhere else.
            recordRegistryEvent(
                phase: "switchServer",
                outcome: "failed",
                reason: "transitionUnavailable"
            )
            return false
        }
        guard !Task.isCancelled else {
            await httpClient.endIdentityTransition(transitionLease)
            return false
        }
        await httpClient.cancelInFlightRequests()
        guard !Task.isCancelled else {
            await httpClient.endIdentityTransition(transitionLease)
            return false
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileWillChange()
        #endif
        let committed = await commitSwitchTo(serverId: serverId)
        guard committed else {
            #if os(iOS) || os(tvOS)
            DiagnosticsCoordinator.activeProfileDidChange()
            #endif
            await httpClient.endIdentityTransition(transitionLease)
            await MainActor.run { SessionConfiguration.shared.seed() }
            return false
        }
        if resolveDestinationProfile, AuthService.shared.isLoggedIn {
            _ = await AuthService.shared.resolveActiveProfileForSession(
                holding: transitionLease
            )
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileDidChange()
        #endif
        await httpClient.endIdentityTransition(transitionLease)
        await refreshFeaturesAfterServerSwitch()
        return true
    }

    /// Commit while the caller already holds HTTPClient's transition lease.
    /// Pairing uses this to publish its new tokens, defaults, and observable
    /// active server with no ungated A/B routing interval.
    @MainActor
    @discardableResult
    func commitSwitchTo(
        serverId: String,
        holding transitionLease: HTTPIdentityTransitionLease,
        installation: TokenStore.PairingInstallation,
        saving change: (entry: ServerEntry, previous: ServerEntry?)? = nil,
        clearCaches: @MainActor () async -> Void = { AuthService.shared.clearCachesForServerChange() }
    ) async -> Bool {
        guard change != nil || entries.contains(where: { $0.id == serverId }),
              await httpClient.isIdentityTransitionActive(transitionLease) else {
            Self.logger.error("gated switchTo called without its identity transition")
            recordRegistryEvent(
                phase: "switchServer",
                outcome: "failed",
                reason: "staleTransitionLease"
            )
            return false
        }
        // Pairing has already written the new credential slot under this
        // lease. Finish the registry/default commit even if cancellation
        // arrives now; aborting would publish a split A/B routing state.
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileWillChange()
        #endif
        await clearCaches()
        let committed = publishSwitch(serverId, installation: installation, saving: change)
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.activeProfileDidChange()
        #endif
        return committed
    }

    func refreshFeaturesAfterGatedServerSwitch() async {
        await refreshFeaturesAfterServerSwitch()
    }

    private func commitSwitchTo(serverId: String) async -> Bool {
        await AuthService.shared.clearCachesForServerChange()
        guard !Task.isCancelled, publishSwitch(serverId) else { return false }
        await tokenStore.switchActiveServer(serverId: serverId)
        return true
    }

    private func publishSwitch(
        _ serverId: String,
        installation: TokenStore.PairingInstallation? = nil,
        saving change: (entry: ServerEntry, previous: ServerEntry?)? = nil
    ) -> Bool {
        // An observer can be reading the active account while holding the
        // SwiftUI observation lock. Never access the observed registry under
        // the credential lock, including on a failed persistence attempt.
        let previousEntries = entries
        let previousActive = activeServerId
        // A removal, rename or another save during installation or cache clearing
        // supersedes this entry. Keep unrelated changes from the latest snapshot.
        if let change {
            guard change.entry.id == serverId, entry(matching: serverId) == change.previous else { return false }
        }
        let update = change.map { staging($0.entry) }
        var nextEntries = update?.entries ?? previousEntries
        guard let index = nextEntries.firstIndex(where: { $0.id == serverId }) else { return false }
        nextEntries[index].lastUsedAt = Date()
        let url = nextEntries[index].url
        guard persistenceOverride?(nextEntries, serverId) != false,
              entries == previousEntries, activeServerId == previousActive else { return false }

        func commit() -> Bool {
            let previousServerURL = defaults.string(forKey: SharedStorage.serverUrlKey)
            let previousMirroredServerID = defaults.string(forKey: SharedStorage.activeServerIdKey)
            let previousProfileID = defaults.string(forKey: SharedStorage.profileIdKey)
            if let installation {
                // A direct sign-in can supersede the pairing during the lease
                // check or cache clear. Confirm the exact owner at the write.
                let account = installation.result.account
                guard account.serverId == serverId, url == account.origin,
                      previousServerURL == account.origin, previousProfileID == nil,
                      accounts.selection() == AccountSelection(serverId: serverId, localAccountId: account.localAccountId),
                      let saved = try? accounts.account(account.localAccountId, onServer: serverId),
                      saved.credentials == account.credentials,
                      tokenStore.selectionRevision == installation.revision else { return false }
            } else {
                defaults.set(url, forKey: SharedStorage.serverUrlKey)
                defaults.removeObject(forKey: SharedStorage.profileIdKey)
            }
            defaults.set(serverId, forKey: SharedStorage.activeServerIdKey)
            guard writeRegistry(entries: nextEntries, activeServerId: serverId) else {
                _ = writeRegistry(entries: previousEntries, activeServerId: previousActive)
                if installation == nil {
                    defaults.set(previousServerURL, forKey: SharedStorage.serverUrlKey)
                    defaults.set(previousProfileID, forKey: SharedStorage.profileIdKey)
                }
                defaults.set(previousMirroredServerID, forKey: SharedStorage.activeServerIdKey)
                Self.logger.error("switchTo failed to persist the destination server")
                return false
            }
            return true
        }

        let committed = installation == nil ? commit() : AccountStore.withCredentialLock(commit)
        guard committed else { return false }
        // No suspension between durable commit and observation. The pairing
        // route is already selected in TokenStore and must not be replayed.
        if let update { registerDiagnosticsSensitiveHosts([update.entry]) }
        entries = nextEntries
        activeServerId = serverId
        if let update { finishSaving(nextEntries[index], isExistingEntry: update.existing) }
        return true
    }

    private func refreshFeaturesAfterServerSwitch() async {
        // Switching between already-added servers is a per-server boundary too:
        // drop the previous server's AI capability/quota probes after the URL,
        // profile, active id, and token slot have all been retargeted so any
        // foreground refresh observes one consistent server context.
        await MainActor.run {
            AICapabilities.shared.reset()
            CardDescriptionTranslation.shared.reset()
            ImageSizeCapability.shared.reset()
            WatchPartySession.shared.leave(forgetRecent: true)
            // The committed selection drives the shared configuration task.
            SessionConfiguration.shared.seed()
            #if os(iOS) || os(tvOS)
            // Watch Party entry points likewise need the destination's support.
            if WatchPartyEntry.isEnabled { Task { await WatchPartySession.shared.refreshCapabilities() } }
            #endif
        }
    }

    /// Forget the entry and its credentials. Removing the active server
    /// selects the most recently used remaining server, or clears setup.
    /// `onlyIf` is checked again under the identity transition, after the
    /// push wait, and the server stays when it no longer holds.
    @discardableResult
    func remove(
        serverId: String,
        resolveFallbackProfile: Bool = false,
        onlyIf stillRemovable: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        // Runs before the credentials are deleted: the retirement it queues
        // needs only the installation key and is retried after they are
        // gone, but an older server without the retirement endpoint can only
        // be turned off with them. A removal that then fails leaves the
        // server saved and signed in, so its pushes are turned back on.
        let turnsPushOff = entries.contains(where: { $0.id == serverId })
        if turnsPushOff {
            await unregisterPush(serverId)
        }
        // Withdrawal uses ordinary HTTP dispatch, which the identity lease
        // closes. Check eligibility here after the push wait, then again
        // under the lease in case it changed during withdrawal.
        let began = await DirectConnections.shared.signOut(registryServerID: serverId, localAccountID: nil) {
            self.entries.contains(where: { $0.id == serverId }) && stillRemovable?() != false
        }
        guard began else {
            if turnsPushOff { await restorePush(serverId) }
            return false
        }
        defer { DirectConnections.signOutEnded(registryServerID: serverId, localAccountID: nil) }
        let removed = await removeEntry(serverId: serverId, resolveFallbackProfile: resolveFallbackProfile,
                                        onlyIf: stillRemovable)
        if !removed {
            if activeServerId == serverId {
                await MainActor.run { SessionConfiguration.shared.seed() }
            }
            if turnsPushOff { await restorePush(serverId) }
        }
        return removed
    }

    private func removeEntry(serverId: String, resolveFallbackProfile: Bool,
                             onlyIf stillRemovable: (@MainActor () -> Bool)?) async -> Bool {
        guard let transitionLease = await httpClient.beginIdentityTransition() else {
            recordRegistryEvent(
                phase: "removeServer",
                outcome: "failed",
                reason: "transitionUnavailable"
            )
            return false
        }
        guard !Task.isCancelled else {
            await httpClient.endIdentityTransition(transitionLease)
            recordRegistryEvent(
                phase: "removeServer",
                outcome: "cancelled",
                reason: "taskCancelled"
            )
            return false
        }
        guard entries.contains(where: { $0.id == serverId }) else {
            await httpClient.endIdentityTransition(transitionLease)
            recordRegistryEvent(
                phase: "removeServer",
                outcome: "failed",
                reason: "unknownServer"
            )
            return false
        }
        if let stillRemovable, !(await stillRemovable()) {
            await httpClient.endIdentityTransition(transitionLease)
            return false
        }
        let removesActiveServer = activeServerId == serverId
        #if os(iOS) || os(tvOS)
        if removesActiveServer {
            // Close the synchronous capture gate before any await or before
            // publishing a fallback server/profile combination.
            DiagnosticsCoordinator.activeProfileWillChange()
        }
        guard await DiagnosticsCoordinator.shared.purgeDiagnosticsForServerRegistryID(serverId) else {
            if removesActiveServer {
                DiagnosticsCoordinator.activeProfileDidChange()
            }
            await httpClient.endIdentityTransition(transitionLease)
            Self.logger.error("removeServer failed to purge local diagnostics")
            return false
        }
        #endif
        guard !Task.isCancelled else {
            #if os(iOS) || os(tvOS)
            if removesActiveServer {
                DiagnosticsCoordinator.activeProfileDidChange()
            }
            #endif
            await httpClient.endIdentityTransition(transitionLease)
            // Diagnostics for this server were already purged above but the
            // entry survives, so the reason names the abandonment point and the
            // resulting half-cleaned state stays recognizable in a report. Only
            // reachable when the gate was never closed; the active-server
            // cancellation is an OSLog line because nothing would append.
            if removesActiveServer {
                Self.logger.error("removeServer cancelled after the diagnostics purge")
            } else {
                recordRegistryEvent(
                    phase: "removeServer",
                    outcome: "cancelled",
                    reason: "taskCancelledAfterPurge"
                )
            }
            return false
        }
        if removesActiveServer {
            // Stop old-server responses and clear every process-wide cache
            // before publishing the fallback ID to observing views.
            await httpClient.cancelInFlightRequests()
            await AuthService.shared.clearCachesForServerChange()
            guard !Task.isCancelled else {
                #if os(iOS) || os(tvOS)
                DiagnosticsCoordinator.activeProfileDidChange()
                #endif
                await httpClient.endIdentityTransition(transitionLease)
                // Inside the active-server branch, so the gate is always
                // closed here. OSLog only.
                Self.logger.error("removeServer cancelled after clearing caches")
                return false
            }
        }

        let previousEntries = entries
        let previousActiveServerID = activeServerId
        let previousServerURL = defaults.string(forKey: SharedStorage.serverUrlKey)
        let previousMirroredServerID = defaults.string(forKey: SharedStorage.activeServerIdKey)
        let previousProfileID = defaults.string(forKey: SharedStorage.profileIdKey)

        entries.removeAll(where: { $0.id == serverId })
        if removesActiveServer {
            let fallback = entries.max { $0.lastUsedAt < $1.lastUsedAt }
            if let fallback {
                defaults.set(fallback.url, forKey: SharedStorage.serverUrlKey)
                defaults.set(fallback.id, forKey: SharedStorage.activeServerIdKey)
                defaults.removeObject(forKey: SharedStorage.profileIdKey)
            } else {
                defaults.removeObject(forKey: SharedStorage.serverUrlKey)
                defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
                defaults.removeObject(forKey: SharedStorage.profileIdKey)
            }
            activeServerId = fallback?.id
        }
        // Two durable writes happen here: the registry without this entry,
        // then the removal of its accounts. Neither may stay
        // committed when the other fails. The registry goes first because
        // its rollback is a plain re-persist of the previous entries; when
        // that removal then fails, that same rollback restores the entry so
        // the server is neither half-removed nor silently signed out.
        func rollBackRemoval(reason: String) async {
            entries = previousEntries
            activeServerId = previousActiveServerID
            // The rollback is itself a durable write. When it fails after the
            // registry removal was already persisted, the in-memory entry is
            // restored for this process but the next launch will not have
            // it, while the session record (which is what failed to tombstone
            // on the other branch) survives. That is reported distinctly so
            // it is never mistaken for a clean refusal; the record itself is
            // unreachable until the same server is added again, at which
            // point the new sign-in replaces it.
            let rolledBack = persist()
            let reason = rolledBack ? reason : "\(reason)+rollbackPersistFailed"
            defaults.set(previousServerURL, forKey: SharedStorage.serverUrlKey)
            defaults.set(previousMirroredServerID, forKey: SharedStorage.activeServerIdKey)
            defaults.set(previousProfileID, forKey: SharedStorage.profileIdKey)
            #if os(iOS) || os(tvOS)
            if removesActiveServer {
                DiagnosticsCoordinator.activeProfileDidChange()
            }
            #endif
            await httpClient.endIdentityTransition(transitionLease)
            // A rolled-back persist restores the outgoing server, so on the
            // active branch this is the same unrecordable position `switchTo`
            // is in: the gate closed above and the rollback does not reopen it.
            if removesActiveServer {
                Self.logger.error("removeServer rolled back: \(reason, privacy: .public)")
            } else {
                recordRegistryEvent(phase: "removeServer", outcome: "failed", reason: reason)
            }
        }
        guard persist() else {
            await rollBackRemoval(reason: "persistFailed")
            return false
        }
        // Accounts that cannot be removed would outlive the entry and
        // restore the session when the same server is added again, so the
        // entry comes back instead. Process-local credentials for the server
        // are already cleared and its runtime is blocked; the accounts
        // themselves are intact, which is the state the restored entry describes.
        guard let removedAccounts = await tokenStore.removeAccounts(onServer: serverId) else {
            await rollBackRemoval(reason: "sessionInvalidationFailed")
            return false
        }

        // Only a non-active removal can be breadcrumbed; active-server outcomes
        // fall inside the closed diagnostics gate (see `commitSwitchTo`).
        if !removesActiveServer {
            recordRegistryEvent(
                phase: "removeServer",
                outcome: "succeeded",
                reason: "otherServer"
            )
        }
        if removesActiveServer {
            await tokenStore.switchActiveServer(serverId: activeServerId ?? "")
        }
        launchPreferences.clearRememberedProfile(forAccounts: removedAccounts)
        // Branding is cached by address; another saved entry for the same
        // address still uses it.
        if let removedURL = previousEntries.first(where: { $0.id == serverId })?.url,
           !entries.contains(where: { Self.normalize(url: $0.url) == Self.normalize(url: removedURL) }) {
            ServerBrandingCache.remove(for: removedURL)
        }
        if removesActiveServer,
           resolveFallbackProfile,
           AuthService.shared.isLoggedIn {
            _ = await AuthService.shared.resolveActiveProfileForSession(
                holding: transitionLease
            )
        }
        #if os(iOS) || os(tvOS)
        if removesActiveServer {
            // Keep diagnostics closed until the fallback identity is fully
            // restored or deliberately left at Who's Watching.
            DiagnosticsCoordinator.activeProfileDidChange()
        }
        #endif
        await httpClient.endIdentityTransition(transitionLease)
        if removesActiveServer {
            // The fallback server may already be signed in, with no
            // auth-state change to trigger the usual probes.
            await refreshFeaturesAfterServerSwitch()
        }
        return true
    }

    // MARK: - ID derivation

    /// Registry key for a URL. The exact normalized spelling is deliberately
    /// preserved because this value already scopes credentials and local data.
    /// User-facing server comparisons must use ``serverIdsMatch(_:_:)`` so
    /// harmless URL spelling differences do not split one server in two.
    static func serverId(for url: String) -> String {
        let normalized = normalize(url: url)
        let data = Data(normalized.utf8)
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func normalize(url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Reverses the legacy URL-derived registry key. This is intentionally
    /// narrow: the decoded value must be a plausible HTTP(S) server URL and
    /// must round-trip to the exact supplied ID. Unknown future ID formats are
    /// therefore never mistaken for a URL.
    static func url(forServerId serverId: String) -> String? {
        guard !serverId.isEmpty else { return nil }
        var base64 = serverId
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = base64.count % 4
        if padding != 0 {
            base64.append(String(repeating: "=", count: 4 - padding))
        }
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        let normalized = normalize(url: decoded)
        guard canonicalComparisonURL(for: normalized) != nil,
              self.serverId(for: normalized) == serverId else {
            return nil
        }
        return normalized
    }

    /// Compares local registry IDs as server origins without changing either
    /// device's persisted key. URL schemes and hosts are case-insensitive and
    /// default ports are equivalent; credentials, paths, queries, and
    /// fragments retain their ordinary case-sensitive semantics.
    static func serverIdsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs, !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        guard let lhsURL = url(forServerId: lhs),
              let rhsURL = url(forServerId: rhs),
              let lhsCanonical = canonicalComparisonURL(for: lhsURL),
              let rhsCanonical = canonicalComparisonURL(for: rhsURL) else {
            return false
        }
        return lhsCanonical == rhsCanonical
    }

    /// Whether two servers are one deployment. Registry IDs still match by
    /// origin; additionally, two verified deployment identities that are equal
    /// recognise one server across different addresses (public URL, LAN, or a
    /// network plugin origin). Used for visibility and grouping only: it never
    /// merges credentials and never authorizes a handoff by itself.
    static func serversMatch(
        serverId lhsId: String?, verifiedServerId lhsIdentity: String?,
        serverId rhsId: String?, verifiedServerId rhsIdentity: String?
    ) -> Bool {
        if serverIdsMatch(lhsId, rhsId) { return true }
        guard let lhs = ServerIdentity.usable(lhsIdentity),
              let rhs = ServerIdentity.usable(rhsIdentity) else { return false }
        return lhs == rhs
    }

    private static func canonicalComparisonURL(for url: String) -> String? {
        guard var components = URLComponents(string: normalize(url: url)),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        components.scheme = scheme
        components.host = host
        if (scheme == "http" && components.port == 80)
            || (scheme == "https" && components.port == 443) {
            components.port = nil
        }
        return components.string
    }

    // MARK: - Persistence

    private func load() {
        #if os(tvOS)
        let sharedKeychain = keychain.withAudience(.userIndependent)
        if let encoded = sharedKeychain.get(Self.sharedTVRegistryAccount),
           let data = encoded.data(using: .utf8),
           let state = try? JSONDecoder().decode(SharedRegistryState.self, from: data) {
            entries = state.entries
            activeServerId = defaults.string(forKey: SharedStorage.activeServerIdKey)
        } else if let data = defaults.data(forKey: Self.defaultsKey),
                  let legacy = try? JSONDecoder().decode(RegistryState.self, from: data) {
            entries = legacy.entries
            activeServerId = legacy.activeServerId
            persist()
        } else {
            // Nothing loaded. Only a list that is truly absent is complete.
            let stored = Result { try sharedKeychain.getChecked(Self.sharedTVRegistryAccount) }
            if case .success(nil) = stored, defaults.data(forKey: Self.defaultsKey) == nil {
                serverListIsComplete = true
            } else {
                serverListIsComplete = false
            }
        }
        // Another Apple TV user's active server may have been merged into
        // another while they were away (`mergeDuplicateServers`).
        if let id = activeServerId, !entries.contains(where: { $0.id == id }),
           let survivor = MergedServerIds.survivor(of: id), entries.contains(where: { $0.id == survivor }) {
            activeServerId = survivor
        }
        if activeServerId == nil || !entries.contains(where: { $0.id == activeServerId }) {
            // A launch that couldn't read the list cleared the active server
            // below. This person's selected account still names it; the last
            // one used may be another Apple TV user's.
            activeServerId = selectedAccountServerId()
                ?? entries.sorted { $0.lastUsedAt > $1.lastUsedAt }.first?.id
        }
        registerDiagnosticsSensitiveHosts(entries)
        mirrorActiveServer()
        #else
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return }
        do {
            let state = try JSONDecoder().decode(RegistryState.self, from: data)
            self.entries = state.entries
            self.activeServerId = state.activeServerId
            registerDiagnosticsSensitiveHosts(state.entries)
        } catch {
            Self.logger.error("Registry decode failed: \(error.localizedDescription, privacy: .public). Starting empty.")
            serverListIsComplete = false
            return
        }
        // Seed the shared App Group suite on first launch after upgrade.
        // `SharedDefaults.data(forKey:)` falls back to `.standard`, so the
        // registry loads fine on the first run, but the Top Shelf extension
        // only sees the suite. Re-persist to mirror the state forward; `init`
        // rewrites the active-server mirrors (`repairActiveServerMirror`).
        if defaults.suite.data(forKey: Self.defaultsKey) == nil {
            persist()
        }
        #endif
    }

    #if os(tvOS)
    /// The saved server of this person's selected account. Nil once somebody
    /// signed that account out: the server alone could open another person's
    /// account there. An account that can't be read isn't known to be gone, so
    /// it still counts.
    private func selectedAccountServerId() -> String? {
        guard let selected = accounts.selection(),
              entries.contains(where: { $0.id == selected.serverId }) else { return nil }
        do {
            // `selection` leaves a merged account's old ID when its own lookup
            // can't be read; here a failed read throws.
            let kept = try accounts.loadIndex()?.mergedAccountIds?[selected.localAccountId]
            return try accounts.account(kept ?? selected.localAccountId, onServer: selected.serverId)?.serverId
        } catch {
            return selected.serverId
        }
    }
    #endif

    /// Registry transition line.
    ///
    /// Nothing this type owns is loggable: an entry is a URL, a display name,
    /// and an id that is just base64 of the URL, so `serverId` is a hostname
    /// in disguise. `registerDiagnosticsSensitiveHosts` makes the redactor
    /// hash hostnames that slip through elsewhere, but that is a backstop, not
    /// a licence — these lines carry only the transition and its outcome.
    private func recordRegistryEvent(phase: String, outcome: String, reason: String) {
        #if os(iOS) || os(tvOS)
        // Skipped for the duplicate merge `init` runs; see `initialized`.
        guard initialized else { return }
        DiagTrace.breadcrumb(
            .essential,
            category: .lifecycle,
            tag: "Servers",
            message: "server registry changed",
            attrs: [
                "phase": .string(phase),
                "outcome": .string(outcome),
                "reason": .string(reason),
            ]
        )
        #endif
    }

    /// Diagnostics log lines replace known server hostnames with hashed
    /// tokens; every remembered server's host is sensitive, not just the
    /// active one.
    private func registerDiagnosticsSensitiveHosts(_ entries: [ServerEntry]) {
        #if os(iOS) || os(tvOS)
        for entry in entries {
            if let host = URL(string: entry.url)?.host {
                DiagLog.registerSensitiveHost(host)
            }
        }
        #endif
    }

    @discardableResult
    private func persist() -> Bool {
        if let persistenceOverride, !persistenceOverride(entries, activeServerId) {
            return false
        }
        return writeRegistry(entries: entries, activeServerId: activeServerId)
    }

    private func writeRegistry(entries: [ServerEntry], activeServerId: String?) -> Bool {
        #if os(tvOS)
        do {
            let data = try JSONEncoder().encode(SharedRegistryState(entries: entries))
            guard let encoded = String(data: data, encoding: .utf8) else { return false }
            let sharedKeychain = keychain.withAudience(.userIndependent)
            guard sharedKeychain.set(encoded, for: Self.sharedTVRegistryAccount),
                  sharedKeychain.get(Self.sharedTVRegistryAccount) == encoded else { return false }
            defaults.removeObject(forKey: Self.defaultsKey)
            if let activeServerId {
                defaults.set(activeServerId, forKey: SharedStorage.activeServerIdKey)
                guard defaults.string(forKey: SharedStorage.activeServerIdKey) == activeServerId else {
                    return false
                }
            } else {
                defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
                guard defaults.string(forKey: SharedStorage.activeServerIdKey) == nil else {
                    return false
                }
            }
            return true
        } catch {
            Self.logger.error("Registry encode failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        #else
        let state = RegistryState(activeServerId: activeServerId, entries: entries)
        do {
            let data = try JSONEncoder().encode(state)
            defaults.set(data, forKey: Self.defaultsKey)
            return defaults.data(forKey: Self.defaultsKey) == data
        } catch {
            Self.logger.error("Registry encode failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        #endif
    }

    private func mirrorActiveServer() {
        guard let active = activeServer else {
            defaults.removeObject(forKey: SharedStorage.serverUrlKey)
            defaults.removeObject(forKey: SharedStorage.activeServerIdKey)
            return
        }
        defaults.set(active.url, forKey: SharedStorage.serverUrlKey)
        defaults.set(active.id, forKey: SharedStorage.activeServerIdKey)
    }

    #if !os(tvOS)
    /// Rewrites the active-server mirrors from the saved registry at launch.
    /// iOS and macOS keep the active server in the registry record and wrote
    /// the mirrors only on a switch, a merge, or a removal. An install that
    /// chose its server before the ID mirror existed had none, so
    /// `AccountScope.current` stayed nil while requests worked; a switch
    /// stopped before the registry saved left both mirrors on the other
    /// server. Writes both domains of `SharedDefaults`, since extensions read
    /// only the App Group suite.
    ///
    /// The URL and ID always move together, to the registry's server. On iOS
    /// and macOS `TokenStore` mirrors the extension's credentials only after
    /// a switch saves the registry, so they belong to that server too, and
    /// the notification extension never pairs one server's URL with another
    /// server's credentials. (The pairing receiver, which sets the URL before
    /// the registry commits, runs only on tvOS.) Leaves the mirrors alone
    /// without an active entry, which a failed legacy migration retries from
    /// `serverUrlKey`.
    private func repairActiveServerMirror() {
        guard let active = activeServer else { return }
        defaults.set(active.url, forKey: SharedStorage.serverUrlKey)
        defaults.set(active.id, forKey: SharedStorage.activeServerIdKey)
    }
    #endif

    /// Move the old registry-owned profile ID into the current user's launch
    /// store. The legacy field remains encoded until the destination mapping
    /// and account epoch can be read back, making interruption retry-safe.
    private func migrateLegacyProfileMappingsIfNeeded() {
        let accountKeychain = keychain.withAudience(.userIndependent)
        let profileKeychain = keychain.withAudience(.currentUser)
        for index in entries.indices {
            guard let profileID = entries[index].legacyProfileId,
                  !profileID.isEmpty else { continue }
            let serverID = entries[index].id
            let accessKey = SharedStorage.accessTokenAccount(for: serverID)
            let epochKey = SharedStorage.accountEpochAccount(for: serverID)

            guard accountKeychain.get(accessKey) != nil else {
                // A signed-out legacy entry has no account to which the old
                // profile could safely be bound.
                let legacyProfileID = entries[index].legacyProfileId
                entries[index].legacyProfileId = nil
                if !persist() {
                    entries[index].legacyProfileId = legacyProfileID
                }
                continue
            }

            let accountEpoch: String
            if let existing = accountKeychain.get(epochKey), !existing.isEmpty {
                accountEpoch = existing
            } else {
                let generated = UUID().uuidString
                guard accountKeychain.set(generated, for: epochKey),
                      accountKeychain.get(epochKey) == generated else {
                    continue
                }
                accountEpoch = generated
            }

            guard launchPreferences.migrateLegacyProfile(
                profileID: profileID,
                requiresPIN: profileKeychain.get(
                    SharedStorage.profileTokenAccount(for: serverID)
                ) != nil,
                accountEpoch: accountEpoch,
                for: serverID
            ) else {
                continue
            }
            entries[index].legacyProfileId = nil
            if !persist() {
                entries[index].legacyProfileId = profileID
            }
        }
    }

    /// Moves per-server sessions into accounts (`AccountMigration`), then this
    /// device user's proofs and remembered profiles onto those accounts.
    /// Runs after the two registry migrations above, which still write the
    /// per-server slots it reads.
    private func migrateAccountsIfNeeded() {
        let migration = AccountMigration(keychain: keychain, accounts: accounts)
        migration.runIfNeeded(servers: entries.map { ($0.id, $0.url) }, serverListIsComplete: serverListIsComplete)
        migration.adoptCurrentUserState(launchPreferences: launchPreferences, defaults: defaults)
    }

    // MARK: - Migration from the continuum → silo rename

    /// Moves the registry's UserDefaults keys to their post-rename names.
    /// The legacy key is removed only once the current one reads back, and a
    /// current value always wins over a legacy one.
    static func adoptLegacyDefaultsKeys(_ defaults: SharedDefaults) {
        if !defaults.containsObject(forKey: defaultsKey), let data = defaults.data(forKey: legacyDefaultsKey) {
            defaults.set(data, forKey: defaultsKey)
        }
        if defaults.data(forKey: defaultsKey) != nil {
            defaults.removeObject(forKey: legacyDefaultsKey)
        }
        if !defaults.containsObject(forKey: migratedKey), defaults.containsObject(forKey: legacyMigratedKey) {
            defaults.set(defaults.bool(forKey: legacyMigratedKey), forKey: migratedKey)
        }
        if defaults.containsObject(forKey: migratedKey) {
            defaults.removeObject(forKey: legacyMigratedKey)
        }
    }

    // MARK: - Migration from legacy single-server state

    /// One-shot migration at first launch after upgrading to multi-server.
    /// Reads the legacy `serverUrl` UserDefaults key and the three
    /// fixed-name Keychain entries (`com.continuum.app.{access,refresh,
    /// profile}Token`), creates a ServerEntry for them, re-keys the
    /// Keychain entries under the new per-server scheme, and deletes the
    /// legacy Keychain accounts. Legacy UserDefaults keys
    /// (`serverUrl`, `profileId`) are intentionally left in place — they
    /// act as the active-server mirror read by sync callers.
    private func migrateLegacyIfNeeded() {
        guard !defaults.bool(forKey: Self.migratedKey) else { return }
        guard entries.isEmpty else {
            defaults.set(true, forKey: Self.migratedKey)
            return
        }

        guard let raw = defaults.string(forKey: SharedStorage.serverUrlKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            defaults.set(true, forKey: Self.migratedKey)
            return
        }

        let normalized = Self.normalize(url: raw)
        let id = Self.serverId(for: normalized)

        let legacyToNew: [(legacy: String, new: String, audience: KeychainAudience)] = [
            ("com.continuum.app.accessToken", SharedStorage.accessTokenAccount(for: id), .userIndependent),
            ("com.continuum.app.refreshToken", SharedStorage.refreshTokenAccount(for: id), .userIndependent),
            ("com.continuum.app.profileToken", SharedStorage.profileTokenAccount(for: id), .currentUser),
        ]
        var copiedLegacyAccounts: [String] = []
        for (legacy, new, audience) in legacyToNew {
            if let v = keychain.get(legacy) {
                let destination = keychain.withAudience(audience)
                guard destination.set(v, for: new), destination.get(new) == v else { return }
                copiedLegacyAccounts.append(legacy)
            }
        }

        var entry = ServerEntry(
            id: id,
            url: normalized,
            fetchedName: nil,
            lastUsedAt: Date()
        )
        entry.legacyProfileId = defaults.string(forKey: SharedStorage.profileIdKey)
        self.entries = [entry]
        self.activeServerId = id
        // load() registers persisted entries for redaction, but migration
        // installs this entry directly and returns before that path. Register
        // it here so the legacy host is hashed in diagnostics logs on the very
        // first post-upgrade launch.
        registerDiagnosticsSensitiveHosts([entry])
        if normalized != raw {
            defaults.set(normalized, forKey: SharedStorage.serverUrlKey)
        }
        guard persist() else {
            self.entries = []
            self.activeServerId = nil
            return
        }
        for legacy in copiedLegacyAccounts {
            guard keychain.delete(legacy) else { return }
        }
        defaults.set(true, forKey: Self.migratedKey)
        // The id is the server's hostname in disguise, so it is never logged.
        Self.logger.info("Migrated legacy single-server state to the registry")
    }
}
