#if !os(tvOS)
import SwiftUI

/// Groups exist only while this authenticated list is open. A local profile
/// remains scoped to its own account, even if another profile has the same name.
struct SyncProfilesFace: Identifiable {
    struct AccountLink: Identifiable {
        let target: SyncAccount
        let local: String
        let protected: Bool
        let epoch: UUID?
        var id: String { target.id }
    }

    let id: String
    let name: String
    let picture: String
    let shared: String?
    var links: [AccountLink]

    // The PIN warning and the account buttons describe this snapshot. A
    // later read can remove a recipient but cannot add one to this attempt.
    func additionalRecipients(after chosen: AccountLink) -> [AccountLink] {
        guard shared != nil, chosen.protected, links.contains(where: { $0.id == chosen.id }) else { return [] }
        return links.filter { $0.id != chosen.id && $0.protected }
    }

    func stillParticipates(_ shown: AccountLink, in current: SyncProfiles) -> Bool {
        guard let epoch = shown.epoch, current.loginEpoch == epoch,
              current.account.id == shown.id, current.account.join == shown.target.join,
              current.account.displayLabel == shown.target.displayLabel,
              current.account.person == shown.target.person else { return false }
        return Self.grouped([current]).contains {
            $0.id == id && $0.shared == shared && $0.name == name &&
                $0.links.first?.local == shown.local && $0.links.first?.protected == shown.protected
        }
    }

    static func grouped(_ drafts: [SyncProfiles]) -> [Self] {
        var faces = [Self]()
        for draft in drafts where draft.account.consent == true && draft.active && !draft.disconnect {
            for row in draft.members + draft.locals {
                let shared = row.sharedID.isEmpty ? nil : row.sharedID
                if let shared {
                    guard draft.members.contains(where: { $0.sharedID == shared && $0.localID == row.localID }),
                          draft.selection.contains(shared), !draft.hidden.contains(shared),
                          !draft.deleted.contains(shared), draft.pending[shared] == nil,
                          let sharedItem = draft.items.first(where: { $0.sharedID == shared }),
                          !sharedItem.requiresPINRecovery || row["has_pin"] as? Bool == true,
                          draft.matches[shared] == nil || draft.matches[shared] == row.localID else { continue }
                }
                let id = shared ?? "local/\(draft.account.id)/\(row.localID)"
                let link = AccountLink(target: draft.account, local: row.localID,
                                       protected: row["has_pin"] as? Bool == true, epoch: draft.loginEpoch)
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
                        Label { Text(verbatim: store.profileLabel(target)) } icon: { Image(systemName: "books.vertical") }
                    }
                }
            } header: { Text(.siloSyncProfileLibraries) } footer: { Text(.siloSyncProfileWaitingLibraries) }
            .sheet(item: $libraries) { target in SyncProfilesLibraries(store: store, account: target) }
        }
        if let router, store.verifiedAccounts.contains(where: { $0.consent == true }) {
            Button(.menuSwitchProfile, systemImage: "person.crop.circle") { showing = true }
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
                                        Text(verbatim: store.profileLabel(link.target))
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
                                                Text(verbatim: store.profileLabel(target)).foregroundStyle(.secondary)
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
                        .navigationTitle(.menuSwitchProfile)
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
                    } catch { unavailable.append(store.profileLabel(target)) }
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
                guard let opened = AuthService.shared.openAccount, opened.localAccountId == account.localAccountId,
                      opened.epoch == link.epoch, opened.serverId == account.serverId else { throw SyncFailure.changed }
                try await AuthService.shared.selectProfile(profileId: link.local, pin: link.protected ? digits : nil,
                                                          requiresPIN: link.protected)
                showing = false
                dismiss()
                router.resetToHome()
                let revision = TokenStore.shared.selectionRevision
                for other in face.additionalRecipients(after: link) {
                    guard !Task.isCancelled, revision == TokenStore.shared.selectionRevision,
                          AuthService.shared.openAccount?.epoch == link.epoch,
                          AuthService.shared.profileId == link.local else { break }
                    guard let reader = try? await checked(other, face: face, list: list),
                          revision == TokenStore.shared.selectionRevision else { continue }
                    _ = try? await reader.verify(other.local, pin: digits)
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
        guard !Task.isCancelled, face.stillParticipates(link, in: draft),
              let current = store.verifiedAccounts.first(where: { $0.id == link.id && $0.join == link.target.join }),
              try store.profileList().profileAccount(current).syncData == draft.entry.syncData,
              try AccountStore.shared.accounts().contains(where: {
                  $0.isSignedIn && $0.epoch == link.epoch && $0.serverUserId == current.account &&
                      current.contains($0.origin) && $0.accessToken.map({ "Bearer " + $0 }) == api.headers["Authorization"]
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
