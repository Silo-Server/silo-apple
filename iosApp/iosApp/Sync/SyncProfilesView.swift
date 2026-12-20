#if !os(tvOS)
import SwiftUI

struct SyncProfilesEditor: View {
    let store: SyncStore
    let account: SyncAccount
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var review: SyncProfiles?
    @State private var pin = ""
    @State private var detach = false
    @State private var deletion: SyncProfilesDeletion?
    @State private var typed = ""
    @State private var retryAt: Date?
    @State private var failure: LocalizedStringResource?

    private var current: SyncAccount {
        store.accounts.first { $0.id == account.id && $0.join == account.join } ?? account
    }

    var body: some View {
        NavigationStack {
            Form {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: store.profileLabel(current)).font(.headline)
                    if deletion == nil {
                        if current.consent == true {
                            let others = store.accounts.filter { $0.id != current.id && $0.consent == true }
                            if !others.isEmpty {
                                Text(.siloSyncSharingParticipating).font(.subheadline).foregroundStyle(.secondary)
                                ForEach(others) { other in
                                    Text(verbatim: store.profileLabel(other)).foregroundStyle(.secondary)
                                }
                            }
                        } else if !store.profileHasPendingEdits(current) {
                            Text(.siloSyncProfileChoice).foregroundStyle(.secondary)
                        }
                    }
                }
                if let deletion {
                    deletionForm(deletion)
                } else {
                    let pendingEdit = store.profileHasPendingEdits(current)
                    let retryDelivery = current.consent == true && SyncProfileAttention.shared.contains(current)
                    if pendingEdit || retryDelivery {
                        Text(.siloSyncProfilePending).foregroundStyle(.secondary)
                    }
                    if pendingEdit {
                        mainPIN
                        Button(.siloSyncRefresh) {
                            perform { try await store.retryProfiles(current, pin: pin); dismiss() }
                        }
                    } else if let draft = Binding($review) {
                        SyncProfilesForm(store: store, draft: draft) { id in
                            perform {
                                typed = ""
                                deletion = try await store.deletionReview(id)
                            }
                        }
                        mainPIN
                        actions(draft.wrappedValue)
                    } else {
                        Button {
                            perform {
                                var choice = try await store.profileReview(current)
                                choice.preparePersonalReview()
                                review = choice
                            }
                        } label: {
                            Text(.siloSyncProfileReview)
                        }
                    }
                    if current.consent == true {
                        if review == nil && !pendingEdit {
                            mainPIN
                            if retryDelivery {
                                Button(.commonRetry) {
                                    perform { try await store.retryProfiles(current, pin: pin); dismiss() }
                                }
                            }
                        }
                        Section {
                            Button(.siloSyncProfileSeparateThat) { detach = true }
                        } footer: { Text(.siloSyncProfileDetach) }
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                if store.busy { ProgressView() }
            }
            .disabled(store.busy || retryAt != nil)
            .formStyle(.grouped)
            .navigationTitle(current.consent == true ? LocalizedStringResource.siloSyncSharingManage : .siloSyncSharingAdvanced)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) {
                        if deletion != nil { typed = ""; deletion = nil }
                        else { dismiss() }
                    }
                    .disabled(store.busy)
                    .keyboardShortcut(.cancelAction)
                }
            }
            .confirmationDialog(.siloSyncProfileDetach, isPresented: $detach, titleVisibility: .visible) {
                Button(.siloSyncProfileSeparate, role: .destructive) { separate() }
                Button(.commonCancel, role: .cancel) {}
            }
        }
        .privacySensitive()
        .task(id: retryAt) {
            guard let until = retryAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
            if retryAt == until { retryAt = nil; failure = nil }
        }
        .interactiveDismissDisabled(store.busy)
        .onChange(of: phase) { _, phase in
            if phase == .background { pin = ""; review = nil; deletion = nil; dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 520)
        #endif
    }

    private var mainPIN: some View {
        VStack(alignment: .leading) {
            SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: Binding(
                get: { pin }, set: { pin = ProfilePIN.sanitized($0) }))
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Text(.pinForgot).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func separate() {
        perform {
            try await store.chooseSeparate(current, pin: pin)
            dismiss()
        }
    }

    @ViewBuilder private func actions(_ draft: SyncProfiles) -> some View {
        if draft.disconnect || !draft.pending.isEmpty {
            Text(.siloSyncProfilePending)
            Button(.siloSyncRefresh) { perform { try await store.retryProfiles(current, pin: pin); dismiss() } }
        } else if draft.needsEditDecision {
            if draft.deleted.isEmpty {
                Button(.siloSyncProfileUseEverywhere) { save(draft, accept: true) }
            }
            Button(.siloSyncProfileUndoHere) { save(draft, accept: false) }
        } else {
            Button(.siloSyncProfileUse) { save(draft, accept: false) }
        }
    }

    private func save(_ draft: SyncProfiles, accept: Bool) {
        perform {
            try await store.applyProfiles(draft, pin: pin, accept: accept)
            dismiss()
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            await store.run {
                failure = nil
                do { try await operation() }
                catch {
                    switch error as? SyncFailure {
                    case .changed, .server(409), .server(412): failure = .siloSyncProfileConflict
                    case .server(422): failure = .siloSyncProfileLimit
                    case .unavailable: failure = .siloSyncProfilePending
                    case .profilePINRequired where review?.items.contains(where: { $0.requiresPINRecovery }) == true:
                        failure = .siloSyncProfileRecoverPIN
                    default: failure = SyncSettings.error(error as? SyncFailure)
                    }
                    if let error = error as? ProfileTransitionError, case .pinLockedOut(let delay) = error {
                        if let delay, delay > 0, delay <= 86_400 {
                            retryAt = Date().addingTimeInterval(delay)
                            let minutes = Int((delay / 60).rounded(.up))
                            failure = .pinLockoutMinutes(count: minutes, LocaleFormat.integer(minutes))
                        } else { failure = .pinLockoutLater }
                    }
                    review = nil
                    deletion = nil
                    typed = ""
                    pin = ""
                    throw CancellationError()
                }
            }
        }
    }

    @ViewBuilder private func deletionForm(_ scope: SyncProfilesDeletion) -> some View {
        Section {
            HStack {
                ProfileAvatarView(avatar: scope.picture.hasPrefix("preset:") ? scope.picture : nil,
                                  imageUrl: scope.avatarURL, name: scope.name, size: 52)
                Text(verbatim: scope.name)
            }
            LabeledContent { Text(verbatim: String(Set(scope.destinations.map(\.server)).count)) } label: { Text(.siloSyncProfileServerCount) }
            ForEach(scope.destinations) { destination in
                Text(verbatim: destination.label)
                if destination.offline { Text(.siloSyncProfileOffline) }
                if destination.removed { Text(.siloSyncProfileRemoved) }
            }
        }
        Text(.siloSyncProfileWarning)
        mainPIN
        TextField(AppLanguage.string(.siloSyncProfileTypeName), text: $typed).autocorrectionDisabled()
        Button(role: .destructive) {
            perform {
                try await store.eraseProfile(scope, typed: typed, target: current, pin: pin)
                dismiss()
            }
        } label: {
            Text(.siloSyncProfileRemove) + Text(verbatim: " · " + scope.name + " · " + String(Set(scope.destinations.map(\.server)).count))
        }
        .disabled(!scope.confirmed(typed))
    }
}

private extension Dictionary where Key == String, Value == Any {
    var profileField: String { self["field"] as? String ?? "" }
    var displayProfileValue: String {
        guard let value = self["value"],
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        else { return "—" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct SyncProfilePicture: View {
    let profile: SyncJSON
    let upload: Data?
    let size: CGFloat

    private var image: Image? {
        guard let upload else { return nil }
        #if os(iOS)
        return UIImage(data: upload).map { Image(uiImage: $0) }
        #else
        return NSImage(data: upload).map { Image(nsImage: $0) }
        #endif
    }

    var body: some View {
        let reference = profile.mergeText("picture")
        if reference.hasPrefix("sha256:") {
            if let image {
                image.resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
                    .accessibilityLabel(Text(.siloSyncProfilePhoto))
            } else {
                Label(.requestsShortUnavailable, systemImage: "photo.badge.exclamationmark")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            ProfileAvatarView(avatar: reference.hasPrefix("preset:") ? reference : nil,
                              name: profile.profileName, size: size)
        }
    }
}

private struct SyncProfileComparison: View {
    let store: SyncStore
    let revision: Int
    let account: SyncAccount
    let epoch: UUID?
    let saved: SyncJSON
    let member: SyncJSON
    @State private var previous: Data?
    @State private var picture: Data?

    var body: some View {
        HStack {
            SyncProfilePicture(profile: saved, upload: previous, size: 38)
                .task(id: saved.mergeText("picture")) {
                    previous = nil
                    let bytes = await store.savedPreview(saved, excluding: account, revision: revision)
                    if !Task.isCancelled { previous = bytes }
                }
            Image(systemName: "arrow.right")
            SyncProfilePicture(profile: member, upload: picture, size: 38)
        }
        .accessibilityElement(children: .combine)
        .task(id: member.mergeText("picture")) {
            picture = nil
            guard member.mergeText("picture").hasPrefix("sha256:"), let epoch,
                  let api = try? await SyncProfilesAPI.connect(account), api.loginEpoch == epoch,
                  let bytes = await api.preview(member), !Task.isCancelled else { return }
            picture = bytes
        }
    }
}

struct SyncProfilesForm: View {
    let store: SyncStore
    @Binding var draft: SyncProfiles
    let erase: (String) -> Void

    private func toggle(_ key: WritableKeyPath<SyncProfiles, Set<String>>, _ id: String) -> Binding<Bool> {
        Binding(get: { draft[keyPath: key].contains(id) }, set: { enabled in
            if enabled { draft[keyPath: key].insert(id) }
            else { draft[keyPath: key].remove(id) }
        })
    }

    private var valid: Bool {
        var copy = draft
        do { try copy.prepareChoice(); return true }
        catch SyncFailure.profilePINRequired { return true }
        catch { return false }
    }

    var body: some View {
        Text(.siloSyncProfilePINWarning)
        if let available = draft.available {
            LabeledContent { Text(verbatim: String(available)) } label: { Text(.siloSyncProfileCapacity) }
        }
        if !draft.skippedSettings.isEmpty || !draft.hidden.isEmpty || (draft.held["overrides"] as? [SyncJSON])?.isEmpty == false {
            Text(.siloSyncProfileOwner)
        }
        if !valid { Text(.siloSyncProfileLimit).foregroundStyle(.secondary) }
        Toggle(.siloSyncProfileAll, isOn: $draft.followAll)
            .onChange(of: draft.followAll) { _, all in
                if all { draft.selection = Set(draft.items.map(\.sharedID)) }
            }
        ForEach(draft.items.indices, id: \.self) { i in
            profile(i, id: draft.items[i].sharedID)
        }
        Section(.siloSyncProfileBring) {
            ForEach(draft.locals.filter { $0["is_primary"] as? Bool == false }, id: \.localID) { local in
                Toggle(isOn: toggle(\.bringing, local.localID)) { Text(verbatim: local.profileName) }
                    .disabled(draft.matches.contains { draft.selection.contains($0.key) && $0.value == local.localID })
            }
        }
    }

    @ViewBuilder private func profile(_ i: Int, id: String) -> some View {
        let member = draft.members.first { $0.sharedID == id }
        let name = draft.items[i].profileName
        Section {
            Toggle(isOn: toggle(\.selection, id)) { Text(verbatim: name) }
                .disabled(i == 0 || draft.hidden.contains(id))
                .onChange(of: draft.selection.contains(id)) { _, selected in if !selected { draft.followAll = false } }
            if let matched = draft.locals.first(where: { $0.localID == draft.matches[id] }),
               matched["has_pin"] as? Bool == true {
                Label(.siloSyncProfilePINWarning, systemImage: "lock.fill")
            }
            if draft.deleted.contains(id) { Text(.siloSyncProfileRemoved) }
            if let member, !member.profileChanges.isEmpty {
                Text(.siloSyncProfileChanges)
                Text(verbatim: member.profileName)
                if member.profileChanges.contains("picture") {
                    SyncProfileComparison(store: store, revision: draft.revision, account: draft.account,
                                          epoch: draft.loginEpoch, saved: draft.items[i], member: member)
                }
                ForEach(member.profileChanges.filter { $0.hasPrefix("settings.") }, id: \.self) { change in
                    let key = String(change.dropFirst(9))
                    if !draft.excluded.contains(key) {
                        let before = draft.items[i].mergeMap("settings").mergeText(key)
                        let after = member.mergeMap("_setting_texts").mergeText(key)
                        LabeledContent {
                            Text(verbatim: before + " → " + after)
                        } label: {
                            Text(verbatim: AppLanguage.serverText(key, key: "settingsManifest.\(key).label"))
                        }
                    }
                }
                if member.profileChanges.contains("pin") {
                    if member["has_pin"] as? Bool == true { Text(.siloSyncProfileNewPIN) }
                    else { Text(.siloSyncProfileClearPIN) }
                }
                if member.profileChanges.contains("is_child") {
                    Label(.newProfileChild, systemImage: member["is_child"] as? Bool == true ? "checkmark" : "xmark")
                }
                if member.profileChanges.contains("requests_blocked") {
                    Label(.newProfileRequestsAllowed, systemImage: member["requests_blocked"] as? Bool == true ? "xmark" : "checkmark")
                }
                if member.profileChanges.contains("max_content_rating") || member.profileChanges.contains("max_advisory_age") ||
                    member.profileChanges.contains("require_advisory_age") {
                    let rating = member["max_content_rating"] as? String ?? ""
                    let age = (member["max_advisory_age"] as? Int).map { String($0) + "+" } ?? "—"
                    LabeledContent { Text(verbatim: rating + " · " + age) } label: { Text(.newProfileRating) }
                }
            }
            if draft.selection.contains(id) && !draft.hidden.contains(id) {
                if !draft.ownerValues(id).isEmpty {
                    DisclosureGroup(.siloSyncProfileOwner) {
                        ForEach(draft.ownerValues(id), id: \.profileField) { row in
                            Toggle(isOn: toggle(\.adoptOverrides, id + "/" + row.profileField)) {
                                Text(.siloSyncProfileAdopt)
                                Text(verbatim: row.profileField + " · " + row.displayProfileValue)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if member == nil && i != 0 {
                    Picker(.siloSyncProfileMatch, selection: Binding(get: { draft.matches[id] ?? "" },
                                                                      set: { draft.changeMatch(id, to: $0.isEmpty ? nil : $0) })) {
                        Text(.siloSyncProfileNew).tag("")
                        ForEach(draft.locals.filter { $0["is_primary"] as? Bool == false }, id: \.localID) { local in
                            Text(verbatim: local.profileName).tag(local.localID)
                        }
                    }
                } else if let local = member ?? draft.locals.first(where: { $0["is_primary"] as? Bool == true }) {
                    LabeledContent { Text(verbatim: local.profileName) } label: { Text(.siloSyncProfileMatch) }
                }
                TextField(AppLanguage.string(.newProfileName), text: Binding(get: { name },
                    set: { draft.items[i].markProfile("name", $0) }))
                let recovery = draft.items[i].requiresPINRecovery
                let source = draft.recoverySource(id)
                if recovery { Text(.siloSyncProfileRecoverPIN).foregroundStyle(.secondary) }
                if !recovery || (source != nil && i > 0) {
                    SecureField(AppLanguage.string(recovery ? .siloSyncProfileCurrentPIN : .siloSyncProfileNewPIN),
                                text: Binding(get: { draft.newPIN[id] ?? "" }, set: { draft.newPIN[id] = $0 }))
                        .disabled(draft.clearPIN.contains(id))
                }
                if !recovery || source != nil || member?.profileChanges.contains("pin") == true {
                    Toggle(.siloSyncProfileClearPIN, isOn: toggle(\.clearPIN, id))
                }
                if i > 0 {
                    Toggle(.newProfileChild, isOn: Binding(get: { draft.items[i]["is_child"] as? Bool == true },
                                                            set: { draft.items[i].markProfile("is_child", $0) }))
                    if draft.items[i]["is_child"] as? Bool == true {
                        Text(.siloSyncProfileLibraries)
                        TextField(AppLanguage.string(.newProfileRating), text: Binding(
                            get: { draft.items[i]["max_content_rating"] as? String ?? "" },
                            set: { draft.items[i].markProfile("max_content_rating", $0) }))
                    }
                    Toggle(.newProfileRequestsAllowed, isOn: Binding(
                        get: { draft.items[i]["requests_blocked"] as? Bool != true },
                        set: { draft.items[i].markProfile("requests_blocked", !$0) }))
                    if i > 1 { Button(.siloSyncProfileEarlier) { draft.items.swapAt(i, i - 1) } }
                    if i + 1 < draft.items.count { Button(.siloSyncProfileLater) { draft.items.swapAt(i, i + 1) } }
                    if draft.account.consent == true && (member != nil || draft.deleted.contains(id)) {
                        Button(.siloSyncProfileRemove, role: .destructive) { erase(id) }
                    }
                }
            }
        }
    }
}
#endif
