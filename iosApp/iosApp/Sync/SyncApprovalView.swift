#if !os(tvOS)
import SwiftUI

struct SyncPendingSignIn: Identifiable, Equatable {
    let id: String
    let key: Data
    let name: String
    let platform: String
    let address: String
    let requested: Date

    init(_ item: SyncJSON) throws {
        guard item["status"] as? String == "pending", item["kind"] as? String == "device",
              item["enrolled_by"] as? String == "introduce",
              let uuid = UUID(uuidString: try item.syncString("id")) else { throw SyncFailure.malformed }
        id = uuid.uuidString.lowercased()
        key = try item.syncBytes("kid", 16)
        name = item["name"] as? String ?? ""
        platform = item["platform"] as? String ?? ""
        address = item["enrolled_ip_address"] as? String ?? ""
        let timestamp = try item.syncString("enrolled_at")
        guard let date = SyncDeviceWork.formatter.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp)
        else { throw SyncFailure.malformed }
        requested = date
    }

    static func list(_ response: SyncJSON) throws -> [Self] {
        let items = try response.syncObjects("items").map(Self.init)
        guard Set(items.map(\.id)).count == items.count, Set(items.map(\.key)).count == items.count
        else { throw SyncFailure.malformed }
        return items
    }
}

extension SyncStore {
    func pendingSignIns(_ account: SyncAccount, deciding request: SyncPendingSignIn? = nil,
                        approve: Bool = false, pin: String = "") async throws -> [SyncPendingSignIn] {
        try await refresh()
        guard accounts.contains(where: {
            $0.id == account.id && $0.join == account.join && $0.created == account.created && $0.address == account.address
        }), vault?.departures?[account.id] == nil else { throw SyncFailure.changed }
        let (server, session) = try await removalSession(account)
        let route = "/api/v2/auth/keys/pending"
        let response = try await server.request("GET", route, headers: session)
        let current = try SyncPendingSignIn.list(response)
        guard let request else { return current }
        guard current.contains(request) else { throw SyncFailure.changed }
        var headers = session
        if approve {
            guard let main = try await mainProfileHeaders(server: server, session: session, pin: pin)
            else { throw SyncFailure.profilePINRequired }
            headers = main
        }
        try Task.checkCancellation()
        try await server.request("POST", route + "/" + request.id + (approve ? "/approve" : "/deny"),
                                 headers: headers, body: [:])
        return current.filter { $0.id != request.id }
    }
}

struct SyncApprovalView: View {
    let store: SyncStore
    let account: SyncAccount
    @State private var requests: [SyncPendingSignIn]?
    @State private var needsPIN: SyncPendingSignIn?
    @State private var pin = ""
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Text(.signInTvServerAccount(account.name, account.username))
            if let requests {
                if requests.isEmpty { Text(.siloSyncNoPendingSignIns) }
                ForEach(requests) { request in
                    Section {
                        if request.name.isEmpty { Text(.signInTvCardTitleGeneric) }
                        else { Text(.signInTvCardTitle(request.name)) }
                        if !request.platform.isEmpty { Text(verbatim: request.platform) }
                        Text(.signInTvRequested(request.requested.formatted()))
                        if !request.address.isEmpty { Text(.signInTvNetwork(request.address)).privacySensitive() }
                        Text(.signInTvWarning).foregroundStyle(.secondary)
                        if needsPIN == request {
                            SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin)
                        }
                        Button(.signInTvApprove) { Task { await update(request, approve: true) } }
                            .disabled(needsPIN == request && !SyncProfiles.validPIN(pin))
                        Button(.signInTvNotNow, role: .destructive) { Task { await update(request) } }
                    }
                }
            }
            Button(.siloSyncRefresh) { Task { await update() } }
            if store.busy { ProgressView() }
        }
        .formStyle(.grouped)
        .disabled(store.busy)
        .navigationTitle(.siloSyncPendingSignIns)
        .task { await update() }
        .onChange(of: phase) { _, value in
            if value == .background { pin = ""; requests = nil; needsPIN = nil }
        }
    }

    private func update(_ request: SyncPendingSignIn? = nil, approve: Bool = false) async {
        await store.run {
            let proof = needsPIN == request && approve ? pin : ""
            pin = ""
            needsPIN = nil
            do {
                requests = try await store.pendingSignIns(account, deciding: request, approve: approve, pin: proof)
            } catch SyncFailure.profilePINRequired where approve {
                needsPIN = request
                throw SyncFailure.profilePINRequired
            } catch {
                requests = nil
                throw error
            }
        }
    }
}
#endif
