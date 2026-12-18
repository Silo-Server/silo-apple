#if !os(tvOS)
import SwiftUI

/// The Home entry reveals no account details until the normal Settings unlock.
struct SyncProfileReviewEntry: View {
    @Environment(AppRouter.self) private var router
    @State private var showing = false
    private let store = SyncStore.shared

    private var eligible: Bool {
        guard store.enabled, router.canOpenSyncAccount,
              let profile = CurrentProfileStore.shared.freshProfile, !profile.isChild, profile.isPrimary,
              AuthService.shared.profileId == profile.id,
              let login = AuthService.shared.openAccount, login.tvOwner == nil,
              let pair = SyncProfileSuggestion.candidate(in: store.verifiedAccounts) else { return false }
        return [pair.source, pair.target].contains { SyncProfilesAPI.matches(login, target: $0, expectedLogin: nil) }
    }

    var body: some View {
        Group {
            if showing || eligible {
                Button(.siloSyncProfileReview, systemImage: "person.2") { showing = true }
                    .buttonStyle(.bordered)
                    .disabled(store.busy)
            }
        }
        .sheet(isPresented: $showing) { SyncSettings(destination: .profiles) }
    }
}

struct SyncProfilesOverview: View {
    let store: SyncStore
    @State private var review: Review?

    private struct Review: Identifiable {
        let target: SyncAccount
        var suggestion: SyncProfileSuggestion?
        var id: String { target.id }
    }

    var body: some View {
        let accounts = store.accounts
        let verified = accounts.filter { store.vault?.unverified?[$0.id] != $0.join }
        return Form {
            if let pair = SyncProfileSuggestion.candidate(in: verified) {
                Section {
                    Text(.siloSyncProfileSuggest).font(.headline)
                    ForEach([pair.source, pair.target]) { account in
                        SyncAccountLine(identity: .init(member: account), symbol: "person.crop.circle", color: .accentColor)
                    }
                    Text(.siloSyncProfileOwnership).foregroundStyle(.secondary)
                    Button(.siloSyncProfileSuggestReview) {
                        SyncProfileAttention.shared.dismiss(pair)
                        review = .init(target: pair.target, suggestion: pair)
                    }
                    Button(.siloSyncProfileSuggestDecline) { SyncProfileAttention.shared.dismiss(pair) }
                }
            }
            Section {
                ForEach(accounts) { account in
                    let canReview = verified.contains { $0.id == account.id && $0.join == account.join }
                    Button { review = .init(target: account) } label: {
                        HStack {
                            SyncAccountLine(identity: .init(member: account), symbol: "person.2", color: .accentColor)
                            if !canReview || SyncProfileAttention.shared.contains(account) {
                                Text(.siloSyncAttention).foregroundStyle(.orange)
                            } else if account.consent == true { Text(.siloSyncProfilesShared) }
                            else { Text(.siloSyncProfilesSeparate).foregroundStyle(.secondary) }
                        }
                    }.disabled(!canReview)
                }
            } header: { Text(.siloSyncAccounts) } footer: { Text(.siloSyncProfileLinkHelp) }
            SyncProfilesPicker(store: store)
        }
        .formStyle(.grouped)
        .privacySensitive()
        .disabled(store.busy)
        .sheet(item: $review) { item in
            SyncProfilesView(store: store, account: item.target, suggestion: item.suggestion)
        }
    }
}

struct SyncProfilesView: View {
    let store: SyncStore
    let account: SyncAccount
    var suggestion: SyncProfileSuggestion?
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: SyncProfileSuggestion?
    @State private var showEditor = false

    private var sources: [SyncAccount] {
        guard account.consent != true else { return [] }
        let others = store.verifiedAccounts.filter { $0.id != account.id }
        let linked = others.filter { $0.consent == true }
        return linked.isEmpty ? others.filter { $0.consent == nil } : linked
    }

    @ViewBuilder var body: some View {
        if showEditor || (sources.isEmpty && suggestion == nil && chosen == nil) {
            SyncProfilesEditor(store: store, account: account)
        } else if let pair = suggestion ?? chosen {
            SyncProfileLinkView(store: store, pair: pair, suggested: suggestion != nil, editor: { showEditor = true })
        } else {
            NavigationStack {
                Form {
                    Section {
                        Text(verbatim: account.displayLabel).font(.headline)
                        Text(.siloSyncManageProfilesOptional).foregroundStyle(.secondary)
                    }
                    Section(.siloSyncProfileChooseSource) {
                        ForEach(sources) { source in
                            Button { chosen = SyncProfileSuggestion(source: source, target: account) } label: {
                                SyncAccountLine(identity: .init(member: source), symbol: "person.crop.circle", color: .accentColor)
                            }
                        }
                    }
                    Section {
                        Button(.siloSyncProfileSeparate) { dismiss() }
                    } footer: { Text(.siloSyncProfileOwnership) }
                }
                .formStyle(.grouped)
                .navigationTitle(.accountProfiles)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } } }
            }
            .privacySensitive()
        }
    }
}

private struct SyncProfileLinkView: View {
    enum Step { case identity, verify, review, confirm, complete }
    let store: SyncStore
    let pair: SyncProfileSuggestion
    let suggested: Bool
    let editor: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var step = Step.identity
    @State private var draft: SyncProfileLink?
    @State private var proof = [String: [String: String]]()
    @State private var pins = [String: String]()
    @State private var chosenPIN = ""
    @State private var problem: LocalizedStringResource?
    @State private var retryAt: Date?
    @State private var work: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if let link = Binding($draft) {
                    switch step {
                    case .identity: identity(link)
                    case .verify: verification(link.wrappedValue)
                    case .review: comparison(link)
                    case .confirm: confirmation(link.wrappedValue)
                    case .complete:
                        Label(.siloSyncProfileLinkComplete, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(verbatim: pair.source.displayLabel)
                        Text(verbatim: pair.target.displayLabel)
                        Button(.commonDone) { dismiss() }
                    }
                }
                if let problem {
                    Text(problem).foregroundStyle(.red)
                    if draft == nil {
                        if store.accounts.contains(where: { $0.id == pair.target.id && $0.consent == true }) {
                            Button(.commonDone) { dismiss() }
                        } else {
                            Button(.commonRetry) { perform(load) }
                            Button(.siloSyncProfileReview, action: editor)
                        }
                    }
                }
                if store.busy { ProgressView() }
            }
            .disabled(store.busy || retryAt != nil)
            .formStyle(.grouped)
            .navigationTitle(.accountProfiles)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if step != .complete {
                        Button(.commonCancel) { clear(); dismiss() }.disabled(store.busy)
                    }
                }
            }
        }
        .privacySensitive()
        .interactiveDismissDisabled(store.busy)
        .task { await run(load) }
        .task(id: retryAt) {
            guard let until = retryAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
            if retryAt == until { retryAt = nil; problem = nil }
        }
        .onChange(of: phase) { _, next in if next == .background { clear(); dismiss() } }
        .onDisappear { clear() }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 520)
        #endif
    }

    private func load() async throws {
        let link = try await store.profileLink(pair, suggested: suggested)
        try Task.checkCancellation()
        draft = link
        step = .identity
    }

    private func clear() {
        work?.cancel()
        proof = [:]
        pins = [:]
        chosenPIN = ""
        draft = nil
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        work = Task { await run(operation) }
    }

    private func run(_ operation: @MainActor () async throws -> Void) async {
        await store.runWhenIdle {
            problem = nil
            do { try await operation() }
            catch is CancellationError { throw CancellationError() }
            catch {
                pins = [:]
                chosenPIN = ""
                if let error = error as? ProfileTransitionError, case .pinLockedOut(let delay) = error {
                    if let delay, delay > 0, delay <= 86_400 {
                        retryAt = Date().addingTimeInterval(delay)
                        let minutes = Int((delay / 60).rounded(.up))
                        problem = .pinLockoutMinutes(count: minutes, LocaleFormat.integer(minutes))
                    } else { problem = .pinLockoutLater }
                } else if error as? SyncFailure == .profilePINRequired {
                    problem = .pinErrorIncorrectTryAgain
                } else {
                    proof = [:]
                    draft = nil
                    switch error as? SyncFailure {
                    case .changed, .server(409), .server(412): problem = .siloSyncProfileConflict
                    case .server(422): problem = .siloSyncProfileLimit
                    case .unavailable: problem = .siloSyncProfilePending
                    default: problem = SyncSettings.error(error as? SyncFailure)
                    }
                }
                throw CancellationError()
            }
        }
    }

    @ViewBuilder private func identity(_ link: Binding<SyncProfileLink>) -> some View {
        let value = link.wrappedValue
        Text(.siloSyncProfileIdentity).font(.headline)
        Text(.siloSyncProfileOwnership).foregroundStyle(.secondary)
        if let profile = value.source.primary {
            Section { face(profile, subtitle: .siloSyncProfileMain) } header: { Text(verbatim: pair.source.displayLabel) }
        }
        Section {
            ForEach(value.target.locals, id: \.localID) { profile in
                let main = profile["is_primary"] as? Bool == true
                let child = profile["is_child"] as? Bool == true
                Button { link.confirmed.wrappedValue.toggle() } label: {
                    HStack {
                        face(profile, subtitle: child ? .siloSyncProfileChildDisabled :
                             main ? .siloSyncProfileMain : .siloSyncProfileSecondary)
                        Spacer()
                        Image(systemName: main && value.confirmed ? "checkmark.circle.fill" : "circle")
                    }
                }
                .disabled(!main || child)
                .accessibilityAddTraits(main && value.confirmed ? .isSelected : [])
            }
        } header: { Text(verbatim: pair.target.displayLabel) }
        Button(.siloSyncProfileReview) {
            if value.protected.isEmpty { perform { try await verify(value) } }
            else { step = .verify }
        }.disabled(!value.confirmed)
        Button(.siloSyncProfileSeparate) {
            SyncProfileAttention.shared.dismiss(pair)
            dismiss()
        }
    }

    private func face(_ profile: SyncJSON, subtitle: LocalizedStringResource) -> some View {
        HStack {
            let picture = profile.mergeText("picture")
            ProfileAvatarView(avatar: picture.hasPrefix("preset:") ? picture : nil, name: profile.profileName, size: 38)
            VStack(alignment: .leading) {
                Text(verbatim: profile.profileName)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func pinField(_ digits: Binding<String>) -> some View {
        SecureField(AppLanguage.string(.siloSyncProfileCurrentPIN),
                    text: Binding(get: { digits.wrappedValue },
                                  set: { digits.wrappedValue = ProfilePIN.sanitized($0) }))
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }

    @ViewBuilder private func verification(_ link: SyncProfileLink) -> some View {
        Text(.siloSyncProfileVerifyMain).font(.headline)
        ForEach(link.protected) { account in
            Section {
                pinField(Binding(get: { pins[account.id] ?? "" }, set: { pins[account.id] = $0 }))
            } header: { Text(verbatim: account.displayLabel) }
        }
        Text(.pinForgot).foregroundStyle(.secondary)
        Button(.siloSyncProfileReview) { perform { try await verify(link) } }
            .disabled(link.protected.contains { !SyncProfiles.validPIN(pins[$0.id] ?? "") })
    }

    private func verify(_ link: SyncProfileLink) async throws {
        let entered = pins
        pins = [:]
        var checked = [String: [String: String]]()
        for read in [link.source, link.target] {
            try Task.checkCancellation()
            checked[read.account.id] = try await store.verifyProfileLink(read, pin: entered[read.account.id] ?? "")
        }
        try Task.checkCancellation()
        proof = checked
        step = .review
    }

    @ViewBuilder private func comparison(_ link: Binding<SyncProfileLink>) -> some View {
        let value = link.wrappedValue
        Text(.siloSyncProfileReviewChanges).font(.headline)
        Section(.siloSyncProfileInclude) {
            if let main = value.source.items.first { face(main, subtitle: .siloSyncProfileMain) }
            ForEach(value.extras) { extra in
                Toggle(isOn: Binding(get: { link.wrappedValue.included.contains(extra.id) },
                                     set: { include in
                    if include { link.wrappedValue.included.insert(extra.id) }
                    else { link.wrappedValue.included.remove(extra.id) }
                })) { Text(verbatim: extra.name) }
            }
            if !value.fits { Text(.siloSyncProfileLimit).foregroundStyle(.red) }
        }
        if let from = value.source.items.first, let to = value.target.primary {
            ProfileValueReview(source: from, target: to, from: pair.source.displayLabel, to: pair.target.displayLabel,
                               excluded: value.target.excluded.union(value.source.excluded),
                               sourceAvatar: from["picture"] as? String == value.source.primary?["picture"] as? String
                                   ? value.sourceAvatar : nil, targetAvatar: value.targetAvatar)
        }
        if !value.protected.isEmpty {
            Section(.siloSyncProfilePinSource) {
                ForEach(value.protected) { account in
                    Button { link.pinSource.wrappedValue = account.id } label: {
                        Label {
                            Text(verbatim: account.displayLabel)
                        } icon: { Image(systemName: account.id == value.pinSource ? "checkmark.circle.fill" : "circle") }
                    }
                    .accessibilityAddTraits(account.id == value.pinSource ? .isSelected : [])
                }
                Text(.siloSyncProfilePinConfirm).foregroundStyle(.secondary)
                Text(.siloSyncProfilePINWarning).foregroundStyle(.secondary)
                ForEach(value.participants.filter { $0.id != pair.source.id }) { other in
                    Text(verbatim: other.displayLabel)
                }
            }
        }
        Button(.siloSyncProfileLink) {
            if value.protected.isEmpty { apply(value) } else { step = .confirm }
        }
        .disabled(!value.fits || (!value.protected.isEmpty && value.pinSource == nil))
    }

    @ViewBuilder private func confirmation(_ link: SyncProfileLink) -> some View {
        if let account = link.protected.first(where: { $0.id == link.pinSource }) {
            Section {
                Text(.siloSyncProfilePinConfirm)
                pinField($chosenPIN)
                Text(.pinForgot).foregroundStyle(.secondary)
            } header: { Text(verbatim: account.displayLabel) }
            Button(.siloSyncProfileVerifyApply) { apply(link) }.disabled(!SyncProfiles.validPIN(chosenPIN))
            Button(.commonBack) { chosenPIN = ""; step = .review }
        }
    }

    private func apply(_ link: SyncProfileLink) {
        perform {
            let digits = chosenPIN
            chosenPIN = ""
            try await store.linkProfiles(link, proof: proof, selectedPIN: digits)
            try Task.checkCancellation()
            proof = [:]
            step = .complete
        }
    }
}

/// The sealed list stores JSON text for settings. The server reports JSON
/// values. Compare the displays without persisting either form in preferences.
struct ProfileValueReview: View {
    let source: SyncJSON
    let target: SyncJSON
    let from: String
    let to: String
    let excluded: Set<String>
    let sourceAvatar: String?
    let targetAvatar: String?

    var body: some View {
        Section(.siloSyncProfileSourceValues) {
            Text(verbatim: from).font(.headline)
            profile(source, avatar: sourceAvatar, protected: source.mergeMap("pin")["clear"] as? Bool != true)
        }
        Section(.siloSyncProfileReplacedValues) {
            Text(verbatim: to).font(.headline)
            profile(target, avatar: targetAvatar, protected: target["has_pin"] as? Bool == true)
        }
        let settings = source["settings"] as? [String: String] ?? [:]
        let keys = settings.keys.filter { !excluded.contains($0) }.sorted()
        if !keys.isEmpty {
            DisclosureGroup(.siloSyncProfileSettings) {
                ForEach(keys, id: \.self) { key in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: AppLanguage.serverText(key, key: "settingsManifest.\(key).label"))
                            .font(.subheadline.weight(.medium))
                        Text(verbatim: from + " · " + value(settings[key]))
                        Text(verbatim: to + " · " + value(target.mergeMap("_setting_texts")[key] as? String))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        Text(.siloSyncProfileKeepLimits).foregroundStyle(.secondary)
    }

    @ViewBuilder private func profile(_ item: SyncJSON, avatar: String?, protected: Bool) -> some View {
        LabeledContent { Text(verbatim: item.profileName) } label: { Text(.newProfileName) }
        let picture = item.mergeText("picture")
        LabeledContent {
            if picture.isEmpty { Text(.siloSyncProfileNoPicture) }
            else if picture.hasPrefix("sha256:"), avatar == nil { Text(.siloSyncProfileOffline) }
            else {
                ProfileAvatarView(avatar: picture.hasPrefix("preset:") ? picture : nil,
                                  imageUrl: avatar, name: item.profileName, size: 38)
            }
        } label: { Text(.siloSyncProfilePhoto) }
        let rating = item.mergeText("max_content_rating")
        let age = (item["max_advisory_age"] as? Int).map { "\($0)+" } ?? ""
        let limits = [rating, age].filter { !$0.isEmpty }.joined(separator: " · ")
        LabeledContent {
            if limits.isEmpty { Text(.siloSyncProfileNotSet) } else { Text(verbatim: limits) }
        } label: { Text(.newProfileRating) }
        Label(.newProfileRequestsAllowed, systemImage: item["requests_blocked"] as? Bool == true ? "xmark" : "checkmark")
        if protected { Label(.siloSyncProfileProtected, systemImage: "lock.fill") }
    }

    private func value(_ text: String?) -> String {
        guard let text else { return AppLanguage.string(.siloSyncProfileNotSet) }
        guard !text.isEmpty else { return AppLanguage.string(.siloSyncProfileUseDefault) }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
        else { return AppLanguage.string(.siloSyncProfileNotSet) }
        return parsed as? String ?? SyncMerge.canonical(parsed)
    }
}
#endif
