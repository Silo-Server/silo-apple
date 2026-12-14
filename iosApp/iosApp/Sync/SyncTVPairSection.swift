#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

struct SyncPairingView: View {
    let store: SyncStore
    let expected: SyncPairIntent?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var input: String
    @State private var draft = ""
    @State private var scanning = false
    @State private var step: Step = .connecting
    @State private var pending: SyncRelay?
    @State private var sending: Task<Void, Never>?

    private enum Step {
        case grant(SyncGrantRequest)
        case connecting, pageReview(SyncRelay), page(SyncRelay), device(SyncDeviceOffer), sent, failed(SyncFailure)
        #if os(iOS)
        case tv(String, CompanionPairingCoordinator)
        #endif
    }

    init(store: SyncStore, code: String, expected: SyncPairIntent? = nil) {
        self.store = store
        self.expected = expected
        _input = State(initialValue: code)
        #if os(iOS)
        _scanning = State(initialValue: code.isEmpty && DataScannerViewController.isSupported &&
                         DataScannerViewController.isAvailable)
        #endif
    }

    var body: some View {
        Group {
            switch step {
            case .grant(let request):
                SyncGrantView(request: request, store: store)
            case .page(let channel):
                SyncPageSession(store: store, channel: channel)
            default:
                review
            }
        }
        .interactiveDismissDisabled(sending != nil)
        .task(id: input) {
            guard !input.isEmpty, case .connecting = step else { return }
            await connect()
        }
        .onChange(of: phase) { _, phase in if phase == .background { dismiss() } }
        .onDisappear {
            sending?.cancel()
            if let pending {
                Task { try? await pending.send("cancel", ["reason": "user_cancelled"]) }
            }
        }
    }

    @ViewBuilder private var review: some View {
        #if os(iOS)
        if case let .tv(name, coordinator) = step {
            CompanionPairingCard(name: name, coordinator: coordinator) { dismiss() }
        } else {
            navigation
        }
        #else
        navigation
        #endif
    }

    private var navigation: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if case .sent = step {
                            Button(.commonDone) { dismiss() }
                        } else {
                            Button(.commonCancel) { dismiss() }.disabled(sending != nil)
                        }
                    }
                }
        }
    }

    private var title: LocalizedStringResource {
        switch step {
        case .pageReview: return .siloSyncPage
        case .device, .sent: return .siloSyncPersonalDevice
        default:
            switch expected {
            case .tv: return .siloSyncPairTV
            case .device: return .siloSyncPersonalDevice
            case .page: return .siloSyncPage
            case nil: return .siloSyncTitle
            }
        }
    }

    @ViewBuilder private var content: some View {
        #if os(iOS)
        if scanning {
            SyncScanner { value in
                scanning = false
                input = value
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(.siloSyncManualCode) { scanning = false }
                }
            }
        } else {
            form
        }
        #else
        form
        #endif
    }

    private var form: some View {
        Form {
            switch step {
            case .connecting where input.isEmpty:
                #if os(iOS)
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanning = true }
                }
                #endif
                SecureField(AppLanguage.string(.siloSyncPairCode), text: $draft)
                    .autocorrectionDisabled()
                Button(.siloSyncConnect) {
                    input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft = ""
                }.disabled(draft.isEmpty || store.busy)
            case .pageReview(let channel):
                Label { Text(verbatim: SyncServices.selected.page) } icon: { Image(systemName: "safari") }
                Text(.siloSyncReviewPage)
                Button(.siloSyncConnect) {
                    pending = nil
                    step = .page(channel)
                }.disabled(store.busy)
            case .device(let offer):
                Label { Text(verbatim: offer.peer.name) } icon: { Image(systemName: "person.badge.key") }
                Text(.siloSyncTransferPrompt)
                if sending != nil { ProgressView() }
                Button(.siloSyncPersonalDevice) { send(offer) }.disabled(store.busy || sending != nil)
            case .sent:
                Label(.siloSyncDeviceAdded, systemImage: "checkmark.circle")
            case .failed(let failure):
                Text(SyncSettings.error(failure))
            default:
                ProgressView()
            }
        }
    }

    // Only a general scan may open a connected app request. A dedicated
    // scanner must keep the purpose the person picked.
    static func appRequest(_ input: String, expected: SyncPairIntent?,
                           services: SyncServices = .selected) throws -> SyncGrantRequest? {
        guard expected == nil, !input.hasPrefix(SyncRelay.prefix) else { return nil }
        return try SyncGrantRequest(input, services: services)
    }

    private func connect() async {
        do {
            if let request = try Self.appRequest(input, expected: expected) {
                step = .grant(request)
                return
            }
            let channel = try SyncRelay(scanned: input)
            pending = channel
            let hello = try await channel.select(expected?.rawValue)
            try Task.checkCancellation()
            guard let intent = SyncPairIntent(rawValue: try hello.syncString("intent")) else { throw SyncFailure.unsupported }
            switch intent {
            case .tv:
                #if os(iOS)
                let sender = try SyncTVSender(hello)
                pending = nil
                step = .tv(sender.name, sender.start(on: channel, store: store))
                #else
                throw SyncFailure.unsupported
                #endif
            case .device:
                guard store.enabled || !store.accounts.isEmpty else { throw SyncFailure.unavailable }
                let offer = try await SyncDeviceOffer.readPeer(on: channel)
                try Task.checkCancellation()
                step = .device(offer)
            case .page:
                step = .pageReview(channel)
            }
        } catch {
            if Task.isCancelled { return }
            step = .failed(error as? SyncFailure ?? .unavailable)
            if let channel = pending {
                pending = nil
                try? await channel.send("cancel", ["reason": "protocol_error"])
            }
        }
    }

    private func send(_ offer: SyncDeviceOffer) {
        guard sending == nil, !store.busy else { return }
        sending = Task {
            defer { sending = nil }
            await store.run {
                try await offer.send(from: store)
                pending = nil
                step = .sent
            }
            if pending != nil { step = .failed(store.failure ?? .unavailable) }
        }
    }
}
#endif

#if os(iOS)
struct SyncTVPairSection: View {
    let store: SyncStore
    @Binding var pairing: String
    @State private var presenting = false

    var body: some View {
        Section {
            Button(.siloSyncPairTV, systemImage: "tv") { presenting = true }
                .disabled(store.busy)
        }
        .sheet(isPresented: $presenting, onDismiss: { pairing = "" }) {
            SyncPairingView(store: store, code: pairing, expected: .tv)
        }
    }
}

struct SyncTVInviteMenu: View {
    let store: SyncStore
    let account: SyncAccount
    @State private var selected: SyncPairedTV?
    @State private var pin = ""

    var body: some View {
        Menu(.siloSyncInviteTV) {
            ForEach(store.pairedTVs) { tv in
                Button { invite(tv) } label: { Text(verbatim: tv.name) }
            }
        }
        .disabled(store.busy)
        .alert(.siloSyncRequestPIN, isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { tv in
            SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin).keyboardType(.numberPad)
            Button(.siloSyncInviteTV) { invite(tv, entered: pin) }
            Button(.commonCancel, role: .cancel) { pin = "" }
        }
    }

    private func invite(_ tv: SyncPairedTV, entered: String = "") {
        pin = ""
        Task {
            await store.run {
                do { try await store.invite(tv, account: account, pin: entered) }
                catch SyncFailure.profilePINRequired { selected = tv; throw CancellationError() }
            }
        }
    }
}
#endif
