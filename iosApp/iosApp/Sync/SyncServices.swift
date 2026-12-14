import SwiftUI

/// All three endpoints belong to one deployment. Replacing a deployment
/// changes where a future record opens. A saved record and an existing TV
/// slot always retain the exact store they were created against.
struct SyncServices: Codable, Equatable {
    var store: String
    var relay: String
    var page: String

    static let defaults = SyncServices(store: SyncPlatform.store, relay: SyncPlatform.relay, page: SyncPlatform.page)
    private static let preference = "silo.sync.services.v1"
    static var selected: Self {
        guard let bytes = UserDefaults.standard.data(forKey: preference) else { return defaults }
        // An unreadable preference must not silently route a custom
        // deployment to hosted services. Blank fields require re-entry.
        return (try? JSONDecoder().decode(Self.self, from: bytes)) ?? Self(store: "", relay: "", page: "")
    }

    func validate() throws {
        _ = try SyncTransport(store)
        _ = try SyncTransport(relay)
        guard try SyncTransport(page).origin == page else { throw SyncFailure.malformed }
    }

    func save() throws {
        try validate()
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.preference)
    }
}

struct SyncServiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = SyncServices.selected
    @State private var invalid = false
    let saved: (SyncServices) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section(.siloSyncStore) {
                    TextField(AppLanguage.string(.siloSyncStore), text: $draft.store)
                }
                Section(.siloSyncRelay) {
                    TextField(AppLanguage.string(.siloSyncRelay), text: $draft.relay)
                }
                Section(.siloSyncPage) {
                    TextField(AppLanguage.string(.siloSyncPage), text: $draft.page)
                }
                Text(.siloSyncServiceMismatch).foregroundStyle(.secondary)
                if draft.page != SyncServices.defaults.page { Text(.siloSyncPasskeyAlternative) }
                if invalid { Text(.siloSyncInvalid).foregroundStyle(.red) }
                Button(.commonSave) {
                    do {
                        try draft.save()
                        saved(draft)
                        dismiss()
                    } catch { invalid = true }
                }
                Button(.commonCancel, role: .cancel) { dismiss() }
            }
            .autocorrectionDisabled()
            #if !os(macOS)
            .textInputAutocapitalization(.never)
            #endif
            #if !os(tvOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle(.siloSyncServices)
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
