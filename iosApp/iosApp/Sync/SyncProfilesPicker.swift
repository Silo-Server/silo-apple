#if !os(tvOS)
import SwiftUI

/// Groups exist only while this authenticated list is open. A local profile
/// remains scoped to its own account, even if another profile has the same name.
struct SyncProfilesFace: Identifiable {
    struct AccountLink: Identifiable {
        let target: SyncAccount
        let local: String
        let protected: Bool
        var id: String { target.id }
    }

    let id: String
    let name: String
    let picture: String
    let shared: String?
    var links: [AccountLink]

    static func grouped(_ drafts: [SyncProfiles]) -> [Self] {
        var faces = [Self]()
        for draft in drafts where draft.account.consent == true && draft.active && !draft.disconnect {
            for row in draft.members + draft.locals {
                let shared = row.sharedID.isEmpty ? nil : row.sharedID
                if let shared {
                    guard draft.selection.contains(shared), !draft.hidden.contains(shared),
                          let sharedItem = draft.items.first(where: { $0.sharedID == shared }),
                          !sharedItem.requiresPINRecovery || row["has_pin"] as? Bool == true,
                          draft.matches[shared] == nil || draft.matches[shared] == row.localID else { continue }
                }
                let id = shared ?? "local/\(draft.account.id)/\(row.localID)"
                let link = AccountLink(target: draft.account, local: row.localID, protected: row["has_pin"] as? Bool == true)
                if let i = faces.firstIndex(where: { $0.id == id }) {
                    faces[i].links.append(link)
                } else {
                    let item = draft.items.first { $0.sharedID == shared }
                    faces.append(Self(id: id, name: item?.profileName ?? row.profileName,
                                      picture: item?["picture"] as? String ?? "", shared: shared, links: [link]))
                }
            }
        }
        return faces
    }
}

struct SyncProfilesPicker: View {
    let store: SyncStore
    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var showing = false
    @State private var libraries: SyncAccount?
    @State private var faces = [SyncProfilesFace]()
    @State private var unavailable = [String]()
    @State private var selected: SyncProfilesFace?
    @State private var pin = ""
    @State private var error: LocalizedStringResource?

    var body: some View {
        let waiting = store.verifiedAccounts.filter { $0.consent == true && SyncLibraryReminders.shared.contains($0) }
        if !waiting.isEmpty {
            Section {
                ForEach(waiting) { target in
                    Button { libraries = target } label: {
                        Label { Text(verbatim: target.displayLabel) } icon: { Image(systemName: "books.vertical") }
                    }
                }
            } header: { Text(.siloSyncProfileLibraries) } footer: { Text(.siloSyncProfileWaitingLibraries) }
            .sheet(item: $libraries) { target in SyncProfilesLibraries(store: store, account: target) }
        }
        if let router, store.verifiedAccounts.contains(where: { $0.consent == true }) {
            Button(.accountProfiles) { showing = true }
                .sheet(isPresented: $showing, onDismiss: { pin = ""; selected = nil; faces = [] }) {
                    NavigationStack {
                        Form {
                            if let selected {
                                Text(verbatim: selected.name)
                                if selected.links.contains(where: { $0.protected }) {
                                    Text(.siloSyncProfilePINWarning)
                                    SecureField(AppLanguage.string(.pinPrompt), text: $pin)
                                }
                                ForEach(selected.links) { link in
                                    Button {
                                        Task { await open(link, face: selected, router: router) }
                                    } label: {
                                        Text(verbatim: link.target.displayLabel)
                                    }
                                    .disabled(link.protected && !SyncProfiles.validPIN(pin))
                                }
                            } else {
                                ForEach(faces) { face in
                                    Button { selected = face } label: {
                                        HStack {
                                            ProfileAvatarView(avatar: face.picture.hasPrefix("preset:") ? face.picture : nil,
                                                              name: face.name, size: 42)
                                            Text(verbatim: face.name)
                                            if face.shared == nil, let target = face.links.first?.target {
                                                Text(verbatim: target.displayLabel).foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                            if !unavailable.isEmpty {
                                Section(.siloSyncProfileOffline) {
                                    ForEach(unavailable.indices, id: \.self) { Text(verbatim: unavailable[$0]) }
                                }
                            }
                            if let error { Text(error).foregroundStyle(.red) }
                            if store.busy { ProgressView() }
                        }
                        .disabled(store.busy)
                        .formStyle(.grouped)
                        .navigationTitle(.accountProfiles)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(.commonCancel) {
                                    if selected == nil { showing = false }
                                    else { selected = nil; pin = ""; error = nil }
                                }
                                .disabled(store.busy)
                            }
                        }
                    }
                    .privacySensitive()
                    .interactiveDismissDisabled(store.busy)
                    .onChange(of: phase) { _, value in if value == .background { pin = ""; showing = false } }
                    .task { await load() }
                    #if os(macOS)
                    .frame(minWidth: 420, minHeight: 480)
                    #endif
                }
        }
    }

    private func load() async {
        unavailable = []
        error = nil
        await store.run {
            do {
                try await store.refreshIfAvailable()
                let list = try store.profileList()
                var drafts = [SyncProfiles]()
                for target in store.verifiedAccounts where target.consent == true {
                    do {
                        let api = try await SyncProfilesAPI.connect(target)
                        drafts.append(try await api.read(list))
                    } catch { unavailable.append(target.displayLabel) }
                }
                faces = SyncProfilesFace.grouped(drafts)
            } catch { self.error = SyncSettings.error(error as? SyncFailure); throw CancellationError() }
        }
    }

    private func open(_ link: SyncProfilesFace.AccountLink, face: SyncProfilesFace, router: AppRouter) async {
        let digits = pin
        pin = ""
        await store.run {
            do {
                try await store.refreshIfAvailable()
                let list = try store.profileList()
                guard let account = try AccountStore.shared.accounts().first(where: {
                    $0.isSignedIn && link.target.contains($0.origin) && $0.serverUserId == link.target.account
                }) else { throw SyncFailure.changed }
                let api = try await checked(link, face: face, list: list)
                guard api.headers["Authorization"] == account.accessToken.map({ "Bearer " + $0 }) else { throw SyncFailure.changed }
                if AuthService.shared.openAccount?.localAccountId != account.localAccountId {
                    try await router.openAccount(account.localAccountId, onServer: account.serverId)
                }
                guard AuthService.shared.openAccount?.localAccountId == account.localAccountId else { throw SyncFailure.changed }
                try await AuthService.shared.selectProfile(profileId: link.local, pin: link.protected ? digits : nil,
                                                          requiresPIN: link.protected)
                showing = false
                dismiss()
                router.resetToHome()
                // Only a successful unlock authorizes trying the same PIN on
                // another selected member. Each server makes its own decision.
                if link.protected && face.shared != nil {
                    for other in face.links where other.id != link.id && other.protected {
                        guard let reader = try? await checked(other, face: face, list: list) else { continue }
                        _ = try? await reader.verify(other.local, pin: digits)
                    }
                }
            } catch {
                self.error = error is SyncFailure ? SyncSettings.error(error as? SyncFailure) : .pinErrorIncorrectTryAgain
                throw CancellationError()
            }
        }
    }

    private func checked(_ link: SyncProfilesFace.AccountLink, face: SyncProfilesFace, list: SyncJSON) async throws -> SyncProfilesAPI {
        guard let target = store.verifiedAccounts.first(where: { $0.id == link.id && $0.join == link.target.join && $0.consent == true })
        else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(target)
        let draft = try await api.read(list)
        guard SyncProfilesFace.grouped([draft]).contains(where: {
            $0.id == face.id && $0.links.first?.local == link.local && $0.links.first?.protected == link.protected
        }) else { throw SyncFailure.changed }
        return api
    }
}

extension SyncStore {
    func profileWake() async -> Bool {
        guard !Task.isCancelled, !busy, (try? load()) != nil, enabled else { return false }
        let before = vault?.listBytes
        await run {
            do {
                try await reconcile()
            } catch { throw CancellationError() }
        }
        return before != vault?.listBytes
    }
}
#endif
