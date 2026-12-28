#if DEBUG && (os(iOS) || os(tvOS))
import Foundation

/// Reads and changes settings by key: the server's settings contract, plus the
/// ones that live only on this device.
@MainActor
enum AgentSettings {
    static func list(prefix: String?) async throws -> SettingJSONValue {
        let wanted: (String) -> Bool = { key in prefix.map { key.hasPrefix($0) } ?? true }
        let local = LocalSetting.all.filter { wanted($0.key) }.map(\.json)
        guard SettingKey.remote.contains(where: { wanted($0.rawValue) }) else { return .array(local) }
        // No keys asks for every one this server knows, so an older server
        // still answers.
        let remote = try await read([], for: openOwner()).settings.filter { wanted($0.key) }.map(json).sorted { name($0) < name($1) }
        return .array(remote + local)
    }

    static func get(_ key: String) async throws -> SettingJSONValue {
        if let local = LocalSetting.named(key) { return local.json }
        return json(try await effective(remoteKey(key), for: openOwner()))
    }

    /// `profile` refuses the change unless that profile is open, so that an
    /// undo never lands on another one.
    static func set(_ name: String, to value: SettingJSONValue, scope: String?, profile: String?) async throws -> SettingJSONValue {
        if let local = LocalSetting.named(name) {
            let before = local.read()
            guard await local.write(value) else {
                throw AgentError("invalid_value", "\(name) does not accept that value. It takes \(local.accepts).")
            }
            return .compact(["key": .string(name), "value": local.read(), "scope": "device_local", "previous": before,
                             "restore": .array(["set", .string(name), .string(text(before))])])
        }
        let key = try remoteKey(name)
        let owner = try openOwner(expecting: profile)
        let before = try await effective(key, for: owner)
        let written = try await write(key, value, scope: scope, over: before, for: owner)
        await apply(key)
        // The way back: the value this scope held, or no value at this scope.
        let restore: [String] = before.scope == written
            ? ["set", name, text(before.storedValue ?? before.value), "--scope", written.rawValue]
            : ["reset", name, "--scope", written.rawValue]
        // The change is made. A failed read must not lose the way back.
        let after = try? await effective(key, for: owner)
        var result = after.map(json)?.objectValue ?? ["key": .string(name), "warning": "Written, but reading it back failed."]
        result["writtenTo"] = .string(written.rawValue)
        result["previous"] = before.value
        result["restore"] = .array((restore + ["--profile", owner.profileId]).map { .string($0) })
        return .object(result)
    }

    static func reset(_ name: String, scope: String?, profile: String?) async throws -> SettingJSONValue {
        guard LocalSetting.named(name) == nil else {
            throw AgentError("unsupported", "\(name) lives only on this device. Use `set` with the value you want.")
        }
        let key = try remoteKey(name)
        let owner = try openOwner(expecting: profile)
        for scope in try scopes(scope) {
            do {
                try await SiloAPI.shared.deleteValue(key: key, scope: scope, requestIdentity: owner)
                await apply(key)
            } catch SettingsAPIError.scopeNotAllowed {
                continue
            } catch SettingsAPIError.noValueAtScope {}
            return json(try await effective(key, for: owner))
        }
        throw AgentError("invalid_argument", "\(key.rawValue) cannot be reset at that scope.")
    }

    // MARK: Server settings

    /// Read once per command: a profile switch midway then fails the command
    /// instead of moving its change to the other profile.
    private static func openOwner(expecting profile: String? = nil) throws -> HTTPRequestIdentity {
        guard let owner = HTTPRequestIdentity.activeProfile() else {
            throw AgentError("not_signed_in", "Settings need an open profile. Use `login` or `profile` first.")
        }
        guard profile == nil || profile == owner.profileId else {
            throw AgentError("wrong_profile", "Another profile is open. Open the one this change belongs to first.")
        }
        return owner
    }

    /// This device first, so a test does not change someone's other screens.
    /// Keys the contract keeps wider fall through to the next scope.
    private static func scopes(_ name: String?) throws -> [SettingScopeIdentity] {
        guard let name else { return narrowestFirst }
        guard let scope = narrowestFirst.first(where: { $0.scope.rawValue == name }) else {
            throw AgentError("invalid_argument",
                             "No scope \"\(name)\". Use \(narrowestFirst.map(\.scope.rawValue).joined(separator: ", ")).")
        }
        return [scope]
    }

    private static let narrowestFirst: [SettingScopeIdentity] = [.profileDevice, .profileClient, .profile, .account]

    /// The server only tells the value in force. A narrower one hides what
    /// `scope` holds, so overwriting that could not be undone.
    private static func isHidden(_ scope: SettingScopeIdentity, by current: EffectiveSettingValue) -> Bool {
        guard let inForce = narrowestFirst.firstIndex(where: { $0.scope == current.scope }),
              let wanted = narrowestFirst.firstIndex(of: scope) else { return false }
        return inForce < wanted
    }

    private static func write(
        _ key: SettingKey, _ value: SettingJSONValue, scope: String?, over current: EffectiveSettingValue,
        for owner: HTTPRequestIdentity
    ) async throws -> SettingScope {
        for scope in try scopes(scope) {
            if isHidden(scope, by: current), let inForce = current.scope?.rawValue {
                throw AgentError("hidden_value", "\(key.rawValue) is set at \(inForce), which hides the value at "
                    + "\(scope.scope.rawValue), so a change there could not be undone. Note this value and "
                    + "`reset \(key.rawValue) --scope \(inForce)` first, or leave out --scope.")
            }
            do {
                try await SiloAPI.shared.putValue(key: key, scope: scope, value: value, requestIdentity: owner)
                return scope.scope
            } catch SettingsAPIError.scopeNotAllowed {
                continue
            } catch SettingsAPIError.invalidValue(let message) {
                throw AgentError("invalid_value", message)
            }
        }
        throw AgentError("invalid_argument", "\(key.rawValue) cannot be set at that scope.")
    }

    /// The path a change from another device takes, so every store that shows
    /// the setting reads it again.
    private static func apply(_ key: SettingKey) async {
        SessionConfiguration.shared.invalidateSettings(keys: [key])
        await PlayerSettings.shared.refreshFromServer()
    }

    private static func remoteKey(_ name: String) throws -> SettingKey {
        guard let key = SettingKey(rawValue: name), SettingKey.remote.contains(key) else {
            throw AgentError("unknown_setting", "No setting \"\(name)\". `settings` lists them.")
        }
        return key
    }

    private static func effective(_ key: SettingKey, for owner: HTTPRequestIdentity) async throws -> EffectiveSettingValue {
        guard let value = try await read([key], for: owner).value(for: key) else {
            throw AgentError("unknown_setting", "This server does not have \(key.rawValue).")
        }
        return value
    }

    private static func read(_ keys: [SettingKey], for owner: HTTPRequestIdentity) async throws -> EffectiveSettingValuesResponse {
        try await SiloAPI.shared.getEffectiveValues(keys: keys, requestIdentity: owner)
    }

    private static func json(_ setting: EffectiveSettingValue) -> SettingJSONValue {
        .compact(["key": .string(setting.key), "value": setting.value, "source": .string(setting.source.rawValue),
                  "stored": setting.constrained ? setting.storedValue : nil])
    }

    private static func name(_ setting: SettingJSONValue) -> String { setting.objectValue?["key"]?.stringValue ?? "" }

    /// A value as the script's command line takes it.
    private static func text(_ value: SettingJSONValue) -> String {
        if let text = value.stringValue { return text }
        return (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

/// A setting with no server value. Keys the settings contract names as local
/// keep that name; the rest start with `device.`.
@MainActor
struct LocalSetting {
    let key: String
    let accepts: String
    let read: () -> SettingJSONValue
    /// False when the value does not fit.
    let write: (SettingJSONValue) async -> Bool

    var json: SettingJSONValue { ["key": .string(key), "value": read(), "source": "device_local", "accepts": .string(accepts)] }

    static func named(_ key: String) -> LocalSetting? { all.first { $0.key == key } }

    static var all: [LocalSetting] {
        let player = PlayerSettings.shared
        var settings: [LocalSetting] = [
            choice("device.buffer_ahead", { player.bufferAhead }, player.setBufferAhead),
            choice("device.deinterlace", { player.deinterlaceMode }, player.setDeinterlaceMode),
            choice("device.deinterlace_rate", { player.deinterlaceFieldRate }, player.setDeinterlaceFieldRate),
            toggle("device.lossless_audio", { player.losslessAudioEnabled }, player.setLosslessAudioEnabled),
            toggle("device.truehd_atmos", { player.trueHDAtmosEnabled }, player.setTrueHDAtmosEnabled),
            choice("device.profile_launch", { ProfileLaunchPreferences.shared.behavior }) { ProfileLaunchPreferences.shared.behavior = $0 },
            toggle("device.watch_party", { WatchPartyEntry.isEnabled }, WatchPartyEntry.setEnabled),
            toggle(SettingKey.subtitleMatchesDevice.rawValue, { player.subtitleMatchesSystemAppearance },
                   player.setSubtitleMatchesSystemAppearance),
            toggle(SettingKey.navShowAudiobooks.rawValue, { AppNavPreferences.shared.showAudiobooks },
                   AppNavPreferences.shared.setShowAudiobooks),
            // Lasts until Silo restarts.
            LocalSetting(key: SettingKey.playbackConnectionPath.rawValue, accepts: "automatic, direct_only",
                         read: { .string(DirectConnections.shared.connectionPath.rawValue) }) {
                guard let path = $0.stringValue.flatMap(DirectConnectionPath.init(rawValue:)) else { return false }
                await DirectConnections.shared.setConnectionPath(path)
                return DirectConnections.shared.connectionPath == path
            },
            LocalSetting(key: "device.channel_logo_hdr_brightness", accepts: "0, 20, 40, 60, 80 or 100",
                         read: { .int(player.channelLogoHDRBrightness) }) {
                guard let percent = $0.intValue, PlayerSettings.channelLogoHDRBrightnessChoices.contains(percent) else { return false }
                player.channelLogoHDRBrightness = percent
                return true
            },
            LocalSetting(key: SettingKey.playerPassoutThreshold.rawValue, accepts: "a number", read: { .int(player.stillWatchingThreshold) }) {
                guard let count = $0.intValue else { return false }
                player.setStillWatchingThreshold(count)
                return true
            },
        ]
        #if os(tvOS)
        settings += [
            toggle("device.channel_match_frame_rate", { player.channelMatchFrameRate }) { player.channelMatchFrameRate = $0 },
            toggle("device.channel_match_dynamic_range", { player.channelMatchDynamicRange }) { player.channelMatchDynamicRange = $0 },
        ]
        #endif
        #if os(iOS)
        let downloads = DownloadSettings.shared
        settings += [
            toggle("device.background_playback", { player.backgroundPlaybackEnabled }, player.setBackgroundPlaybackEnabled),
            toggle(SettingKey.downloadsWifiOnly.rawValue, { downloads.wifiOnly }) { downloads.wifiOnly = $0 },
            toggle(SettingKey.downloadsKeepWatched.rawValue, { downloads.keepWatchedDownloads }) { downloads.keepWatchedDownloads = $0 },
        ]
        #endif
        return settings
    }

    private static func toggle(_ key: String, _ read: @escaping () -> Bool, _ write: @escaping (Bool) -> Void) -> LocalSetting {
        LocalSetting(key: key, accepts: "true or false", read: { .bool(read()) }) {
            guard let on = $0.boolValue else { return false }
            write(on)
            return true
        }
    }

    private static func choice<Value: RawRepresentable & CaseIterable>(
        _ key: String, _ read: @escaping () -> Value, _ write: @escaping (Value) -> Void
    ) -> LocalSetting where Value.RawValue == String {
        LocalSetting(key: key, accepts: Value.allCases.map(\.rawValue).joined(separator: ", "), read: { .string(read().rawValue) }) {
            guard let value = $0.stringValue.flatMap(Value.init(rawValue:)) else { return false }
            write(value)
            return true
        }
    }
}
#endif
