//  Writes the profile-scoped preferences — subtitle language / mode / forced,
//  metadata language — through the canonical settings API at `scope=profile`.
//
//  Writes go to the canonical rows so a value authored here reads back
//  identically on web and Android. (The onboarding tour, and Always on saved
//  together with a subtitle language, go through `PATCH /api/v2/profiles/{id}`,
//  which the server mirrors into these rows.)
//
//  Reads go through the same batched effective endpoint every other surface
//  uses, so a value overridden at a library, series or device scope is reported
//  as such rather than being silently masked by the profile row this writes.
//

import Foundation
import OSLog

/// The slice of the canonical settings API the profile preferences need.
///
/// A protocol rather than a direct ``SiloAPI`` reference so the mapping
/// between editor state and wire values can be exercised without a network.
/// The scope is baked in at `profile`: these are the household member's own
/// choices, and the contract resolves device, library and series overrides
/// above them.
protocol ProfileSettingsTransport: AnyObject, Sendable {
    func effectiveValues(keys: [SettingKey]) async throws -> EffectiveSettingValuesResponse
    func putValue(key: SettingKey, value: SettingJSONValue, profileId: String?) async throws
    func putValue(
        key: SettingKey,
        value: SettingJSONValue,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws
    /// Stores the subtitle language and the Always on mode together, or neither.
    func putAlwaysOnSubtitles(language: String, profileId: String?, requestIdentity: HTTPRequestIdentity?) async throws
    func deleteDeviceValue(
        key: SettingKey,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws
}

extension ProfileSettingsTransport {
    func putValue(
        key: SettingKey,
        value: SettingJSONValue,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {
        try await putValue(key: key, value: value, profileId: profileId)
    }

    func putAlwaysOnSubtitles(language: String, profileId: String?, requestIdentity: HTTPRequestIdentity?) async throws {
        throw SettingsAPIError.serverUpgradeRequired
    }

    func deleteDeviceValue(
        key: SettingKey,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {}
}

/// The production transport: the canonical endpoints on ``SiloAPI``.
final class SiloProfileSettingsTransport: ProfileSettingsTransport {
    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    func effectiveValues(keys: [SettingKey]) async throws -> EffectiveSettingValuesResponse {
        try await api.getEffectiveValues(keys: keys)
    }

    func putValue(key: SettingKey, value: SettingJSONValue, profileId: String?) async throws {
        try await api.putValue(key: key, scope: .profile, value: value, profileId: profileId)
    }

    func putValue(
        key: SettingKey,
        value: SettingJSONValue,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {
        // Without an owner, a retry would go to whichever account is open by
        // then: profile IDs repeat across accounts.
        guard let requestIdentity else { throw SettingsAPIError.ownerChanged }
        try await api.putValue(
            key: key,
            scope: .profile,
            value: value,
            profileId: profileId,
            requestIdentity: requestIdentity
        )
    }

    /// Through the profile, whose update is one transaction on every server;
    /// the settings batch is too new to rely on.
    func putAlwaysOnSubtitles(language: String, profileId: String?, requestIdentity: HTTPRequestIdentity?) async throws {
        // The sign-in checked here is the one the request is sent with, so a
        // switch in between can't redirect it to a profile with the same id.
        guard let requestIdentity, let profileId, let auth = await api.captureOrdinaryRequestAuth(),
              APIv2Client.requestIdentity(auth, profile: profileId) == requestIdentity else {
            throw SettingsAPIError.ownerChanged
        }
        let body = UpdateProfileBody(subtitleLanguage: language, subtitleMode: SubtitleMode.always.rawValue)
        _ = try await api.apiV2Client.updateProfile(id: profileId, patch: body.asAPIv2Patch, auth: auth)
    }

    func deleteDeviceValue(
        key: SettingKey,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {
        guard let requestIdentity else { throw SettingsAPIError.ownerChanged }
        try await api.deleteValue(
            key: key,
            scope: .profileDevice,
            profileId: profileId,
            requestIdentity: requestIdentity
        )
    }
}

/// The profile-scoped preferences both settings screens edit.
///
/// Deliberately *not* including `playback.audio_language`, even though the
/// settings screens offer a spoken-language picker. That control writes at
/// `profile_device` through ``PlayerSettings``, and the contract resolves
/// `profile_device` above `profile` — so a profile-scope write from here would
/// be shadowed by this device's own row and appear not to save. Old Apple
/// builds already wrote those device rows, so the shadowing is real on existing
/// installs rather than hypothetical.
enum ProfileSettingKeys {
    static let subtitleLanguage: SettingKey = .playbackSubtitleLanguage
    static let subtitleFallbackLanguage: SettingKey = .playbackSubtitleFallbackLanguage
    static let subtitleMode: SettingKey = .playbackSubtitleMode
    static let showForcedSubtitles: SettingKey = .playbackShowForcedSubtitles
    static let metadataLanguage: SettingKey = .catalogMetadataLanguage

    /// The keys a settings screen reads in one batch, in a stable order.
    /// `subtitleFallbackLanguage` is read on its own: an older server doesn't
    /// define it, and one unknown key would refuse the whole batch.
    static let all: [SettingKey] = [
        subtitleLanguage,
        subtitleMode,
        showForcedSubtitles,
        metadataLanguage,
    ]
}

/// The profile preferences as the settings screens hold them.
///
/// Optionals mean what the contract means by null: "no preference". The
/// editors' `__none__` sentinel is translated at the boundary rather than
/// carried in here, so nothing downstream has to know about it.
struct ProfilePreferences: Equatable, Sendable {
    var subtitleLanguage: String?
    var subtitleFallbackLanguage: String? = nil
    /// Whether the server defines `subtitleFallbackLanguage`. Nil when its
    /// own read failed, so nothing is known about it.
    var offersSubtitleFallbackLanguage: Bool? = false
    var subtitleMode: String
    var showForcedSubtitles: Bool
    var metadataLanguage: String?

    /// The contract's declared defaults, used before the first read lands and
    /// when the server sends no row for a key at all.
    static let contractDefaults = ProfilePreferences(
        subtitleLanguage: nil,
        subtitleMode: SubtitleMode.auto.rawValue,
        showForcedSubtitles: true,
        metadataLanguage: nil
    )
}

/// Reads and writes the profile-scoped preferences.
///
/// Writes are immediate rather than debounced, unlike the player's device
/// settings: every control here is a discrete choice (a picker commit, a
/// toggle) rather than a slider or a stepper, so there is no stream of
/// intermediate values worth coalescing, and the screens show a per-write
/// "Saving… / Saved" state that a debounce would make dishonest.
///
/// A write that fails in a way a retry could fix is retried here, on a short
/// bounded backoff, for as long as it is still the latest value for its key
/// (owner decision D4). The write names a desired value (`natural_idempotent`),
/// so a retry after a lost response converges instead of applying twice.
/// When the bound runs out the write throws ``HeldChange`` and the editor
/// holds that key until the user retries or discards it.
final class ProfileSettingsWriter: Sendable {

    /// The latest value for a key ran out of automatic retries. It may or may
    /// not have reached the server.
    struct HeldChange: Error, Equatable {
        let cause: SettingsAPIError
    }

    /// An earlier retryable attempt in this write may have applied on the
    /// server, and a later attempt returned a non-retry refusal. Thrown only
    /// when the caller passes `reportsUncertainRefusal: true`; such a caller
    /// reconciles from the server instead of rolling back blindly.
    struct UncertainRefusal: Error, Equatable {
        let cause: SettingsAPIError
    }

    /// A newer local value for the key replaced this one while it waited to
    /// be retried. That value's own write supersedes this one.
    struct Superseded: Error, Equatable {}

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "ProfileSettingsWriter"
    )

    private let transport: ProfileSettingsTransport
    private let retryPolicy: SettingWriteRetryPolicy
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        transport: ProfileSettingsTransport,
        retryPolicy: SettingWriteRetryPolicy = .interactive,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.sleep = sleep
    }

    convenience init() {
        self.init(transport: SiloProfileSettingsTransport())
    }

    // MARK: - Read

    /// Resolve the profile preferences, and report where each came from.
    ///
    /// Returns the resolved values plus the raw rows, because "which scope
    /// answered" is worth surfacing: a subtitle language resolved from
    /// `profile_series` is not something editing this screen can change.
    func load() async throws -> (preferences: ProfilePreferences, byKey: [SettingKey: EffectiveSettingValue]) {
        let response = try await transport.effectiveValues(keys: ProfileSettingKeys.all)
        var byKey = response.byKey
        var preferences = ProfilePreferences.contractDefaults
        if ProfileSettingKeys.subtitleFallbackLanguage.isServed(atRevision: response.revision) {
            // Its failure must not cost the settings already read.
            let fallback = try? await transport.effectiveValues(keys: [ProfileSettingKeys.subtitleFallbackLanguage])
            byKey.merge(fallback?.byKey ?? [:]) { current, _ in current }
            preferences.offersSubtitleFallbackLanguage = fallback == nil ? nil : true
        }

        // Each falls back to the contract default only when the server sent no
        // row at all — a server whose contract predates the key. A row with
        // source "default" still carries the typed value, so an explicitly
        // stored false is never confused with an absent one.
        preferences.subtitleLanguage = byKey[ProfileSettingKeys.subtitleLanguage]?
            .value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        preferences.subtitleFallbackLanguage = byKey[ProfileSettingKeys.subtitleFallbackLanguage]?
            .value.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        preferences.subtitleMode = byKey[ProfileSettingKeys.subtitleMode]?.value.stringValue
            ?? ProfilePreferences.contractDefaults.subtitleMode
        preferences.showForcedSubtitles = byKey[ProfileSettingKeys.showForcedSubtitles]?.value.boolValue
            ?? ProfilePreferences.contractDefaults.showForcedSubtitles
        preferences.metadataLanguage = byKey[ProfileSettingKeys.metadataLanguage]?
            .value.stringValue.flatMap { $0.isEmpty ? nil : $0 }

        return (preferences, byKey)
    }

    // MARK: - Write

    /// Write one profile-scoped value, retrying it within the bound while
    /// `isLatest` says it is still the value the user wants.
    ///
    /// Throws ``SettingsAPIError`` for a failure retrying cannot fix (so a
    /// caller can tell "this server is too old" and "no profile selected" from
    /// a value the contract refused), ``HeldChange`` once the bound runs out,
    /// and ``Superseded`` when `isLatest` turns false between attempts. With
    /// `reportsUncertainRefusal`, a refusal after a retryable failure throws
    /// ``UncertainRefusal`` instead of the bare ``SettingsAPIError``.
    func write(
        _ key: SettingKey,
        value: SettingJSONValue,
        profileId: String? = nil,
        requestIdentity: HTTPRequestIdentity? = nil,
        reportsUncertainRefusal: Bool = false,
        isLatest: @escaping @MainActor () -> Bool = { true }
    ) async throws {
        var failedAttempts = 0
        while true {
            let failure: SettingsAPIError
            do {
                try await transport.putValue(
                    key: key,
                    value: value,
                    profileId: profileId,
                    requestIdentity: requestIdentity
                )
                return
            } catch {
                failure = SettingsAPIError.from(error, key: key.rawValue, scope: .profile)
            }
            guard failure.writeFailure == .retry else {
                if failure.writeFailure == .release {
                    Self.logger.warning(
                        "\(key.rawValue, privacy: .public): the server refused the profile write: \(String(describing: failure), privacy: .public)"
                    )
                }
                if reportsUncertainRefusal, failedAttempts > 0, failure != .serverUpgradeRequired {
                    // An earlier attempt in this write failed in a retryable way
                    // (for example, a lost response), so it may already have
                    // applied on the server. Report uncertainty instead of a
                    // clean refusal so callers reconcile rather than rolling back
                    // or blindly offering to resend a refused value.
                    // `serverUpgradeRequired` means the canonical settings route
                    // does not exist on this server, so preserve that terminal
                    // classification.
                    throw UncertainRefusal(cause: failure)
                }
                throw failure
            }
            failedAttempts += 1
            guard failedAttempts <= retryPolicy.maximumAutomaticRetries else {
                Self.logger.warning(
                    "\(key.rawValue, privacy: .public): held after \(failedAttempts) failed attempts: \(String(describing: failure), privacy: .public)"
                )
                throw HeldChange(cause: failure)
            }
            do {
                try await sleep(retryPolicy.delay(forAttempt: failedAttempts))
            } catch {
                // Cancelled while waiting: the change is still owed.
                throw failure
            }
            guard await isLatest() else { throw Superseded() }
        }
    }

    /// Stores `language` and Always on together. Sent once: the caller changes
    /// nothing on a failure, so there is no value to hold for a retry.
    func writeAlwaysOnSubtitles(
        language: String,
        profileId: String?,
        requestIdentity: HTTPRequestIdentity?
    ) async throws {
        do {
            try await transport.putAlwaysOnSubtitles(
                language: language, profileId: profileId, requestIdentity: requestIdentity
            )
        } catch {
            throw SettingsAPIError.from(error, key: ProfileSettingKeys.subtitleMode.rawValue, scope: .profile)
        }
    }

    /// Clears any stale `profile_device` override on `key` after a `profile`
    /// write so legacy per-device rows never silently shadow profile edits.
    /// Returns true if cleared (or already absent), false on failure.
    @discardableResult
    func clearDeviceOverride(
        _ key: SettingKey,
        profileId: String? = nil,
        requestIdentity: HTTPRequestIdentity? = nil
    ) async -> Bool {
        do {
            try await transport.deleteDeviceValue(
                key: key,
                profileId: profileId,
                requestIdentity: requestIdentity
            )
            return true
        } catch SettingsAPIError.noValueAtScope {
            return true
        } catch {
            Self.logger.warning(
                "\(key.rawValue, privacy: .public): failed to clear stale device override: \(String(describing: error), privacy: .public)"
            )
            return false
        }
    }

    /// A "no preference" language: the contract's null, never the empty string
    /// its `language_tag` validator rejects.
    static func languageValue(_ code: String?) -> SettingJSONValue {
        guard let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .null
        }
        return .string(code)
    }
}
