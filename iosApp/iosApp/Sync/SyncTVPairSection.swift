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
    @State private var answered = false
    #if os(iOS)
    @Environment(TVPairingBrowser.self) private var browser: TVPairingBrowser?
    @State private var nearby: DiscoveredTV?
    #endif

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
        _scanning = State(initialValue: expected != .tv && code.isEmpty && DataScannerViewController.isSupported &&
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
        // An alert closed without a button still counts as seen: the page then offers Allow itself.
        .alert(question.title, isPresented: Binding(get: { stage == 1 && !answered }, set: { if !$0 { answered = true } })) {
            Button(.tvPairingAllow) {
                answered = true
                allow()
            }
            Button(.companionDeny, role: .cancel) {
                answered = true
                dismiss()
            }
        } message: {
            Text(verbatim: question.message)
        }
        .sensoryFeedback(trigger: stage) { _, stage in
            switch stage {
            case 1: .warning
            case 2: .success
            case 3: .error
            default: nil
            }
        }
        .task(id: input) {
            guard !input.isEmpty, case .connecting = step else { return }
            await connect()
        }
        .onChange(of: phase) { _, phase in if phase == .background { dismiss() } }
        .onDisappear {
            sending?.cancel()
            if let pending {
                // Declining Add a Device lets the waiting device release its relay slot.
                var reason = "user_cancelled"
                // A transfer already under way is interrupted, not declined.
                if case .device = step, sending == nil { reason = "declined" }
                Task { try? await pending.send("cancel", ["reason": reason]) }
            }
        }
    }

    @ViewBuilder private var review: some View {
        #if os(iOS)
        if case let .tv(name, coordinator) = step {
            CompanionPairingCard(name: name, coordinator: coordinator) { dismiss() }
        } else if let nearby {
            CompanionPairingCard(tv: nearby, alreadyChosen: true, onDismiss: { dismiss() })
        } else {
            navigation
        }
        #else
        navigation
        #endif
    }

    @ViewBuilder private var navigation: some View {
        if expected == .device {
            pairingPage.navigationBarBackButtonHidden(true)
        } else {
            NavigationStack { pairingPage }
        }
    }

    private var pairingPage: some View {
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

    private var title: LocalizedStringResource {
        switch step {
        case .pageReview: return .siloSyncTitle
        case .device, .sent: return .siloSyncPersonalDevice
        default:
            switch expected {
            case .tv: return .siloSyncPairTV
            case .device: return .siloSyncPersonalDevice
            case .page: return .siloSyncPage
            case nil: return .siloSyncCodeAccess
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
                    Button(.siloSyncTvPairingLink) {
                        scanning = false
                    }
                }
            }
        } else {
            form
        }
        #else
        form
        #endif
    }

    /// 1 while a scanned request waits for an answer, 2 once sent, 3 on failure.
    private var stage: Int {
        switch step {
        case .pageReview, .device: 1
        case .sent: 2
        case .failed: 3
        default: 0
        }
    }

    /// What the scanned code asks for, in the words of the alert. Silo's own text comes
    /// first; a name the other device supplied follows it, cleaned and in quotes.
    private var question: (title: Text, message: String) {
        switch step {
        case .device(let offer):
            let name = SyncDevicePeer.display(offer.peer.name)
            let prompt = AppLanguage.string(.siloSyncTransferPrompt)
            return (Text(.siloSyncReviewDeviceTitle), name.isEmpty ? prompt : prompt + "\n\n“" + name + "”")
        default:
            return (Text(.siloSyncReviewPageTitle), AppLanguage.string(.siloSyncReviewPage) + "\n\n" + SyncServices.selected.page)
        }
    }

    private func allow() {
        switch step {
        case .pageReview(let channel):
            // The session needs the store to itself. While it is busy the page offers Allow again.
            guard !store.busy else { return }
            pending = nil
            step = .page(channel)
        case .device(let offer):
            send(offer)
        default:
            break
        }
    }

    @ViewBuilder private var form: some View {
        switch step {
        case .connecting where input.isEmpty:
            Form {
                #if os(iOS)
                if expected == .tv {
                    Text(.siloSyncTvNearbyHelp).foregroundStyle(.secondary)
                    // Sign-in adverts require a verified matching server.
                    // Only setup adverts can accept the general chooser.
                    if let browser {
                        let choices = browser.found.filter { $0.state == .setup }
                        if !choices.isEmpty {
                            Section(.setupFoundNearby) {
                                ForEach(choices) { tv in
                                    Button {
                                        browser.consumeOffer(for: tv)
                                        nearby = tv
                                    } label: {
                                        Label {
                                            Text(verbatim: SyncDevicePeer.display(tv.name))
                                        } icon: { Image(systemName: "tv") }
                                    }
                                    .disabled(store.busy)
                                }
                            }
                        }
                    }
                }
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    Button(.siloSyncScan, systemImage: "qrcode.viewfinder") {
                        draft = ""
                        scanning = true
                    }
                }
                #endif
                let placeholder: LocalizedStringResource = switch expected {
                case .tv: .siloSyncPairCode
                case .device: .siloSyncDeviceLink
                default: .siloSyncTvPairingLink
                }
                SecureField(AppLanguage.string(placeholder), text: $draft)
                    .autocorrectionDisabled()
                Button(.companionContinue) {
                    input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft = ""
                }.disabled(draft.isEmpty || store.busy)
            }
        case .pageReview:
            ContentUnavailableView {
                Label(.siloSyncReviewPageTitle, systemImage: "safari")
            } description: {
                Text(verbatim: SyncServices.selected.page)
            } actions: {
                if answered { Button(.tvPairingAllow) { allow() }.disabled(store.busy) }
            }
        case .device(let offer):
            ContentUnavailableView {
                Label(.siloSyncReviewDeviceTitle, systemImage: "person.badge.key")
            } description: {
                Text(verbatim: SyncDevicePeer.display(offer.peer.name))
            } actions: {
                // The alert is gone once answered: a send that couldn't start or didn't finish is retried here.
                if sending != nil {
                    ProgressView()
                } else if answered {
                    Button(.tvPairingAllow) { send(offer) }.disabled(store.busy)
                }
            }
        case .sent:
            ContentUnavailableView {
                Label(.siloSyncDeviceAdded, systemImage: "checkmark.circle")
            }
        case .failed(let failure):
            ContentUnavailableView {
                Label(.siloSyncTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(SyncSettings.error(failure))
            } actions: {
                if expected != nil {
                    Button(.commonTryAgain) {
                        input = ""
                        step = .connecting
                    }
                }
            }
        default:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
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
            if (try? SyncJoin(input)) != nil { throw SyncFailure.serverCodeInPairing }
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
struct SyncTVInviteMenu: View {
    let store: SyncStore
    let account: SyncAccount
    var destination: SyncPairedTV? = nil
    @State private var selected: SyncPairedTV?
    @State private var pin = ""
    @State private var invited: Set<String> = []

    private func inviteKey(for tv: SyncPairedTV) -> String {
        "\(account.id)/\(tv.id)"
    }

    private var hasInvitedForAccount: Bool {
        store.pairedTVs.contains { invited.contains(inviteKey(for: $0)) }
    }

    var body: some View {
        Group {
            if let destination {
                invitationButton(destination, title: account.displayLabel)
            } else {
                Menu {
                    ForEach(store.pairedTVs) { tv in
                        invitationButton(tv, title: tv.name)
                    }
                } label: {
                    if !hasInvitedForAccount {
                        Text(.siloSyncInviteTV)
                    } else {
                        Label(.siloSyncInviteTV, systemImage: "checkmark.circle.fill")
                    }
                }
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

    private func invitationButton(_ tv: SyncPairedTV, title: String) -> some View {
        let sent = invited.contains(inviteKey(for: tv))
        return Button { invite(tv) } label: {
            if sent {
                Label(title, systemImage: "checkmark")
            } else {
                Text(verbatim: title)
            }
        }
        .disabled(sent)
    }

    private func invite(_ tv: SyncPairedTV, entered: String = "") {
        pin = ""
        let key = inviteKey(for: tv)
        Task {
            await store.run {
                do {
                    try await store.invite(tv, account: account, pin: entered)
                    invited.insert(key)
                } catch SyncFailure.profilePINRequired {
                    selected = tv
                    throw CancellationError()
                }
            }
        }
    }
}
#endif
