#if !os(tvOS)
import SwiftUI

/// Library IDs and a child's access choices belong to one server account.
/// Only the reminder is durable here. Re-read the account before each edit.
@MainActor @Observable
final class SyncLibraryReminders {
    static let shared = SyncLibraryReminders()
    private static let key = "sync.profile.awaitingLibraries"
    private var pending: Set<String>

    init() {
        pending = Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? [])
    }

    private func scope(_ account: SyncAccount) -> String {
        Data((account.id + "/" + account.join).utf8).syncHash.syncEncoded
    }

    func contains(_ account: SyncAccount) -> Bool {
        pending.contains(scope(account))
    }

    func set(_ account: SyncAccount, waiting: Bool) {
        if waiting { pending.insert(scope(account)) }
        else { pending.remove(scope(account)) }
        UserDefaults.standard.set(pending.sorted(), forKey: Self.key)
    }
}

struct SyncLibraryChoice {
    struct Child: Identifiable, Equatable {
        let id: String
        let local: String
        let name: String
    }

    let children: [Child]
    let libraries: [APIv2UserLibrary]
    let api: SyncProfilesAPI
    let auth: [String: String]

    static func waiting(in rows: [SyncJSON], draft: SyncProfiles) -> [Child] {
        guard draft.account.consent == true, draft.active, !draft.disconnect else { return [] }
        return rows.compactMap { row in
            let id = row.sharedID
            guard !id.isEmpty, id != draft.main, draft.selection.contains(id),
                  !draft.hidden.contains(id), draft.pending[id] == nil,
                  draft.members.contains(where: { $0.sharedID == id && $0.localID == row.localID }),
                  row["is_primary"] as? Bool == false, row["is_child"] as? Bool == true,
                  row["library_restrictions_enabled"] as? Bool == true,
                  (row["allowed_library_ids"] as? [String])?.isEmpty == true,
                  row.localID.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil
            else { return nil }
            return Child(id: id, local: row.localID, name: row.profileName)
        }
    }

    static func body(_ selection: Set<String>, available: Set<String>) throws -> SyncJSON {
        guard !selection.isEmpty, selection.isSubset(of: available) else { throw SyncFailure.changed }
        return ["library_restrictions_enabled": true, "allowed_library_ids": selection.sorted()]
    }

    private static func children(_ api: SyncProfilesAPI, draft: SyncProfiles) async throws -> [Child] {
        let result = try await api.transport.request("GET", "/api/v2/profiles", headers: api.headers)
        let page = result.mergeMap("page")
        guard page["has_more"] as? Bool != true, page.mergeText("next_cursor").isEmpty else { throw SyncFailure.changed }
        return try waiting(in: result.syncObjects("items"), draft: draft)
    }

    @MainActor static func load(store: SyncStore, target: SyncAccount, pin: String) async throws -> Self {
        try await store.refreshIfAvailable()
        guard let current = store.verifiedAccounts.first(where: {
            $0.id == target.id && $0.join == target.join && $0.consent == true
        }) else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(current)
        let draft = try await api.read(store.profileList())
        let auth = try await api.verifyMain(draft, pin: pin)
        let children = try await children(api, draft: draft)
        SyncLibraryReminders.shared.set(current, waiting: !children.isEmpty)
        let result = try await api.transport.request("GET", "/api/v2/user/libraries", headers: auth)
        let libraries = try HTTPClient.makeJSONDecoder().decode(APIv2CatalogReadCollection<APIv2UserLibrary>.self,
                                                                  from: result.syncData).completeItems()
        return Self(children: children, libraries: libraries, api: api, auth: auth)
    }

    @MainActor func save(store: SyncStore, child: Child, selected: Set<String>) async throws {
        let body = try Self.body(selected, available: Set(libraries.map(\.id)))
        try await store.refreshIfAvailable()
        guard let current = store.verifiedAccounts.first(where: {
            $0.id == api.target.id && $0.join == api.target.join && $0.consent == true
        }) else { throw SyncFailure.changed }
        let fresh = try await SyncProfilesAPI.connect(current)
        guard fresh.headers == api.headers else { throw SyncFailure.changed }
        let draft = try await fresh.read(store.profileList())
        guard draft.members.first?.localID == auth["X-Profile-Id"],
              try await Self.children(fresh, draft: draft).contains(child) else { throw SyncFailure.changed }
        try Task.checkCancellation()
        try await fresh.transport.request("PATCH", "/api/v2/profiles/\(child.local)", headers: auth, body: body)
        let pending = try await Self.children(fresh, draft: draft)
        SyncLibraryReminders.shared.set(current, waiting: !pending.isEmpty)
    }
}

struct SyncProfilesLibraries: View {
    let store: SyncStore
    let account: SyncAccount
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var pin = ""
    @State private var choice: SyncLibraryChoice?
    @State private var selected = [String: Set<String>]()
    @State private var failure: LocalizedStringResource?

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: account.displayLabel)
                if let choice {
                    if choice.libraries.isEmpty { Text(.newProfileLibrariesEmpty) }
                    ForEach(choice.children) { child in
                        Section {
                            ForEach(choice.libraries, id: \.id) { library in
                                Toggle(isOn: Binding(get: { selected[child.id]?.contains(library.id) == true }, set: { enabled in
                                    if enabled { selected[child.id, default: []].insert(library.id) }
                                    else { selected[child.id]?.remove(library.id) }
                                })) { Text(verbatim: library.name) }
                            }
                            Button(.commonSave) {
                                perform {
                                    try await choice.save(store: store, child: child, selected: selected[child.id] ?? [])
                                    dismiss()
                                }
                            }
                            .disabled(selected[child.id]?.isEmpty != false)
                        } header: { Text(verbatim: child.name) }
                    }
                } else {
                    Text(.siloSyncProfileWaitingLibraries)
                    SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin)
                    Button(.newProfileErrorLibraryTitle) {
                        perform {
                            let loaded = try await SyncLibraryChoice.load(store: store, target: account, pin: pin)
                            if loaded.children.isEmpty { dismiss() }
                            else { choice = loaded }
                        }
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                if store.busy { ProgressView() }
            }
            .disabled(store.busy)
            .navigationTitle(.newProfileAllowed)
            .formStyle(.grouped)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() }.disabled(store.busy) } }
        }
        .privacySensitive()
        .interactiveDismissDisabled(store.busy)
        .onChange(of: phase) { _, phase in
            if phase == .background { pin = ""; choice = nil; dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 520)
        #endif
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            await store.run {
                failure = nil
                defer { pin = "" }
                do { try await action() }
                catch {
                    choice = nil
                    selected = [:]
                    failure = SyncSettings.error(error as? SyncFailure)
                    throw CancellationError()
                }
            }
        }
    }
}
#endif
