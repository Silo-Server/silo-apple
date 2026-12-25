import Foundation
import OSLog
import Security

/// Cross-process storage used by the main app and the Top Shelf extension.
///
/// The Top Shelf extension runs in its own sandbox, so tokens and server
/// coordinates must be reachable from both sides:
/// - `UserDefaults(suiteName:)` backed by an App Group for preferences.
/// - Keychain items tagged with a shared `kSecAttrAccessGroup` for tokens.
///
/// The "topshelf" keychain accounts hold a mirrored copy of the *active*
/// server's access token + profile token under stable, server-independent
/// keys. The extension doesn't know the active server's ID, so it reads
/// these fixed-name slots instead of reconstructing the registry scheme.
enum SharedStorage {
    /// Must match the `com.apple.security.application-groups` entitlement
    /// on both the main app and the extension.
    static let appGroup = "group.org.siloserver.silo"

    /// Must match the `keychain-access-groups` entitlement on both sides.
    /// Resolved from a build-expanded Info.plist value so personal-team
    /// and paid-team builds can both read the same group they were signed for.
    static let keychainAccessGroup = RuntimeConfiguration.sharedKeychainAccessGroup

    /// Shared Keychain service name. Same on both sides.
    static let keychainService = "org.siloserver.silo"

    /// Every Keychain account the apps own starts with this prefix.
    static let keychainAccountPrefix = "org.siloserver.silo."

    /// Builds before the continuum → silo rename stored every item under
    /// this service, with `com.continuum.` where accounts now use
    /// `keychainAccountPrefix`. `SharedKeychain`
    /// moves an item to its current name the first time it is read, so
    /// whichever process runs first after an update (app or extension)
    /// migrates it.
    static let legacyKeychainService = "com.continuum.app"
    static let legacyKeychainAccountPrefix = "com.continuum."

    /// The account that held `account` under the legacy service.
    static func legacyKeychainAccount(for account: String) -> String {
        if account.hasPrefix(keychainAccountPrefix) {
            return legacyKeychainAccountPrefix + account.dropFirst(keychainAccountPrefix.count)
        }
        // Unprefixed names (`watchParty.recent.v1`) and names read as-is from
        // before the rename (the single-server tokens `ServerRegistry`
        // migrates) keep their account under the legacy service.
        return account
    }

    /// Stable account names for the mirrored active-server tokens.
    static let mirroredAccessTokenAccount = keychainAccountPrefix + "topshelf.accessToken"
    static let mirroredProfileTokenAccount = keychainAccountPrefix + "topshelf.profileToken"

    /// Every `ApplePushDisplayTarget`, as one JSON array: the servers and
    /// profiles this device is registered with for pushes, each with the
    /// long-lived display token its server minted. Written by the app, read
    /// by the Notification Service extension.
    static let applePushDisplayTargetsAccount = keychainAccountPrefix + "push.displayTargets.v1"
    /// The one display token builds before display targets kept, for the
    /// active server only, with its expiry and issuing registry id in App
    /// Group defaults. The app moves it into a target at launch; until then
    /// the extension still reads it for pushes that name no target.
    static let applePushDisplayTokenAccount = keychainAccountPrefix + "push.displayToken"
    static let applePushDisplayTokenExpiresAtKey = "applePush.displayTokenExpiresAt"
    static let applePushDisplayTokenServerIdKey = "applePush.displayTokenServerId"

    /// The saved-account index and its backup copy (`AccountIndex`), in the
    /// user-independent keychain.
    static let accountIndexAccount = keychainAccountPrefix + "accounts.v1"
    static let accountIndexBackupAccount = keychainAccountPrefix + "accounts.v1.backup"

    /// One saved account (`Account`), in the user-independent keychain.
    static func accountRecordAccount(serverID: String, localAccountID: String) -> String {
        keychainAccountPrefix + "signIn.v1.\(serverID).\(localAccountID)"
    }

    /// The current device user's profile verification proof for one account.
    static func accountProfileTokenAccount(serverID: String, localAccountID: String) -> String {
        keychainAccountPrefix + "signIn.v1.\(serverID).\(localAccountID).profileToken"
    }

    // Per-server credential slots from before accounts. Only
    // `AccountMigration` reads them.
    static func accessTokenAccount(for serverID: String) -> String {
        keychainAccountPrefix + "\(serverID).accessToken"
    }

    static func refreshTokenAccount(for serverID: String) -> String {
        keychainAccountPrefix + "\(serverID).refreshToken"
    }

    static func profileTokenAccount(for serverID: String) -> String {
        keychainAccountPrefix + "\(serverID).profileToken"
    }

    static func accountEpochAccount(for serverID: String) -> String {
        keychainAccountPrefix + "\(serverID).accountEpoch"
    }

    /// UserDefaults keys shared between the app and the Top Shelf
    /// extension. Centralised here so the extension, `AuthService`,
    /// `TokenStore`, and `ServerRegistry` can't drift.
    static let serverUrlKey = "serverUrl"
    static let activeServerIdKey = "activeServerId"
    static let profileIdKey = "profileId"
    /// The selected account (`AccountSelection`). On tvOS, like the two keys
    /// above, it belongs to the current Apple TV user.
    static let activeAccountKey = "activeAccount.v1"
    /// Set once this device user's profile proofs and remembered profiles
    /// from before accounts have moved onto accounts (`AccountMigration`).
    static let accountUserStateAdoptedKey = "accountUserStateAdopted.v1"
    static let profileLaunchStateKey = "profileLaunchState.v1"

    /// Breadcrumb keys the Top Shelf extension writes after each run.
    /// The main app prints these on launch so device builds without a log
    /// stream attached to the extension process can still see what
    /// happened the last time tvOS invoked us.
    static let topShelfLastStatusKey = "topShelf.lastStatus"
    static let topShelfLastRunAtKey = "topShelf.lastRunAt"

    /// UserDefaults instance backed by the App Group suite. Callers that
    /// need per-process fallback behaviour should use `SharedDefaults`
    /// instead of touching this directly.
    static var suite: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }
}

enum SideloadKeychainFallbackPolicy {
    private static let canonicalAccessGroup = "org.siloserver.silo.shared"

    static func isEnabled(buildChannel: String, isPreIOS26: Bool) -> Bool {
        buildChannel == "sideload" && isPreIOS26
    }

    static func resolvedAccessGroup(
        from configuredValue: String,
        allowsUnprefixedSideloadGroup: Bool
    ) -> String? {
        if configuredValue.hasSuffix(".\(canonicalAccessGroup)") {
            return configuredValue
        }
        if allowsUnprefixedSideloadGroup,
           configuredValue == canonicalAccessGroup {
            return configuredValue
        }
        return nil
    }

    static func teamPrefix(from resolvedAccessGroup: String) -> String? {
        let sharedGroupSuffix = ".\(canonicalAccessGroup)"
        guard resolvedAccessGroup.hasSuffix(sharedGroupSuffix) else { return nil }
        return String(resolvedAccessGroup.dropLast(sharedGroupSuffix.count)) + "."
    }
}

private enum RuntimeConfiguration {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "RuntimeConfiguration"
    )

    /// Third-party re-signers commonly cannot preserve Silo's shared
    /// Keychain entitlement. On legacy iOS, keep core authentication usable
    /// by allowing the explicitly stamped sideload build to use the app's
    /// implicit Keychain group when Security reports that exact mismatch.
    /// Release/dev builds, iOS 26+, tvOS, and macOS retain the shared-only
    /// behavior.
    static let allowsAppLocalKeychainFallback: Bool = {
        #if os(iOS) && !DEBUG
        let rawChannel = Bundle.main.object(forInfoDictionaryKey: "SiloBuildChannel") as? String
        let buildChannel = rawChannel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isPreIOS26: Bool
        if #available(iOS 26.0, *) {
            isPreIOS26 = false
        } else {
            isPreIOS26 = true
        }
        return SideloadKeychainFallbackPolicy.isEnabled(
            buildChannel: buildChannel,
            isPreIOS26: isPreIOS26
        )
        #else
        return false
        #endif
    }()

    static let sharedKeychainAccessGroup: String? = {
        guard let group = Bundle.main.object(
            forInfoDictionaryKey: "SiloKeychainAccessGroup"
        ) as? String else {
            logger.error("Missing SiloKeychainAccessGroup Info.plist value; shared auth tokens may not persist.")
            return nil
        }
        if let resolved = SideloadKeychainFallbackPolicy.resolvedAccessGroup(
            from: group,
            allowsUnprefixedSideloadGroup: allowsAppLocalKeychainFallback
        ) {
            return resolved
        }
        logger.error("Unexpected SiloKeychainAccessGroup value: \(group, privacy: .public)")
        return nil
    }()

    static let usesUserIndependentKeychain: Bool = {
        if let value = Bundle.main.object(
            forInfoDictionaryKey: "SiloUsesUserIndependentKeychain"
        ) as? Bool {
            return value
        }
        guard let value = Bundle.main.object(
            forInfoDictionaryKey: "SiloUsesUserIndependentKeychain"
        ) as? String else {
            return false
        }
        return ["1", "true", "yes"].contains(value.lowercased())
    }()

    static let legacyTeamPrefix: String? = {
        if let group = sharedKeychainAccessGroup,
           let prefix = SideloadKeychainFallbackPolicy.teamPrefix(from: group) {
            return prefix
        }
        logger.error("Could not derive team prefix from SiloKeychainAccessGroup; legacy keychain migration will only try the default access group.")
        return nil
    }()
}

/// App Group `UserDefaults`, which the Top Shelf extension reads too.
/// Writes are mirrored to `UserDefaults.standard` and reads fall back to it,
/// so installs from before the App Group keep their values.
struct SharedDefaults: @unchecked Sendable {
    static let shared = SharedDefaults()

    let suite: UserDefaults
    private let standard: UserDefaults

    init(suite: UserDefaults = SharedStorage.suite, standard: UserDefaults = .standard) {
        self.suite = suite
        self.standard = standard
    }

    func string(forKey key: String) -> String? {
        suite.string(forKey: key) ?? standard.string(forKey: key)
    }

    func data(forKey key: String) -> Data? {
        suite.data(forKey: key) ?? standard.data(forKey: key)
    }

    func bool(forKey key: String) -> Bool {
        if suite.object(forKey: key) != nil { return suite.bool(forKey: key) }
        return standard.bool(forKey: key)
    }

    func containsObject(forKey key: String) -> Bool {
        suite.object(forKey: key) != nil || standard.object(forKey: key) != nil
    }

    func object(forKey key: String) -> Any? {
        suite.object(forKey: key) ?? standard.object(forKey: key)
    }

    /// Any property-list value, for code that moves values whose type it
    /// doesn't know.
    func setObject(_ value: Any, forKey key: String) {
        suite.set(value, forKey: key)
        standard.set(value, forKey: key)
    }

    /// Every key either domain holds (the standard domain includes global
    /// and registered keys).
    var allKeys: Set<String> {
        Set(suite.dictionaryRepresentation().keys).union(standard.dictionaryRepresentation().keys)
    }

    func set(_ value: String?, forKey key: String) {
        if let value {
            suite.set(value, forKey: key)
            standard.set(value, forKey: key)
        } else {
            removeObject(forKey: key)
        }
    }

    func set(_ value: Data, forKey key: String) {
        suite.set(value, forKey: key)
        standard.set(value, forKey: key)
    }

    func set(_ value: Bool, forKey key: String) {
        suite.set(value, forKey: key)
        standard.set(value, forKey: key)
    }

    func removeObject(forKey key: String) {
        suite.removeObject(forKey: key)
        standard.removeObject(forKey: key)
    }
}

/// Minimal Keychain reader/writer targeted at the shared access group.
/// Used by both the main app (via `TokenStore`) and the Top Shelf
/// extension. Items are stored as generic passwords with accessibility
/// `AfterFirstUnlock` so the extension can read them when tvOS launches
/// it on the Home Screen (i.e. before any user interaction with the app).
struct SharedKeychain {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "SharedKeychain"
    )

    let service: String
    let accessGroup: String?
    let audience: KeychainAudience
    let usesUserIndependentKeychain: Bool
    let allowsAppLocalFallback: Bool
    /// Service that held this keychain's items before the continuum → silo
    /// rename. Defaults to the legacy service only for the shared service,
    /// so isolated test keychains never read real legacy items.
    let legacyService: String?

    init(service: String = SharedStorage.keychainService,
         accessGroup: String? = SharedStorage.keychainAccessGroup,
         audience: KeychainAudience = .currentUser,
         usesUserIndependentKeychain: Bool = RuntimeConfiguration.usesUserIndependentKeychain,
         allowsAppLocalFallback: Bool = RuntimeConfiguration.allowsAppLocalKeychainFallback,
         legacyService: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
        self.audience = audience
        self.usesUserIndependentKeychain = usesUserIndependentKeychain
        self.allowsAppLocalFallback = allowsAppLocalFallback
        self.legacyService = legacyService
            ?? (service == SharedStorage.keychainService ? SharedStorage.legacyKeychainService : nil)
    }

    func withAudience(_ audience: KeychainAudience) -> SharedKeychain {
        SharedKeychain(
            service: service,
            accessGroup: accessGroup,
            audience: audience,
            usesUserIndependentKeychain: usesUserIndependentKeychain,
            allowsAppLocalFallback: allowsAppLocalFallback,
            legacyService: legacyService
        )
    }

    /// Returns `true` when the value was successfully written. Callers
    /// performing a destructive migration (deleting a legacy copy after
    /// a successful re-save) must gate the delete on this return value.
    @discardableResult
    func set(_ value: String, for account: String) -> Bool {
        guard let data = value.data(using: .utf8) else {
            Self.logger.error("Failed to encode keychain value for account \(account, privacy: .public).")
            return false
        }
        let status = write(data, for: account, accessGroup: accessGroup)
        if status == errSecSuccess {
            // A value written under the current name supersedes any copy
            // still held under the pre-rename name.
            deleteLegacyName(of: account)
            return true
        }
        if shouldUseAppLocalFallback(for: status) {
            let fallbackStatus = write(data, for: account, accessGroup: nil)
            if fallbackStatus == errSecSuccess {
                Self.logger.notice("Shared Keychain entitlement unavailable; wrote app-local value.")
                deleteLegacyName(of: account)
                return true
            }
            Self.logger.error("App-local Keychain fallback write failed: status=\(fallbackStatus, privacy: .public)")
            return false
        }
        Self.logger.error("Keychain write failed for account \(account, privacy: .public): status=\(status, privacy: .public)")
        return false
    }

    /// A strict read that failed with a Keychain status other than success or
    /// item-not-found. Carries the `OSStatus` so the cause survives the throw.
    struct ReadError: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "keychain_read_failed(status=\(status))" }
    }

    /// Strict reads for canonical authority. A locked/inaccessible keychain is
    /// not an absent record and must never authorize a legacy fallback.
    func getChecked(_ account: String) throws -> String? {
        if let value = try getCheckedUnderCurrentName(account) { return value }
        guard let legacy = legacyName(for: account),
              let value = try legacy.keychain.getCheckedUnderCurrentName(legacy.account) else { return nil }
        switch move(legacy, to: account) {
        case .moved:
            return value
        case .alreadyPresent, .vanished:
            // Another process moved, wrote, or deleted the item meanwhile;
            // the current name is authoritative, even when it is now empty.
            return try getCheckedUnderCurrentName(account)
        case .failed:
            return value
        }
    }

    private func getCheckedUnderCurrentName(_ account: String) throws -> String? {
        let configured = readResult(account: account, accessGroup: accessGroup)
        if configured.status == errSecSuccess { return configured.value }
        if shouldUseAppLocalFallback(for: configured.status) {
            let fallback = readResult(account: account, accessGroup: nil)
            guard fallback.status == errSecSuccess || fallback.status == errSecItemNotFound else {
                Self.logger.error("App-local Keychain fallback checked read failed: status=\(fallback.status, privacy: .public)")
                throw ReadError(status: fallback.status)
            }
            return fallback.value
        }
        guard configured.status == errSecItemNotFound else {
            Self.logger.error("Keychain checked read failed: status=\(configured.status, privacy: .public)")
            throw ReadError(status: configured.status)
        }
        return nil
    }

    /// `getChecked`, then the older locations `get` moves values forward
    /// from (tvOS ordinary persona, access groups from before the shared
    /// one), each read strictly: a location that can't be read throws
    /// `ReadError` instead of passing for empty. A group this build isn't
    /// entitled to holds nothing it wrote, so it reads as empty. A value
    /// moves forward only into an empty slot; a value already there wins.
    /// Either way the old copy is deleted from the one group it was found in.
    func getCheckedIncludingOlderLocations(_ account: String) throws -> String? {
        if let value = try getChecked(account) { return value }
        // As in `get`: with the app-local fallback in use, that group is the
        // store, and moving "legacy" copies out of it would delete them.
        guard !shouldUseAppLocalFallback(for: readResult(account: account, accessGroup: accessGroup).status) else {
            return nil
        }
        #if os(tvOS)
        if audience == .userIndependent, usesUserIndependentKeychain {
            let legacyKeychain = withAudience(.currentUser)
            if let legacy = try legacyKeychain.getCheckedIncludingOlderLocations(account) {
                let status = addIfAbsent(legacy, for: account)
                guard status == errSecSuccess || status == errSecDuplicateItem else { return legacy }
                // A value written meanwhile is newer; either way the old copy
                // goes, so nothing can move it forward again later.
                legacyKeychain.delete(account)
                return try status == errSecSuccess ? legacy : getChecked(account)
            }
        }
        #endif
        guard let accessGroup else { return nil }
        for candidate in Self.legacyFallbackAccessGroups() {
            let result = readResultWithAccessGroup(account: account, accessGroup: candidate)
            switch result.status {
            case errSecSuccess:
                break
            case errSecItemNotFound, errSecMissingEntitlement:
                continue
            default:
                Self.logger.error("Keychain checked read of an older location failed: status=\(result.status, privacy: .public)")
                throw ReadError(status: result.status)
            }
            guard let legacy = result.value else { continue }
            // The search without a group also finds the shared group, which
            // holds a value written since the read above.
            if result.accessGroup == accessGroup { return legacy }
            let status = addIfAbsent(legacy, for: account)
            guard status == errSecSuccess || status == errSecDuplicateItem else { return legacy }
            // A value written meanwhile is newer; either way the old copy
            // goes, so nothing can move it forward again later. Deleted only
            // from the group it was found in: a query without one would match
            // the shared copy too. An item whose group isn't known stays.
            if let found = result.accessGroup {
                deleteLegacy(account: account, accessGroup: found)
            }
            return try status == errSecSuccess ? legacy : getChecked(account)
        }
        return nil
    }

    func get(_ account: String) -> String? {
        let configuredRead = readResult(account: account, accessGroup: accessGroup)
        if let found = configuredRead.value {
            return found
        }
        if shouldUseAppLocalFallback(for: configuredRead.status) {
            let fallbackRead = readResult(account: account, accessGroup: nil)
            if fallbackRead.status != errSecSuccess,
               fallbackRead.status != errSecItemNotFound {
                Self.logger.error("App-local Keychain fallback read failed: status=\(fallbackRead.status, privacy: .public)")
            }
            // The app-local group is the active store for this build. Return
            // directly instead of passing through legacy migration, which
            // would otherwise delete the same value it just found.
            return fallbackRead.value ?? adoptLegacyName(of: account)
        }
        // Every item lived under its pre-rename name in this same audience
        // until the rename, so that copy is authoritative over the older
        // locations below.
        if let renamed = adoptLegacyName(of: account) {
            return renamed
        }
        #if os(tvOS)
        // Account credentials written before Runs-as-Current-User were stored
        // in the ordinary persona Keychain. Copy them into the shared account
        // audience only after a verified write, then retire that one legacy
        // copy. Profile tokens never take this path because their audience is
        // intentionally current-user scoped. Without the user-independent
        // Keychain both audiences address the same item, so there is nothing
        // to move — and deleting the "legacy" copy would delete the item.
        if audience == .userIndependent, usesUserIndependentKeychain {
            let legacyKeychain = withAudience(.currentUser)
            if let legacy = legacyKeychain.get(account) {
                if set(legacy, for: account) {
                    legacyKeychain.delete(account)
                }
                return legacy
            }
        }
        #endif
        // Transparent migration: pre-access-group entries live in the
        // app's bundle-id-based default access group. Once the app has
        // a `keychain-access-groups` entitlement, SecItemCopyMatching
        // with no `kSecAttrAccessGroup` does *not* always unify across
        // the default group and the entitlement groups on tvOS, so we
        // have to try each candidate access group explicitly.
        guard let accessGroup else { return nil }
        for candidate in Self.legacyFallbackAccessGroups() {
            let result = readResultWithAccessGroup(account: account, accessGroup: candidate)
            guard let legacy = result.value else { continue }
            // The search without a group also finds the shared group, which
            // holds a value written since the read above.
            if result.accessGroup == accessGroup { return legacy }
            // Only retire the legacy entry once the shared-access-group
            // write confirms. If the write fails, leave legacy in place.
            // Deleted only from the group it was found in, as in
            // `getCheckedIncludingOlderLocations`: a query without one would
            // delete the shared copy too.
            if set(legacy, for: account), let found = result.accessGroup {
                deleteLegacy(account: account, accessGroup: found)
            }
            return legacy
        }
        return nil
    }

    /// Candidate access groups we may have stored items in before the
    /// shared keychain group was added: the unified-search default
    /// (`nil`, which should in theory see items in any group the app
    /// can access), and the bundle's implicit access group derived from
    /// the team prefix + current bundle id. Computing the second at
    /// runtime keeps us correct across iOS / tvOS / debug / release.
    private static func legacyFallbackAccessGroups() -> [String?] {
        var groups: [String?] = [nil]
        if let bundleId = Bundle.main.bundleIdentifier,
           let teamPrefix = RuntimeConfiguration.legacyTeamPrefix {
            groups.append(teamPrefix + bundleId)
        }
        return groups
    }

    /// Removes the item under both its current and its pre-rename name, so a
    /// signed-out token can't come back through the legacy read path.
    ///
    /// The legacy name goes first: another process may be renaming the item
    /// at the same time (`move`), and a rename either lands before this
    /// delete reaches the current name or finds nothing left to rename.
    @discardableResult
    func delete(_ account: String) -> Bool {
        let legacyRemoved = legacyName(for: account).map { $0.keychain.deleteUnderCurrentName($0.account) } ?? true
        return deleteUnderCurrentName(account) && legacyRemoved
    }

    @discardableResult
    private func deleteUnderCurrentName(_ account: String) -> Bool {
        let status = deleteStatus(account: account, accessGroup: accessGroup)
        if status == errSecSuccess || status == errSecItemNotFound {
            guard allowsAppLocalFallback, accessGroup != nil else { return true }
            let cleanupStatus = deleteStatus(account: account, accessGroup: nil)
            if cleanupStatus == errSecSuccess || cleanupStatus == errSecItemNotFound {
                return true
            }
            Self.logger.error("App-local Keychain cleanup failed: status=\(cleanupStatus, privacy: .public)")
            return false
        }
        if shouldUseAppLocalFallback(for: status) {
            let fallbackStatus = deleteStatus(account: account, accessGroup: nil)
            if fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound {
                Self.logger.notice("Shared Keychain entitlement unavailable; deleted app-local value.")
                return true
            }
            Self.logger.error("App-local Keychain fallback delete failed: status=\(fallbackStatus, privacy: .public)")
            return false
        }
        Self.logger.error("Keychain delete failed for account \(account, privacy: .public): status=\(status, privacy: .public)")
        return false
    }

    // MARK: - Pre-rename names

    private enum MoveOutcome { case moved, alreadyPresent, vanished, failed }

    /// The keychain and account that held `account` before the rename.
    private func legacyName(for account: String) -> (keychain: SharedKeychain, account: String)? {
        guard let legacyService, legacyService != service else { return nil }
        let legacyAccount = SharedStorage.legacyKeychainAccount(for: account)
        let keychain = SharedKeychain(
            service: legacyService,
            accessGroup: accessGroup,
            audience: audience,
            usesUserIndependentKeychain: usesUserIndependentKeychain,
            allowsAppLocalFallback: allowsAppLocalFallback,
            legacyService: legacyService
        )
        return (keychain, legacyAccount)
    }

    /// Moves the item held under the pre-rename name, if any, to the current
    /// name and returns its value.
    private func adoptLegacyName(of account: String) -> String? {
        guard let legacy = legacyName(for: account),
              let value = legacy.keychain.get(legacy.account) else { return nil }
        switch move(legacy, to: account) {
        case .moved:
            return value
        case .alreadyPresent, .vanished:
            // Another process moved, wrote, or deleted the item meanwhile;
            // the current name is authoritative, even when it is now empty.
            let current = readResult(account: account, accessGroup: accessGroup)
            if let found = current.value { return found }
            guard shouldUseAppLocalFallback(for: current.status) else { return nil }
            return readResult(account: account, accessGroup: nil).value
        case .failed:
            // Keep serving the legacy copy; the next read retries the move.
            return value
        }
    }

    private func deleteLegacyName(of account: String) {
        guard let legacy = legacyName(for: account) else { return }
        legacy.keychain.deleteUnderCurrentName(legacy.account)
    }

    /// Renames the item held under the pre-rename name to `account` in
    /// place. A rename is atomic, so it can't race a sign-out or another
    /// process's write into a stale or resurrected value: it either lands
    /// before them or finds its source already gone. It never overwrites an
    /// item already under the current name.
    private func move(_ legacy: (keychain: SharedKeychain, account: String), to account: String) -> MoveOutcome {
        var status = rename(legacy, to: account, accessGroup: accessGroup)
        if shouldUseAppLocalFallback(for: status) {
            status = rename(legacy, to: account, accessGroup: nil)
        }
        switch status {
        case errSecSuccess:
            return .moved
        case errSecDuplicateItem:
            return .alreadyPresent
        case errSecItemNotFound:
            return .vanished
        default:
            Self.logger.error("Keychain rename migration failed for account \(account, privacy: .public): status=\(status, privacy: .public)")
            return .failed
        }
    }

    private func rename(
        _ legacy: (keychain: SharedKeychain, account: String),
        to account: String,
        accessGroup: String?
    ) -> OSStatus {
        let query = legacy.keychain.baseQuery(account: legacy.account, accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    // MARK: - Private

    /// `errSecDecode` is reported when the item exists but its payload is not
    /// UTF-8 text, so a strict reader can tell a corrupt record from an absent
    /// one. The lenient `get` treats both as "no value", as before.
    private func readResult(account: String, accessGroup: String?) -> (status: OSStatus, value: String?) {
        var query = baseQuery(account: account, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return (status, nil)
        }
        guard let value = String(data: data, encoding: .utf8) else {
            return (errSecDecode, nil)
        }
        return (status, value)
    }

    /// `readResult`, plus the access group of the item found, so a search
    /// without a group can tell which group it matched.
    private func readResultWithAccessGroup(
        account: String,
        accessGroup: String?
    ) -> (status: OSStatus, value: String?, accessGroup: String?) {
        var query = baseQuery(account: account, accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let item = result as? [String: Any],
              let data = item[kSecValueData as String] as? Data else {
            return (status, nil, nil)
        }
        guard let value = String(data: data, encoding: .utf8) else {
            return (errSecDecode, nil, nil)
        }
        return (status, value, item[kSecAttrAccessGroup as String] as? String)
    }

    /// Writes `value` under `account` in the configured group only when no
    /// item is there: `errSecDuplicateItem` when one is.
    private func addIfAbsent(_ value: String, for account: String) -> OSStatus {
        guard let data = value.data(using: .utf8) else { return errSecParam }
        var query = baseQuery(account: account, accessGroup: accessGroup)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(query as CFDictionary, nil)
    }

    private func write(_ data: Data, for account: String, accessGroup: String?) -> OSStatus {
        var query = baseQuery(account: account, accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard updateStatus == errSecItemNotFound else { return updateStatus }
        query.merge(attributes) { _, new in new }
        return SecItemAdd(query as CFDictionary, nil)
    }

    private func deleteStatus(account: String, accessGroup: String?) -> OSStatus {
        let query = baseQuery(account: account, accessGroup: accessGroup)
        return SecItemDelete(query as CFDictionary)
    }

    private func shouldUseAppLocalFallback(for status: OSStatus) -> Bool {
        allowsAppLocalFallback
            && accessGroup != nil
            && status == errSecMissingEntitlement
    }

    private func deleteLegacy(account: String, accessGroup: String?) {
        let query = baseQuery(account: account, accessGroup: accessGroup)
        SecItemDelete(query as CFDictionary)
    }

    private func baseQuery(account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        #if os(tvOS)
        if audience == .userIndependent, usesUserIndependentKeychain {
            query[kSecUseUserIndependentKeychain as String] = kCFBooleanTrue
        }
        #endif
        return query
    }
}
