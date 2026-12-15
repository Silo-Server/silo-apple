#if !os(tvOS)
import Foundation

extension ProfileAvatarCatalog {
    // The Sync page offers the bundled presets even when connected servers have different catalogs.
    static let syncPagePictures = Set(legacyCategories.flatMap(\.presets).map(\.ref))
}

/// Browser requests carry identifiers. All names and affected accounts
/// shown in the confirmation come from the phone's current list.
private enum SyncPageAction {
    case account(SyncAccount)
    case server(String, String, [SyncAccount])
    case remove(SyncAccessEntry)
    case profile(String, String, String, String)
    case delete

    init(_ request: SyncJSON, state: SyncVault) throws {
        let list = try state.list
        let kind = try request.syncString("kind")
        let servers = try list.syncObjects("servers")
        let accounts = try SyncAccount.all(servers)
        switch kind {
        case "removeServer", "removeAccount":
            let server = try request.syncString("serverId")
            guard let row = servers.first(where: { $0["server_id"] as? String == server })
            else { throw SyncFailure.changed }
            let targets = accounts.filter { $0.server == server }
            if kind == "removeServer" {
                self = .server(server, row["name"] as? String ?? server, targets)
            } else {
                let id = try request.syncString("accountId")
                guard let account = targets.first(where: { $0.account == id }) else { throw SyncFailure.changed }
                self = .account(account)
            }
        case "removeDevice", "removeApp":
            let app = kind == "removeApp"
            let id = try request.syncString(app ? "appId" : "deviceId")
            let entries = try list.syncObjects(app ? "apps" : "devices")
            guard app || id != state.id, let entry = entries.first(where: { $0["id"] as? String == id })
            else { throw SyncFailure.changed }
            self = .remove(try SyncAccessEntry(entry, accounts: accounts, app: app))
        case "renameProfile", "setProfilePicture":
            let id = try request.syncString("syncId")
            guard let profiles = list["profiles"] as? SyncJSON else { throw SyncFailure.malformed }
            let items = try profiles.syncObjects("items")
            guard let item = items.first(where: { $0.sharedID == id }) else { throw SyncFailure.changed }
            let old = item.profileName.isEmpty ? id : item.profileName
            if kind == "renameProfile" {
                let raw = try request.syncString("name")
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                // Match profile submission while preserving the chosen spelling.
                // An older list can still contain an untrimmed name.
                let key = name.lowercased()
                guard !name.isEmpty, name.unicodeScalars.count <= 64,
                      name.rangeOfCharacter(from: .controlCharacters) == nil,
                      !items.contains(where: {
                          $0.sharedID != id && $0.profileName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
                      })
                else { throw SyncFailure.malformed }
                self = .profile(id, old, "name", name)
            } else {
                let picture = try request.syncString("picture")
                guard ProfileAvatarCatalog.syncPagePictures.contains(picture) else { throw SyncFailure.malformed }
                self = .profile(id, old, "picture", picture)
            }
        case "deleteSavedCopy":
            guard state.remote != nil else { throw SyncFailure.changed }
            self = .delete
        default: throw SyncFailure.unsupported
        }
    }

    @MainActor
    var confirmation: (LocalizedStringResource, String) {
        switch self {
        case .account(let target):
            return (.siloSyncRemoveAccount, target.displayLabel + "\n" +
                AppLanguage.string(.siloSyncRemovePrompt))
        case .server(let id, let name, let accounts):
            return (.accountsRemoveServer, ([name, id] + accounts.map(\.username)).joined(separator: "\n"))
        case .remove(let entry):
            let title: LocalizedStringResource = entry.app ? .siloSyncDisconnectApp : .siloSyncRemoveDevice
            let detail = [entry.name, entry.id] + entry.affected + [AppLanguage.string(entry.prompt)]
            return (title, detail.joined(separator: "\n"))
        case .profile(_, let name, let field, let value):
            return (field == "name" ? .newProfileNamePlaceholder : .profilesFormAvatar, name + " → " + value)
        case .delete:
            return (.siloSyncDeleteConfirm, AppLanguage.string(.siloSyncDeletePrompt))
        }
    }
}

extension SyncStore {
    func describePageChange(_ change: SyncJSON) throws -> (LocalizedStringResource, String) {
        guard let state = vault else { throw SyncFailure.storage }
        return try SyncPageAction(change, state: state).confirmation
    }

    func applyPageChange(_ change: SyncJSON) async throws {
        guard let displayed = vault else { throw SyncFailure.storage }
        let action = try SyncPageAction(change, state: displayed)
        try await refresh(force: true)
        try Task.checkCancellation()
        guard vault?.listBytes == displayed.listBytes, vault?.remote?.record == displayed.remote?.record
        else { throw SyncFailure.changed }
        switch action {
        case .account(let target):
            try await removeFromSync(target)
        case .server(let server, _, let targets):
            try await removeFromSync(targets, server: server)
        case .remove(let target):
            if target.kind == "tv", !target.app {
                try await removeTV(target)
                return
            }
            if target.app {
                try await edit(revoking: true) { list, state in
                    guard state.listBytes == displayed.listBytes else { throw SyncFailure.changed }
                    try target.disconnect(in: &list, now: SyncPlatform.now)
                    return [:]
                }
            } else {
                try await rekey(removing: target)
            }
            try await settleRemovedDevices()
        case .profile(let id, _, let field, let value):
            try await edit { list, state in
                guard state.listBytes == displayed.listBytes, var profiles = list["profiles"] as? SyncJSON
                else { throw SyncFailure.changed }
                var items = try profiles.syncObjects("items")
                guard let i = items.firstIndex(where: { $0.sharedID == id }) else { throw SyncFailure.changed }
                let revision = try profiles.syncNumber("version")
                guard revision < 9_007_199_254_740_991 else { throw SyncFailure.tooLarge }
                items[i].markProfile(field, value)
                profiles["items"] = items
                profiles["version"] = revision + 1
                list["profiles"] = profiles
                return [:]
            }
            try await syncProfiles()
        case .delete:
            guard let version = displayed.remote?.version, version == vault?.remote?.version else { throw SyncFailure.changed }
            try await delete(expectedVersion: version)
        }
    }
}
#endif
