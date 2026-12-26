import Foundation

/// Settings reads always belong to the profile that started the request.
protocol SettingValueReader: AnyObject, Sendable {
    func contractCapabilities(requestIdentity: HTTPRequestIdentity) async -> SettingsCapabilitiesResult
    func effectiveValues(
        keys: [SettingKey],
        requestIdentity: HTTPRequestIdentity
    ) async throws -> EffectiveSettingValuesResponse
}

/// Keep stores for profile-only keys from accidentally writing device overrides.
protocol ProfileScopedSettingTransport: SettingValueReader {
    func putProfileValue(
        key: SettingKey,
        value: SettingJSONValue,
        requestIdentity: HTTPRequestIdentity
    ) async throws
}

/// Preferences with device overrides can set or clear a value at a specific scope.
protocol ScopedSettingTransport: SettingValueReader {
    func putValue(
        key: SettingKey,
        scope: SettingScopeIdentity,
        value: SettingJSONValue,
        requestIdentity: HTTPRequestIdentity
    ) async throws
    /// Throws SettingsAPIError.noValueAtScope if nothing was stored.
    func deleteValue(
        key: SettingKey,
        scope: SettingScopeIdentity,
        requestIdentity: HTTPRequestIdentity
    ) async throws
}

protocol HomePreferencesTransport: ProfileScopedSettingTransport {
    func nextUpRewatch(
        capabilities: APIv2SettingsContractCapabilities, identity: HTTPRequestIdentity
    ) async throws -> Bool?
    func setNextUpRewatch(_ enabled: Bool, identity: HTTPRequestIdentity) async throws
}

final class SiloSettingTransport: HomePreferencesTransport, ScopedSettingTransport {
    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    func nextUpRewatch(
        capabilities: APIv2SettingsContractCapabilities, identity: HTTPRequestIdentity
    ) async throws -> Bool? {
        try await api.nextUpRewatch(capabilities: capabilities, identity: identity)
    }

    func setNextUpRewatch(_ enabled: Bool, identity: HTTPRequestIdentity) async throws {
        try await api.apiV2Client.setNextUpRewatch(enabled, identity: identity)
    }

    func contractCapabilities(requestIdentity: HTTPRequestIdentity) async -> SettingsCapabilitiesResult {
        await api.getContractCapabilities(requestIdentity: requestIdentity)
    }

    func effectiveValues(
        keys: [SettingKey],
        requestIdentity: HTTPRequestIdentity
    ) async throws -> EffectiveSettingValuesResponse {
        try await api.getEffectiveValues(keys: keys, requestIdentity: requestIdentity)
    }

    func putProfileValue(
        key: SettingKey,
        value: SettingJSONValue,
        requestIdentity: HTTPRequestIdentity
    ) async throws {
        try await putValue(key: key, scope: .profile, value: value, requestIdentity: requestIdentity)
    }

    func putValue(
        key: SettingKey,
        scope: SettingScopeIdentity,
        value: SettingJSONValue,
        requestIdentity: HTTPRequestIdentity
    ) async throws {
        try await api.putValue(key: key, scope: scope, value: value, requestIdentity: requestIdentity)
    }

    func deleteValue(
        key: SettingKey,
        scope: SettingScopeIdentity,
        requestIdentity: HTTPRequestIdentity
    ) async throws {
        try await api.deleteValue(key: key, scope: scope, requestIdentity: requestIdentity)
    }
}
