import SwiftUI

struct ProfileAllowanceCapability: Decodable {
    let state: String
    let serverCollections: Bool?
}

struct AllowedProfileCollection: Decodable, Identifiable {
    let collectionId: String
    let name: String
    let live: Bool
    var id: String { collectionId }
}

enum AllowanceKind: String {
    case title = "allowed-titles"
    case personal = "allowed-collections"
    case server = "allowed-server-collections"
}

extension HouseholdProfileEdit {
    var hasMaturityLimit: Bool {
        !profile.isPrimary && (!(profile.maxContentRating ?? "").isEmpty || profile.maxAdvisoryAge != nil)
    }
}

extension APIv2Client {
    func allowanceCapability(_ edit: HouseholdProfileEdit) async throws -> ProfileAllowanceCapability {
        let raw = try await profileCatalogRead(path: "/api/v2/capabilities/title-allowances", query: [:], auth: edit.manager)
        return try HTTPClient.makeJSONDecoder().decode(ProfileAllowanceCapability.self, from: raw.data)
    }

    private func allowancePath(_ edit: HouseholdProfileEdit, _ kind: AllowanceKind) throws -> String {
        guard edit.hasMaturityLimit else { throw APIv2Error.invalidCatalogQuery }
        return "/api/v2/profiles/\(try catalogPathSegment(edit.profile.id))/\(kind.rawValue)"
    }

    func allowedTitles(_ edit: HouseholdProfileEdit, cursor: String?) async throws -> APIv2CatalogReadCollection<BrowseItem> {
        var query = ["limit": "50"]
        query["cursor"] = cursor
        let raw = try await profileCatalogRead(path: allowancePath(edit, .title), query: query, auth: edit.manager)
        let page = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url)
            .decode(APIv2CatalogReadCollection<BrowseItem>.self, from: raw.data)
        if page.page?.hasMore == true {
            guard let next = page.page?.nextCursor, !next.isEmpty, next != cursor else {
                throw APIv2Error.invalidCatalogContinuation
            }
        }
        return page
    }

    func allowedCollections(_ edit: HouseholdProfileEdit, kind: AllowanceKind) async throws -> [AllowedProfileCollection] {
        let raw = try await profileCatalogRead(path: allowancePath(edit, kind), query: [:], auth: edit.manager)
        return try HTTPClient.makeJSONDecoder()
            .decode(APIv2CatalogReadCollection<AllowedProfileCollection>.self, from: raw.data).completeItems()
    }

    func setAllowance(_ edit: HouseholdProfileEdit, kind: AllowanceKind, id: String, allow: Bool) async throws {
        let path = try allowancePath(edit, kind) + "/" + catalogPathSegment(id)
        let raw = try await ownedRequest(method: allow ? "PUT" : "DELETE", path: path, auth: edit.manager)
        guard raw.statusCode == 204 else { throw APIv2Error.httpStatus(raw.statusCode) }
    }
}

/// Like the web editor, allowances save individually and use the limits
/// already on the server. Closing the profile form cannot undo them.
struct ProfileAllowances: View {
    let edit: HouseholdProfileEdit
    let includesServerCollections: Bool
    private let api = SiloAPI.shared.apiV2Client
    @Environment(\.dismiss) private var dismiss
    @State private var titles: [BrowseItem] = []
    @State private var nextCursor: String?
    @State private var personal: [AllowedProfileCollection] = []
    @State private var server: [AllowedProfileCollection] = []
    @State private var query = ""
    @State private var matches: [BrowseItem] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var loaded = false
    @State private var busy = false
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focusedRow: Row?

    /// The rows that can leave the list while they have focus.
    private enum Row: Hashable {
        case retry
        case allowed(AllowanceKind, String)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(.webProfilesAllowedTitlesHint)
                    TextField(text: $query) { Text(.webProfilesAllowedTitlesSearchLabel) }
                        .autocorrectionDisabled()
                    if searching {
                        ProgressView()
                    } else if let searchError {
                        Text(verbatim: searchError)
                    } else if !query.isEmpty && matches.isEmpty {
                        Text(.webProfilesAllowedTitlesNoMatch)
                    }
                    ForEach(matches) { item in
                        let allowed = titles.contains { $0.id == item.id }
                        Button {
                            change(.title, id: item.id, allow: true)
                        } label: {
                            HStack {
                                titleLabel(item)
                                Spacer()
                                Text(allowed ? LocalizedStringResource.webProfilesAllowedTitlesAllowed : .webProfilesAllowedTitlesAllow)
                            }
                        }
                        .disabled(allowed || busy)
                    }
                }
                if let error {
                    Section {
                        Text(verbatim: error)
                        Button(.commonRetry) { Task { await load() } }
                            .focused($focusedRow, equals: .retry)
                    }
                }
                Section {
                    if busy { ProgressView() }
                    if loaded && titles.isEmpty && nextCursor == nil {
                        Text(.webProfilesAllowedTitlesNone)
                    }
                    ForEach(titles) { item in
                        remove(.title, id: item.id, name: item.title) { titleLabel(item) }
                    }
                    if let nextCursor {
                        Button(.webProfilesAllowedTitlesShowMore) { Task { await load(cursor: nextCursor) } }
                    }
                } header: { Text(.webProfilesAllowedTitlesHeading) }
                if !personal.isEmpty || !server.isEmpty {
                    Section {
                        collectionRows(personal, kind: .personal)
                        collectionRows(server, kind: .server)
                    } header: { Text(.webProfilesAllowedTitlesCollectionsHeading) }
                }
                #if os(tvOS)
                doneButton
                #endif
            }
            .navigationTitle(.webProfilesAllowedTitlesHeading)
            #if !os(tvOS)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    doneButton
                }
            }
            #endif
        }
        // The editor owns the manager session. Keep it until the write
        // and its readback finish, but let people leave during ordinary reads.
        .interactiveDismissDisabled(saving)
        #if os(tvOS)
        .onExitCommand { if !saving { dismiss() } }
        #endif
        .task { await load() }
        .task(id: query) { await search() }
    }

    private var doneButton: some View {
        Button(.commonDone) { if !saving { dismiss() } }
            .disabled(saving)
    }

    private func titleLabel(_ item: BrowseItem) -> some View {
        HStack {
            Text(verbatim: item.title)
            if let year = item.year { Text(verbatim: String(year)).foregroundStyle(.secondary) }
        }
    }

    private func collectionRows(_ rows: [AllowedProfileCollection], kind: AllowanceKind) -> some View {
        ForEach(rows) { row in
            remove(kind, id: row.id, name: row.name) {
                Label(row.name, systemImage: row.live ? "rectangle.stack" : "pause.circle")
            }
        }
    }

    private func remove<Content: View>(_ kind: AllowanceKind, id: String, name: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        Button { change(kind, id: id, allow: false) } label: {
            HStack {
                content()
                Spacer()
                Image(systemName: "minus.circle").foregroundStyle(.red)
            }
        }
        .accessibilityLabel(.webProfilesAllowedTitlesStopAllowing(name))
        .disabledWhileBusy(busy)
        .focused($focusedRow, equals: .allowed(kind, id))
    }

    /// Call before `row` leaves. A row that takes focus with it sends focus
    /// to the top of the list on Apple TV, so its neighbor gets it first.
    private func moveFocus(from row: Row) {
        var rows: [Row] = error == nil ? [] : [.retry]
        rows += titles.map { .allowed(.title, $0.id) }
        rows += personal.map { .allowed(.personal, $0.id) }
        rows += server.map { .allowed(.server, $0.id) }
        guard focusedRow == row, let index = rows.firstIndex(of: row),
              let neighbor = rows.dropFirst(index + 1).first ?? rows.prefix(index).last else { return }
        focusedRow = neighbor
    }

    private func search() async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        matches = []
        searchError = nil
        searching = !term.isEmpty
        guard !term.isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let result = try await api.catalogPage(query: .search(term, type: nil, limit: 10), auth: edit.manager)
            guard !Task.isCancelled else { return }
            matches = result.value.items.filter { $0.type == "movie" || $0.type == "series" }
        } catch {
            guard !Task.isCancelled else { return }
            searchError = ErrorState(error).message
        }
        searching = false
    }

    private func load(cursor: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            // Reading the list again covers every page on screen, so the rows
            // around the one just changed stay.
            let shown = cursor == nil ? titles.count : 0
            var rows = cursor == nil ? [] : titles
            var next = cursor
            repeat {
                let page = try await api.allowedTitles(edit, cursor: next)
                let seen = Set(rows.map(\.id))
                rows.append(contentsOf: page.items.filter { !seen.contains($0.id) })
                next = page.page?.hasMore == true ? page.page?.nextCursor : nil
            } while next != nil && rows.count < shown
            titles = rows
            nextCursor = next
            loaded = true
            if cursor == nil {
                personal = try await api.allowedCollections(edit, kind: .personal)
                if includesServerCollections { server = try await api.allowedCollections(edit, kind: .server) }
            }
            // Not before the read worked, because Retry leaves with it.
            moveFocus(from: .retry)
            error = nil
        } catch { self.error = ErrorState(error).message }
    }

    private func drop(_ kind: AllowanceKind, id: String) {
        switch kind {
        case .title: titles.removeAll { $0.id == id }
        case .personal: personal.removeAll { $0.id == id }
        case .server: server.removeAll { $0.id == id }
        }
    }

    private func change(_ kind: AllowanceKind, id: String, allow: Bool) {
        guard !busy else { return }
        busy = true
        saving = true
        Task {
            defer { saving = false }
            do {
                try await api.setAllowance(edit, kind: kind, id: id, allow: allow)
                if !allow { moveFocus(from: .allowed(kind, id)) }
                busy = false
                await load()
                // The server removed it, even if the list couldn't be read.
                if !allow, error != nil { drop(kind, id: id) }
            } catch {
                busy = false
                self.error = ErrorState(error).message
            }
        }
    }
}
