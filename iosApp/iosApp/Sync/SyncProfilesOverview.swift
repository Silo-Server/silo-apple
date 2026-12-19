#if !os(tvOS)
import SwiftUI

extension SyncOverview {
    @MainActor func canShare(_ account: SyncAccount, store: SyncStore) -> Bool {
        servers.first { $0.id == account.server }?.states[account.id]?.usableHere == true &&
            !store.isLeavingProfile(account)
    }
}

extension SyncStore {
    func profileAction(_ account: SyncAccount) -> LocalizedStringResource {
        if profileNeedsAttention(account) { return .siloSyncSharingPending }
        if account.consent == true { return .siloSyncSharingManage }
        return accounts.count > 1 ? .siloSyncSharingLink : .siloSyncSharingAdvanced
    }

    func hasAmbiguousName(_ member: SyncAccount) -> Bool {
        let name = SyncAccountLabel(member: member).server
        return !member.address.isEmpty && accounts.contains {
            $0.server != member.server && SyncAccountLabel(member: $0).server == name
        }
    }

    func profileLabel(_ member: SyncAccount) -> String {
        hasAmbiguousName(member) ? member.displayLabel + " · " + member.address : member.displayLabel
    }
}

struct SyncProfilesOverview: View {
    let store: SyncStore
    let overview: SyncOverview
    @State private var source: SyncAccount?
    @State private var review: Review?
    @State private var linked = false

    private struct Review: Identifiable {
        let target: SyncAccount
        let source: SyncAccount?
        var id: String { target.id }
    }

    var body: some View {
        let accounts = store.accounts
        let shared = accounts.filter { $0.consent == true }
        let separate = accounts.filter { $0.consent != true }
        let candidates = store.firstProfileSources(overview: overview)
        let chosen = candidates.first { $0.id == source?.id && $0.join == source?.join }
        return Form {
            if linked && !shared.isEmpty {
                Label(.siloSyncProfileLinkComplete, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let chosen {
                Section(.siloSyncSharingKeep) {
                    Button { source = nil } label: {
                        ProfileAccountRow(store: store, account: chosen, action: .siloSyncChangeSelection)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(.siloSyncSharingIntro).fixedSize(horizontal: false, vertical: true)
            }
            if !shared.isEmpty {
                Section(.siloSyncSharingParticipating) {
                    ForEach(shared) { row($0) }
                }
            }
            if !separate.isEmpty {
                Section {
                    ForEach(separate.filter { $0.id != chosen?.id }) { account in
                        row(account, candidates: candidates, chosen: chosen)
                    }
                } header: {
                    if !shared.isEmpty { Text(.siloSyncProfilesSeparate) }
                    else if chosen != nil { Text(.siloSyncSharingChooseTarget) }
                    else if !candidates.isEmpty { Text(.siloSyncSharingSource) }
                } footer: {
                    if accounts.count == 1 { Text(.siloSyncSharingSolo) }
                }
            }
            SyncProfilesPicker(store: store)
        }
        .formStyle(.grouped)
        .privacySensitive()
        .disabled(store.busy)
        .sheet(item: $review) { selection in
            SyncProfilesView(store: store, account: selection.target, overview: overview, source: selection.source) {
                source = nil
                linked = true
            }
        }
    }

    @ViewBuilder private func row(_ account: SyncAccount, candidates: [SyncAccount] = [],
                                  chosen: SyncAccount? = nil) -> some View {
        if overview.canShare(account, store: store) {
            let selecting = candidates.contains { $0.id == account.id }
            Button {
                if !selecting || chosen != nil {
                    review = Review(target: account, source: chosen)
                } else if candidates.count == 2, let other = candidates.first(where: { $0.id != account.id }) {
                    review = Review(target: other, source: account)
                } else {
                    source = account
                }
            } label: {
                HStack {
                    ProfileAccountRow(store: store, account: account, action: selecting ? nil : store.profileAction(account))
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain)
        } else {
            let state = overview.servers.first { $0.id == account.server }?.states[account.id]
            NavigationLink(value: SyncRoute.account(account.id)) {
                ProfileAccountRow(store: store, account: account,
                                  action: store.isLeavingProfile(account) ? .siloSyncRemovalPending :
                                    state?.label ?? .siloSyncSharingSignIn)
            }
        }
    }
}

private struct ProfileAccountRow: View {
    let store: SyncStore
    let account: SyncAccount
    var action: LocalizedStringResource?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let identity = SyncAccountLabel(member: account)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: identity.username).font(.body.weight(.medium))
                Text(verbatim: identity.server).font(.subheadline).foregroundStyle(.secondary)
                if store.hasAmbiguousName(account) {
                    Text(verbatim: account.address).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Text(action).font(.subheadline.weight(.medium)).foregroundStyle(Color.accentColor)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .contentShape(Rectangle())
    }
}

struct SyncProfilesView: View {
    let store: SyncStore
    let account: SyncAccount
    let overview: SyncOverview
    @Environment(\.dismiss) private var dismiss
    @State private var sources = [SyncAccount]()
    @State private var editing: SyncAccount?
    @State private var reversed = false
    @State private var initialSources = [SyncAccount]()
    let onLinked: () -> Void

    init(store: SyncStore, account: SyncAccount, overview: SyncOverview,
         source: SyncAccount? = nil, onLinked: @escaping () -> Void = {}) {
        self.onLinked = onLinked
        self.store = store
        self.account = account
        self.overview = overview
        // Keep this decision stable while a successful link updates both memberships.
        let choices = store.profileChoices(for: account, overview: overview)
        if let source {
            _initialSources = State(initialValue: [source])
        } else if account.consent != true, !store.profileNeedsAttention(account),
                  !choices.participants.isEmpty || choices.sources.count == 1 {
            _initialSources = State(initialValue: choices.sources)
        }
    }

    private func finish() {
        onLinked()
        dismiss()
    }

    @ViewBuilder var body: some View {
        if let editing {
            SyncProfilesEditor(store: store, account: editing)
        } else if account.consent == true || store.profileHasPendingEdits(account) {
            SyncProfilesEditor(store: store, account: account)
        } else {
            NavigationStack {
                if let first = initialSources.first {
                    let target = reversed ? first : account
                    SyncProfileLinkView(store: store, sources: reversed ? [account] : initialSources, target: target,
                                        cancel: { dismiss() }, finish: finish, editor: { editing = $0 },
                                        swap: first.consent == true ? nil : { reversed.toggle() })
                        .id(target.id)
                } else {
                    chooser
                }
            }
            .privacySensitive()
            .interactiveDismissDisabled(store.busy)
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 540)
            #endif
        }
    }

    private var chooser: some View {
        Form {
            Section(.siloSyncSharingTarget) {
                ProfileAccountRow(store: store, account: account)
            }
            sourceOptions(store.profileChoices(for: account, overview: overview))
            Button(.siloSyncSharingAdvanced) { editing = account }
        }
        .formStyle(.grouped)
        .navigationTitle(.siloSyncSharingTitle)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } }
        }
        .navigationDestination(isPresented: Binding(get: { !sources.isEmpty },
            set: { if !$0 { sources = [] } })) {
            SyncProfileLinkView(store: store, sources: sources, target: account,
                                cancel: { dismiss() }, finish: finish, editor: { editing = $0 })
        }
    }

    @ViewBuilder private func sourceOptions(_ choices: SyncProfileChoices) -> some View {
        if !choices.participants.isEmpty {
            Section(.siloSyncSharingParticipating) {
                ForEach(choices.participants) { Text(verbatim: store.profileLabel($0)) }
                if choices.sources.isEmpty {
                    Text(.siloSyncSharingUnavailable).foregroundStyle(.secondary)
                } else {
                    Button(.siloSyncSharingJoin) { sources = choices.sources }
                }
            }
        } else if choices.hasSavedProfiles {
            Text(.siloSyncSharingSaved)
        } else if choices.sources.isEmpty {
            Text(store.accounts.count > 1 ? LocalizedStringResource.siloSyncSharingUnavailable : .siloSyncSharingSolo)
        } else {
            Section {
                ForEach(choices.sources) { source in
                    Button { sources = [source] } label: {
                        HStack {
                            ProfileAccountRow(store: store, account: source)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                        }
                    }
                }
            } header: { Text(.siloSyncSharingSource) } footer: { Text(.siloSyncSharingOngoing) }
        }
    }
}

private struct SyncProfileLinkView: View {
    let store: SyncStore
    let sources: [SyncAccount]
    let target: SyncAccount
    let cancel: () -> Void
    let finish: () -> Void
    let editor: (SyncAccount) -> Void
    var swap: (() -> Void)?
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @State private var saving = false
    @State private var draft: SyncProfileLink?
    @State private var pending: [SyncAccount]?
    @State private var needsPIN = Set<String>()
    @State private var proof = [String: [String: String]]()
    @State private var pins = [String: String]()
    @State private var chosenPIN = ""
    @State private var problem: LocalizedStringResource?
    @State private var retryAt: Date?
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            if let pending {
                outcome(waiting: pending)
            } else if let link = Binding($draft) {
                review(link)
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
                if draft == nil {
                    Button(.commonRetry) { perform(load) }
                    Button(.siloSyncSharingAdvanced) { editor(target) }
                }
            }
            if store.busy && !saving { ProgressView { Text(.commonLoading) } }
        }
        .disabled(store.busy)
        .formStyle(.grouped)
        .navigationTitle(pending == nil ? LocalizedStringResource.siloSyncSharingLink : .siloSyncProfileLinkComplete)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .navigationBarBackButtonHidden(store.busy || pending != nil)
        .toolbar {
            if pending == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, action: cancel).disabled(store.busy)
                }
                if draft != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button(.siloSyncSharingAdvanced) { editor(target) }
                        } label: {
                            Label(.siloSyncSharingAdvanced, systemImage: "ellipsis.circle")
                        }
                        .disabled(store.busy)
                    }
                }
            } else {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone, action: cancel).disabled(store.busy)
                }
            }
        }
        .task { if draft == nil { await run(load) } }
        .task(id: retryAt) {
            guard let until = retryAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
            if retryAt == until { retryAt = nil; problem = nil }
        }
        .onChange(of: phase) { _, next in if next == .background { clear(); cancel() } }
        .onDisappear { clear() }
    }

    private func load() async throws {
        let link = try await store.profileLink(from: sources, to: target)
        try Task.checkCancellation()
        draft = link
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
                } else if error as? SyncFailure == .profilePINRequired, draft?.protected.isEmpty == false {
                    problem = .pinErrorIncorrectTryAgain
                } else {
                    proof = [:]
                    draft = nil
                    if let issue = error as? SyncProfileLinkIssue {
                        problem = issue == .adultOnly ? .siloSyncSharingOwnerOnly : .siloSyncSharingDuplicate
                    } else {
                        switch error as? SyncFailure {
                        case .profilePINRequired: problem = .siloSyncProfileRecoverPIN
                        case .changed, .server(409), .server(412): problem = .siloSyncProfileConflict
                        case .server(422): problem = .siloSyncProfileLimit
                        case .unsupported, .identity, .renewSignIn: problem = SyncSettings.error(error as? SyncFailure)
                        default: problem = .siloSyncSharingLoadFailed
                        }
                    }
                }
                throw CancellationError()
            }
        }
    }

    @ViewBuilder private func review(_ link: Binding<SyncProfileLink>) -> some View {
        let value = link.wrappedValue
        if let from = value.source.items.first, let to = value.target.primary {
            let source = value.source.account
            Section {
                let avatar = from["picture"] as? String == value.source.primary?["picture"] as? String
                    ? value.sourceAvatar : nil
                HStack {
                    face(from, account: source, avatar: avatar, title: .siloSyncSharingKeep)
                    if let swap {
                        Spacer()
                        Button(.siloSyncChangeSelection, action: swap)
                            .buttonStyle(.borderless)
                            .disabled(retryAt != nil)
                            .accessibilityHint(Text(verbatim: store.profileLabel(target)))
                    }
                }
                face(to, account: target, avatar: value.targetAvatar, title: .siloSyncSharingReplace)
                let others = value.participants.filter { $0.id != source.id }
                if !others.isEmpty {
                    DisclosureGroup(.siloSyncSharingParticipating) {
                        ForEach(others) { Text(verbatim: store.profileLabel($0)) }
                    }
                }
            } footer: {
                Text(.siloSyncProfileOwnership)
            }
            if !value.protected.isEmpty && proof.isEmpty {
                verification(value)
            } else {
                if !value.protected.isEmpty { pinChoice(link) }
                linkButton(value)
                Section {
                    DisclosureGroup(.siloSyncSharingDetails) {
                        ProfileValueReview(source: from, target: to,
                            from: store.profileLabel(source), to: store.profileLabel(target),
                            excluded: value.target.excluded.union(value.source.excluded))
                    }
                    if !value.extras.isEmpty {
                        DisclosureGroup(.siloSyncSharingExtras) {
                            Text(.siloSyncSharingExtrasHelp).font(.footnote).foregroundStyle(.secondary)
                            ForEach(value.extras) { extra in
                                Toggle(isOn: Binding(get: { link.wrappedValue.included.contains(extra.id) },
                                    set: { include in
                                        if include { link.wrappedValue.included.insert(extra.id) }
                                        else { link.wrappedValue.included.remove(extra.id) }
                                    })) { Text(verbatim: extra.name) }
                            }
                        }
                        ForEach(value.extras.filter { value.included.contains($0.id) }) { extra in
                            Label { Text(verbatim: extra.name) } icon: { Image(systemName: "person.badge.plus") }
                        }
                        if !value.fits { Text(.siloSyncProfileLimit).foregroundStyle(.red) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func linkButton(_ link: SyncProfileLink) -> some View {
        // The surrounding sheet can tint controls white. Keep the title and
        // progress readable in either appearance, including while saving.
        let ink: Color = scheme == .dark ? .black : .white
        Group {
            if saving {
                HStack {
                    ProgressView().controlSize(.small).tint(ink).accessibilityHidden(true)
                    Text(.settingsSaving)
                }
            } else {
                Button {
                    var approved = link
                    approved.confirmed = true
                    apply(approved)
                } label: {
                    Text(.siloSyncSharingLink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!link.fits || retryAt != nil ||
                          (!link.protected.isEmpty && (link.pinSource == nil || !SyncProfiles.validPIN(chosenPIN))))
            }
        }
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity, minHeight: 44)
        .foregroundStyle(ink)
        .background(scheme == .dark ? Color.white : .black, in: Capsule())
        .listRowBackground(Color.clear)
    }

    private func face(_ profile: SyncJSON, account: SyncAccount, avatar: String?,
                      title: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                let picture = profile.mergeText("picture")
                ProfileAvatarView(avatar: picture.hasPrefix("preset:") ? picture : nil,
                                  imageUrl: avatar, name: profile.profileName, size: 42)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: profile.profileName).font(.headline)
                    Text(verbatim: store.profileLabel(account)).font(.subheadline).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func pinField(_ digits: Binding<String>) -> some View {
        SecureField(AppLanguage.string(.siloSyncProfileCurrentPIN),
                    text: Binding(get: { digits.wrappedValue },
                                  set: { digits.wrappedValue = ProfilePIN.sanitized($0) }))
            .disabled(retryAt != nil)
            #if os(iOS)
            .keyboardType(.numberPad)
            #endif
    }

    @ViewBuilder private func verification(_ link: SyncProfileLink) -> some View {
        Section {
            ForEach(link.protected) { account in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: store.profileLabel(account)).font(.subheadline.weight(.medium))
                    pinField(Binding(get: { pins[account.id] ?? "" }, set: { pins[account.id] = $0 }))
                        .accessibilityLabel(Text(verbatim: store.profileLabel(account)))
                }
            }
            Button(.setupContinue) { perform { try await verify(link) } }
                .disabled(retryAt != nil ||
                          link.protected.contains { !SyncProfiles.validPIN(pins[$0.id] ?? "") })
        } header: { Text(.siloSyncProfileVerifyMain) } footer: { Text(.pinForgot) }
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
    }

    @ViewBuilder private func pinChoice(_ link: Binding<SyncProfileLink>) -> some View {
        let value = link.wrappedValue
        Section(.siloSyncSharingPin) {
            ForEach(value.protected) { account in
                if value.protected.count == 1 {
                    Text(verbatim: store.profileLabel(account))
                } else {
                    Button {
                        chosenPIN = ""
                        link.pinSource.wrappedValue = account.id
                    } label: {
                        Label { Text(verbatim: store.profileLabel(account)) } icon: {
                            Image(systemName: account.id == value.pinSource ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    .accessibilityAddTraits(account.id == value.pinSource ? .isSelected : [])
                }
            }
            Text(.siloSyncProfilePINWarning).foregroundStyle(.secondary)
            if value.pinSource != nil {
                let others = value.destinations.filter { $0.id != value.pinSource }
                Text(.siloSyncSharingPinOthers).font(.subheadline.weight(.medium))
                ForEach(others) { Text(verbatim: store.profileLabel($0)) }
                Text(.siloSyncSharingConfirmPIN)
                pinField($chosenPIN)
            }
        }
    }

    private func apply(_ link: SyncProfileLink) {
        perform {
            saving = true
            defer { saving = false }
            let digits = chosenPIN
            chosenPIN = ""
            let waiting = try await store.linkProfiles(link, proof: proof, selectedPIN: digits)
            proof = [:]
            if waiting.isEmpty { finish() }
            else { pending = waiting }
        }
    }

    @ViewBuilder private func outcome(waiting: [SyncAccount]) -> some View {
        Label(.siloSyncSharingWaiting, systemImage: "clock")
        ForEach(waiting) { member in
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: store.profileLabel(member))
                if needsPIN.contains(member.id) {
                    Label(.siloSyncProfileProtected, systemImage: "lock.fill").foregroundStyle(.secondary)
                }
                if let current = store.verifiedAccounts.first(where: {
                    $0.id == member.id && $0.join == member.join && $0.person == member.person && $0.consent == true
                }) {
                    Button(.siloSyncSharingPending) { editor(current) }
                }
            }
        }
        Button(.commonRetry) {
            perform {
                for member in waiting {
                    try Task.checkCancellation()
                    do {
                        try await store.syncProfiles(only: member)
                        needsPIN.remove(member.id)
                    } catch SyncFailure.profilePINRequired {
                        needsPIN.insert(member.id)
                    } catch is CancellationError { throw CancellationError() }
                    catch { continue }
                }
                try Task.checkCancellation()
                let remaining = waiting.filter { SyncProfileAttention.shared.contains($0) }
                if remaining.isEmpty { finish() }
                else { pending = remaining }
            }
        }
    }
}

/// Compare only settings that will change. PIN selection is shown separately.
private struct ProfileValueReview: View {
    let source: SyncJSON
    let target: SyncJSON
    let from: String
    let to: String
    let excluded: Set<String>

    var body: some View {
        identity(.siloSyncSharingKeep, account: from)
        profile(source)
        identity(.siloSyncSharingReplace, account: to)
        profile(target)
        let settings = source["settings"] as? [String: String] ?? [:]
        let old = target.mergeMap("_setting_texts")
        let keys = settings.keys.filter { !excluded.contains($0) && settings[$0] != old[$0] as? String }.sorted()
        ForEach(keys, id: \.self) { key in
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: AppLanguage.serverText(key, key: "settingsManifest.\(key).label"))
                    .font(.subheadline.weight(.medium))
                Text(verbatim: from + " · " + value(settings[key]))
                Text(verbatim: to + " · " + value(old[key] as? String)).foregroundStyle(.secondary)
            }
        }
        Text(.siloSyncProfileKeepLimits).foregroundStyle(.secondary)
    }

    private func identity(_ role: LocalizedStringResource, account: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(role).font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: account).font(.headline)
        }
    }

    @ViewBuilder private func profile(_ item: SyncJSON) -> some View {
        let rating = item.mergeText("max_content_rating")
        let age = (item["max_advisory_age"] as? Int).map { "\($0)+" } ?? ""
        let limits = [rating, age].filter { !$0.isEmpty }.joined(separator: " · ")
        LabeledContent {
            if limits.isEmpty { Text(.siloSyncProfileNotSet) } else { Text(verbatim: limits) }
        } label: { Text(.newProfileRating) }
        LabeledContent {
            Text(item["requests_blocked"] as? Bool == true ? LocalizedStringResource.newProfileOff : .newProfileOn)
        } label: { Text(.newProfileRequestsAllowed) }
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
