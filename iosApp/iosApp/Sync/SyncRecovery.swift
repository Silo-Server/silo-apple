#if !os(tvOS)
import SwiftUI
import UniformTypeIdentifiers

extension SyncStore {
    var recoveryID: String? {
        let entries = (try? vault?.list.syncObjects("openers")) ?? []
        return entries.first { $0["type"] as? String == "recovery" }?["id"] as? String
    }

    func changeKit(_ draft: RecoveryDraft?, password: String, replacing previous: String?) async throws {
        guard var state = vault, let remote = state.remote, state.pendingRecovery == nil,
              state.uncertainDelete == nil, state.publication == nil, previous == recoveryID, previous != nil || draft != nil,
              draft == nil || draft?.record == remote.record else { throw SyncFailure.changed }
        let id = try draft.map { _ in try Data.syncRandom(16) }
        state.pendingRecovery = .init(previous: previous, id: id?.syncEncoded, record: remote.record, version: remote.version)
        try save(state)
        if let draft {
            try await addRecovery(password: password, replacing: previous != nil, draft: draft,
                                  id: id, expectedOpener: previous)
        } else if let previous {
            try await rekey(opener: "recovery/" + previous)
            recoveryCode = nil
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
        return try finishKitChange()
    }

    private func finishKitChange() throws -> Bool {
        guard var state = vault, let pending = state.pendingRecovery,
              let remote = state.remote, pending.record == remote.record,
              remote.version > pending.version else { throw SyncFailure.changed }
        let accepted = recoveryID == pending.id
        state.pendingRecovery = nil
        try save(state)
        if !accepted && (pending.previous == nil || recoveryID != pending.previous) { throw SyncFailure.changed }
        return accepted
    }
}

struct SyncKitPDF: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data
    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    @MainActor init(item: String) throws {
        let bytes = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let sink = CGDataConsumer(data: bytes), let context = CGContext(consumer: sink, mediaBox: &page, nil)
        else { throw SyncFailure.storage }
        let renderer = ImageRenderer(content: VStack(alignment: .leading, spacing: 18) {
            Text(.siloSyncTitle).font(.largeTitle.bold())
            Text(.siloSyncRecoveryKit).font(.title2)
            Text(.siloSyncRecoveryWarning)
            if item.hasPrefix("silo-recovery-v2.") { Text(.siloSyncRecoveryProtected).bold() }
            QRCodeView(content: item, size: 238).frame(maxWidth: .infinity)
            Text(verbatim: item).font(.system(size: 13, design: .monospaced))
        }.foregroundStyle(.black).padding(44).frame(width: 595, height: 842, alignment: .topLeading)
            .environment(\.colorScheme, .light))
        context.beginPDFPage(nil)
        renderer.render(rasterizationScale: 3) { _, render in render(context) }
        context.endPDFPage()
        context.closePDF()
        guard bytes.length > 0 else { throw SyncFailure.storage }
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
        Text(.siloSyncRecoveryWarning)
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
            if case .failure = $0 { failed = true }
            document = nil
        }
        if failed { Text(.siloSyncStorageError).foregroundStyle(.red) }
    }
}

struct SyncRecoverySection: View {
    let store: SyncStore
    @Binding var offered: Bool
    let requestSkip: () -> Void
    var embedded = false
    var hasDraft: Binding<Bool>? = nil
    @State private var password = ""
    @State private var preview: SyncStore.RecoveryDraft?
    @State private var previous: String?
    @State private var confirming = false
    @State private var revoking = false
    @State private var outcome: LocalizedStringResource?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if embedded {
                sectionContent
            } else {
                Section(.siloSyncRecoveryKit) {
                    sectionContent
                }
            }
        }
        .confirmationDialog(.siloSyncNewRecovery, isPresented: $confirming, titleVisibility: .visible) {
            Button(.siloSyncNewRecovery, role: .destructive) { if let preview { activate(preview) } }
            Button(.commonCancel, role: .cancel) {}
        } message: { Text(.siloSyncReplaceWarning) }
        .confirmationDialog(.siloSyncRevokeRecovery, isPresented: $revoking, titleVisibility: .visible) {
            Button(.siloSyncRevokeRecovery, role: .destructive) { activate(nil) }
            Button(.commonCancel, role: .cancel) {}
        } message: { Text(.siloSyncRevokeWarning) }
        .onChange(of: phase) { _, phase in if phase == .background { clear() } }
        .onChange(of: preview != nil, initial: true) { _, active in hasDraft?.wrappedValue = active }
        .onDisappear { hasDraft?.wrappedValue = false }
    }

    @ViewBuilder private var sectionContent: some View {
        if let pending = store.vault?.pendingRecovery {
            Text(.siloSyncRecoveryUnknown)
            Button(.siloSyncUpdate) {
                Task { await store.run {
                    let changed = try await store.checkKitChange()
                    outcome = changed ? (pending.id == nil ? .siloSyncReady : .siloSyncRecoveryActive) : .siloSyncRecoveryOld
                    clear()
                } }
            }
        } else if let preview {
            SyncKitPreview(item: preview.item)
            Button(.siloSyncSavedCode) {
                if previous == nil { activate(preview) } else { confirming = true }
            }
            Button(.commonCancel, role: .cancel) { clear() }
        } else {
            if let outcome { Text(outcome) }
            if store.hasRecovery {
                DisclosureGroup(.siloSyncNewRecovery) { createForm }
                Button(.siloSyncRevokeRecovery, role: .destructive) {
                    previous = store.recoveryID
                    revoking = true
                }
            } else {
                if offered { Text(.siloSyncSavingLater) }
                createForm
                if offered { Button(.siloSyncSetupLater, action: requestSkip) }
            }
        }
    }

    @ViewBuilder private var createForm: some View {
        Text(.siloSyncRecoveryWarning).foregroundStyle(.secondary)
        SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
        Button(store.hasRecovery ? LocalizedStringResource.siloSyncNewRecovery : .siloSyncMakeCode) {
            do {
                previous = store.recoveryID
                preview = try store.prepareRecovery(password: password)
                outcome = nil
            } catch { store.failure = .malformed }
        }
    }

    private func activate(_ draft: SyncStore.RecoveryDraft?) {
        let password = self.password
        let previous = self.previous
        Task { await store.run {
            defer { clear() }
            try await store.changeKit(draft, password: password, replacing: previous)
            offered = false
            outcome = draft == nil ? .siloSyncReady : .siloSyncRecoveryActive
        } }
    }

    private func clear() {
        password = ""
        previous = nil
        preview = nil
        store.recoveryCode = nil
    }
}
#endif
