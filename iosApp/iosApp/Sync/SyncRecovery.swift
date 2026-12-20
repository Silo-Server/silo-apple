#if !os(tvOS)
import SwiftUI
import UniformTypeIdentifiers

extension SyncPendingRecovery {
    var explanation: LocalizedStringResource {
        if id == nil { return .siloSyncAttention }
        return previous == nil ? .siloSyncKitCheckPending : .siloSyncRecoveryUnknown
    }
}

extension SyncStore {
    var recoveryID: String? {
        let entries = (try? vault?.list.syncObjects("openers")) ?? []
        return entries.first { $0["type"] as? String == "recovery" }?["id"] as? String
    }

    func changeKit(_ draft: RecoveryDraft?, password: String, replacing previous: String?,
                   reviewed: SyncBackupReview? = nil) async throws {
        guard var state = vault, let remote = state.remote, state.pendingRecovery == nil,
              previous == recoveryID, previous != nil || draft != nil,
              draft == nil || draft?.belongs(to: remote) == true else { throw SyncFailure.changed }
        if draft == nil {
            guard let reviewed, reviewed.keys.contains(where: { $0.verified }) else { throw SyncFailure.changed }
            try reviewed.requireCurrent(state)
        } else if previous == nil && backupAtCapacity { throw SyncPasskeyIssue.capacity }
        let id = try draft.map { _ in try Data.syncRandom(16) }
        state.pendingRecovery = .init(previous: previous, id: id?.syncEncoded, record: remote.record, version: remote.version)
        try save(state)
        var submitted = false
        do {
            try Task.checkCancellation()
            if let draft {
                try await addRecovery(password: password, replacing: previous != nil, draft: draft,
                                      id: id, expectedOpener: previous, willWrite: { submitted = true })
            } else if let previous {
                try await rekey(opener: "recovery/" + previous, reviewed: reviewed?.requireCurrent,
                                willWrite: { submitted = true })
                recoveryCode = nil
            }
        } catch {
            // A local refusal cannot have changed the store. Preserve a newer
            // attempt, and keep the marker if a request may have reached it.
            if !submitted, var current = vault, current.pendingRecovery == state.pendingRecovery,
               current.remote?.store == remote.store, current.remote?.token == remote.token,
               current.remote?.record == remote.record {
                current.pendingRecovery = nil
                try save(current)
            }
            throw error
        }
        guard try finishKitChange() else { throw SyncFailure.changed }
    }

    /// If an upload was in flight at shutdown, settle the version before
    /// telling anyone that it is safe to discard either copy.
    func checkKitChange() async throws -> Bool {
        guard let pending = vault?.pendingRecovery else { throw SyncFailure.changed }
        try await refresh(force: true)
        if vault?.remote?.version == pending.version {
            // A conditional write at the same version closes the window for
            // a delayed request. On conflict edit() fetches the winner.
            try await edit { _, state in
                guard state.pendingRecovery == pending else { throw SyncFailure.changed }
                return [:]
            }
        }
        guard vault?.pendingRecovery == pending else { throw SyncFailure.changed }
        // A conflict can change the winner during edit(). Confirm the actual
        // store copy only for an accepted kit, leaving an old kit usable if
        // the replacement never committed.
        if let id = pending.id, recoveryID == id {
            try await refresh(settle: false, requiringOpeners: ["recovery/" + id])
            guard vault?.pendingRecovery == pending else { throw SyncFailure.changed }
        }
        return try finishKitChange()
    }

    private func finishKitChange() throws -> Bool {
        guard var state = vault, let pending = state.pendingRecovery,
              let remote = state.remote, pending.record == remote.record,
              remote.version > pending.version else { throw SyncFailure.changed }
        let accepted = recoveryID == pending.id
        state.pendingRecovery = nil
        try save(state)
        if !accepted && recoveryID != pending.previous { throw SyncFailure.changed }
        return accepted
    }
}

struct SyncKitPDF: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data
    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    static func customService(_ item: String) -> String? {
        let parts = item.components(separatedBy: ".")
        guard parts.count == 4, let bytes = try? Data(syncEncoded: parts[3]) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    @MainActor init(item: String) throws {
        let bytes = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let sink = CGDataConsumer(data: bytes), let context = CGContext(consumer: sink, mediaBox: &page, nil)
        else { throw SyncFailure.storage }
        let renderer = ImageRenderer(content: VStack(alignment: .leading, spacing: 14) {
            Text(.siloSyncTitle).font(.largeTitle.bold())
            Text(.siloSyncRecoveryKit).font(.title2)
            Text(Date(), style: .date)
            Text(.siloSyncKitInstructions).font(.callout)
            if let service = Self.customService(item) { Text(verbatim: service).font(.footnote) }
            Text(.siloSyncRecoveryWarning)
            if item.hasPrefix("silo-recovery-v2.") { Text(.siloSyncRecoveryProtected).bold() }
            QRCodeView(content: item, size: 238).frame(maxWidth: .infinity)
            Text(verbatim: item).font(.system(size: 13, design: .monospaced))
        }.foregroundStyle(.black).padding(40).frame(width: 595, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .light))
        context.beginPDFPage(nil)
        var rendered = false
        renderer.render(rasterizationScale: 3) { size, render in
            let scale = min(1, page.height / size.height)
            guard scale >= 0.75 else { return }
            context.translateBy(x: (page.width - scale * size.width) / 2, y: page.height - scale * size.height)
            context.scaleBy(x: scale, y: scale)
            render(context)
            rendered = true
        }
        context.endPDFPage()
        context.closePDF()
        guard rendered, bytes.length > 0 else { throw SyncFailure.storage }
        data = bytes as Data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct SyncKitPreview: View {
    let item: String
    @State private var document: SyncKitPDF?
    @State private var exporting = false
    @State private var failed = false

    var body: some View {
        Text(.siloSyncKitInstructions)
        if let service = SyncKitPDF.customService(item) { Text(verbatim: service).font(.footnote) }
        if item.hasPrefix("silo-recovery-v2.") { Text(.siloSyncRecoveryProtected) }
        QRCodeView(content: item, size: 204)
            .padding(14).background(.white).frame(maxWidth: .infinity).privacySensitive()
        Text(verbatim: item).font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
        Button(.siloSyncCopyRecovery, systemImage: "doc.on.doc") {
            #if os(iOS)
            UIPasteboard.general.setItems([[UTType.plainText.identifier: item]],
                                         options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item, forType: .string)
            NSPasteboard.general.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
            #endif
        }
        ShareLink(item: item, subject: Text(.siloSyncRecoveryKit)) {
            Label(.siloSyncShareRecovery, systemImage: "key")
        }
        Button(.siloSyncPrintRecovery, systemImage: "doc") {
            do { document = try SyncKitPDF(item: item); exporting = true }
            catch { failed = true }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .pdf, defaultFilename: "Silo Sync") {
            if case .failure(let error) = $0, (error as? CocoaError)?.code != .userCancelled { failed = true }
            document = nil
        }
        if failed { Text(.siloSyncStorageError).foregroundStyle(.red) }
    }
}

struct SyncKitManager: View {
    let store: SyncStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var password = ""
    @State private var preview: SyncStore.RecoveryDraft?
    @State private var previous: String?
    @State private var checked = false
    @State private var confirming = false
    @State private var revoking: SyncBackupReview?
    @State private var outcome: LocalizedStringResource?
    @State private var problem: LocalizedStringResource?
    @State private var running: Task<Void, Never>?

    var body: some View {
        Form {
            if let problem { Text(problem).foregroundStyle(.orange) }
            if store.busy { ProgressView() }
            if let pending = store.vault?.pendingRecovery {
                Text(pending.explanation)
                Button(.siloSyncKitCheckAgain) {
                    perform {
                        let accepted = try await store.checkKitChange()
                        if accepted {
                            outcome = pending.id == nil ? .siloSyncReady :
                                pending.previous == nil ? .siloSyncKitSaved : .siloSyncKitReplaced
                        } else {
                            outcome = pending.previous == nil ? .siloSyncKitFailed : .siloSyncRecoveryOld
                        }
                    }
                }
            } else if let preview {
                Section {
                    SyncKitPreview(item: preview.item)
                }
                Section {
                    Toggle(.siloSyncKitVerifiedCopy, isOn: $checked)
                    Button(.siloSyncSavedCode) {
                        if previous == nil { activate(preview) } else { confirming = true }
                    }
                    .disabled(!checked)
                    .confirmationDialog(.siloSyncNewRecovery, isPresented: $confirming, titleVisibility: .visible) {
                        Button(.siloSyncNewRecovery, role: .destructive) { activate(preview) }
                        Button(.commonCancel, role: .cancel) {}
                    } message: { Text(.siloSyncReplaceWarning) }
                    Button(.commonCancel, role: .cancel) { clear() }
                }
            } else {
                if let outcome { Text(outcome) }
                if store.hasRecovery {
                    if let date = store.recoveryDate {
                        LabeledContent { Text(date, style: .date) } label: { Text(.siloSyncKitSaved) }
                    }
                    DisclosureGroup(.siloSyncNewRecovery) { createForm }
                    revoke
                } else {
                    createForm
                }
            }
        }
        .formStyle(.grouped)
        .disabled(store.busy)
        .navigationTitle(.siloSyncRecoveryKit)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(preview != nil || !store.hasRecovery ? .commonCancel : .commonDone) {
                    clear()
                    dismiss()
                }.disabled(store.busy)
            }
        }
        .navigationBarBackButtonHidden(true)
        .privacySensitive()
        .interactiveDismissDisabled(store.busy)
        .onChange(of: phase) { _, phase in
            if phase == .background { running?.cancel(); clear(); dismiss() }
        }
        .onDisappear { clear() }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }

    private var revoke: some View {
        let scope = store.vault.flatMap(SyncBackupReview.init)
        let allowed = scope?.keys.contains(where: { $0.verified }) == true
        return Section {
            Button(.siloSyncRevokeRecovery, role: .destructive) { revoking = scope }
                .disabled(!allowed)
                .confirmationDialog(.siloSyncRevokeRecovery, isPresented: Binding(
                    get: { revoking != nil }, set: { if !$0 { revoking = nil } }
                ), titleVisibility: .visible, presenting: revoking) { review in
                    Button(.siloSyncRevokeRecovery, role: .destructive) {
                        perform {
                            try await SyncAuthPolicy.unlock(locale: locale)
                            try await store.refresh(force: true, requiringOpeners: Set(review.keys.map { "passkey/" + $0.id }))
                            try Task.checkCancellation()
                            try await store.changeKit(nil, password: "", replacing: review.kitID, reviewed: review)
                            outcome = .siloSyncReady
                        }
                    }
                    Button(.commonCancel, role: .cancel) {}
                } message: { _ in Text(.siloSyncRevokeWarning) }
        } footer: {
            if !allowed { Text(.siloSyncKitNoPasskey) }
        }
    }

    @ViewBuilder private var createForm: some View {
        Text(.siloSyncKitPrivacy).foregroundStyle(.secondary)
        if store.backupAtCapacity && !store.hasRecovery {
            Text(.siloSyncPasskeyLimit).foregroundStyle(.orange)
        } else {
            SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
            Button(store.hasRecovery ? .siloSyncNewRecovery : .siloSyncMakeCode) {
                do {
                    previous = store.recoveryID
                    preview = try store.prepareRecovery(password: password)
                    outcome = nil
                    problem = nil
                } catch { problem = .siloSyncInvalid }
            }
        }
    }

    private func activate(_ draft: SyncStore.RecoveryDraft) {
        guard checked else { return }
        let password = self.password
        let previous = self.previous
        perform {
            defer { clear() }
            try await store.changeKit(draft, password: password, replacing: previous)
            if previous == nil { dismiss() }
            else { outcome = .siloSyncKitReplaced }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        problem = nil
        running = Task {
            await store.run {
                do { try await action() }
                catch is CancellationError { return }
                catch SyncPasskeyIssue.capacity { problem = .siloSyncPasskeyLimit }
                catch SyncFailure.changed { problem = .siloSyncReviewAgain }
                catch SyncFailure.rateLimited(let date) { problem = SyncSettings.error(.rateLimited(until: date)) }
                catch { problem = .siloSyncError }
            }
        }
    }

    private func clear() {
        checked = false
        confirming = false
        revoking = nil
        password = ""
        previous = nil
        preview = nil
        store.recoveryCode = nil
    }
}
#endif
