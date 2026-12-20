import SwiftUI

#if !os(tvOS)
/// Bring your watch history on iPhone, iPad and Mac, inside a navigation
/// stack (the introduction's, or a sheet from Settings → Getting started).
/// See ``WatchHistoryImportModel``.
struct WatchHistoryImportView: View {
    @State private var model: WatchHistoryImportModel
    /// Done: `started` is true once an import or a service's imports began.
    let onFinish: (_ started: Bool) -> Void
    @Environment(\.openURL) private var openURL

    @MainActor
    init(model: WatchHistoryImportModel? = nil, onFinish: @escaping (_ started: Bool) -> Void) {
        _model = State(initialValue: model ?? WatchHistoryImportModel())
        self.onFinish = onFinish
    }

    var body: some View {
        content
            .background { SettingsBackdrop() }
            .navigationTitle(Text(.historyImportTitle))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task {
                if model.loadState == .loading { await model.load() } else { model.resume() }
            }
            .onDisappear { model.stop() }
            .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            message(.historyImportLoadFailed) {
                Button(.commonRetry) { Task { await model.load() } }
                    .buttonStyle(.marquee(.glass, fullWidth: false))
            }
        case .unavailable:
            message(.historyImportUnavailable) {
                Button(.historyImportContinue) { onFinish(false) }
                    .buttonStyle(.marquee(.glass, fullWidth: false))
            }
        case .ready:
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    flowContent
                    if let error = model.errorText {
                        MarqueeErrorText(error)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .animation(.snappy, value: model.flow)
        }
    }

    private func message<Actions: View>(_ text: LocalizedStringResource,
                                        @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 16) {
            Text(text).multilineTextAlignment(.center)
            actions()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var flowContent: some View {
        switch model.flow {
        case .choosing:
            choosing
        case .form(let option):
            form(option)
        case .plexSignIn(let pin):
            plexSignIn(pin)
        case .choosePlexServer(_, let servers):
            serverList(servers.map { ($0.id, $0.name) }) { id in
                if let server = servers.first(where: { $0.id == id }) { Task { await model.choosePlexServer(server) } }
            }
        case .chooseEmbyServer(_, let servers):
            serverList(servers.map { ($0.id, $0.name) }) { id in
                if let server = servers.first(where: { $0.id == id }) { Task { await model.chooseEmbyServer(server) } }
            }
        case .deviceCode(_, let name, let auth):
            deviceCode(name: name, auth: auth)
        case .apiKey(_, let name):
            apiKey(name: name)
        case .needsWeb(let name):
            Text(.historyImportNeedsWeb(name)).font(.callout).foregroundStyle(.secondary)
            backButton
        case .importing(let run):
            importing(run)
        case .serviceSyncing(let name, let run):
            serviceSyncing(name: name, run: run)
        }
    }

    // MARK: Choosing

    private var choosing: some View {
        let admin = model.options.filter { if case .adminSource = $0 { true } else { false } }
        let services = model.options.filter { if case .watchService = $0 { true } else { false } }
        let own = model.options.filter { !admin.contains($0) && !services.contains($0) }
        return VStack(alignment: .leading, spacing: 18) {
            Text(.historyImportLead)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            optionGroup(.historyImportAdminSources, admin)
            optionGroup(.historyImportOwnServers, own)
            optionGroup(.historyImportWatchServices, services)
        }
    }

    @ViewBuilder
    private func optionGroup(_ title: LocalizedStringResource, _ options: [WatchHistoryOption]) -> some View {
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                TheatreGlassSection {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                        if index > 0 { TheatreGlassDivider(inset: 54) }
                        TheatreGlassActionRow(title: Self.title(option), subtitle: Self.caption(option),
                                              systemImage: Self.symbol(option), showsChevron: true) {
                            Task { await model.choose(option) }
                        }
                        .disabled(model.isWorking)
                    }
                }
            }
        }
    }

    static func title(_ option: WatchHistoryOption) -> LocalizedStringResource {
        switch option {
        case .adminSource(_, let name, _, _): .verbatim(name)
        case .ownPlex: .historyImportPlexAccount
        case .embyConnect: .historyImportEmbyConnect
        case .embyServer: .historyImportEmbyServer
        case .jellyfinServer: .historyImportJellyfinServer
        case .watchService(_, let name): .verbatim(name)
        }
    }

    static func caption(_ option: WatchHistoryOption) -> LocalizedStringResource? {
        switch option {
        case .adminSource(_, _, let type, _): type == "plex" ? .historyImportSourcePlex : .historyImportSourceEmby
        case .ownPlex: .historyImportPlexAccountCaption
        case .embyConnect: .historyImportEmbyConnectCaption
        case .embyServer, .jellyfinServer: .historyImportServerCaption
        case .watchService: .historyImportWatchServiceCaption
        }
    }

    static func symbol(_ option: WatchHistoryOption) -> String {
        switch option {
        case .adminSource: "server.rack"
        case .ownPlex, .embyConnect: "person.crop.circle"
        case .embyServer, .jellyfinServer: "externaldrive.connected.to.line.below"
        case .watchService: "arrow.triangle.2.circlepath"
        }
    }

    // MARK: Signing in

    @ViewBuilder
    private func form(_ option: WatchHistoryOption) -> some View {
        Text(Self.title(option)).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
        VStack(spacing: 12) {
            if option == .embyServer || option == .jellyfinServer {
                field(.historyImportServerUrl, text: $model.serverURL, keyboard: .URL)
            }
            field(option == .embyConnect ? .historyImportEmailOrUsername : .historyImportUsername,
                  text: $model.username, keyboard: .default)
            SecureField(text: $model.password) {
                Text(option == .embyServer || isEmbySource(option) ? .historyImportPasswordOptional : .historyImportPassword)
            }
            // Another server's password: not offered to iOS as this
            // server's sign-in, so Passwords doesn't save it under Silo's address.
            .textContentType(nil)
            .modifier(FieldChrome())
        }
        Button {
            Task { await model.submitForm() }
        } label: {
            Text(option == .embyConnect ? .historyImportFindServers : .historyImportStart)
        }
        .buttonStyle(.marquee(.primary, isLoading: model.isWorking))
        .disabled(!model.canSubmitForm)
        backButton
    }

    private func isEmbySource(_ option: WatchHistoryOption) -> Bool {
        if case .adminSource(_, _, "emby", _) = option { return true }
        return false
    }

    private enum Keyboard { case `default`, URL }

    private func field(_ label: LocalizedStringResource, text: Binding<String>, keyboard: Keyboard) -> some View {
        TextField(text: text) { Text(label) }
            .textContentType(nil)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(keyboard == .URL ? .URL : .default)
            #endif
            .modifier(FieldChrome())
    }

    private func plexSignIn(_ pin: HistoryImportPlexPin) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.plexSourceName.map { .verbatim($0) } ?? .historyImportPlexAccount)
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(.historyImportPlexContinue).font(.callout).foregroundStyle(.secondary)
            if let url = model.plexAuthURL {
                Button { openURL(url) } label: { Text(.historyImportSignInWithPlex) }
                    .buttonStyle(.marquee(.primary))
            }
            HStack(spacing: 8) {
                ProgressView()
                Text(.historyImportWaitingForPlex).font(.footnote).foregroundStyle(.secondary)
            }
            backButton
        }
    }

    private func serverList(_ servers: [(id: String, name: String)], choose: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(.historyImportChooseServer).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            if servers.isEmpty {
                Text(.historyImportNoServers).font(.callout).foregroundStyle(.secondary)
            } else {
                TheatreGlassSection {
                    ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                        if index > 0 { TheatreGlassDivider(inset: 54) }
                        TheatreGlassActionRow(title: .verbatim(server.name), subtitle: nil,
                                              systemImage: "server.rack", showsChevron: true) { choose(server.id) }
                            .disabled(model.isWorking)
                    }
                }
            }
            backButton
        }
    }

    private func deviceCode(name: String, auth: WatchProviderDeviceAuth) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: name).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text(.historyImportDeviceCodeLead(name)).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: auth.userCode)
                .font(.system(.largeTitle, design: .monospaced).weight(.bold))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))
                .accessibilityLabel(Text(verbatim: auth.userCode.map(String.init).joined(separator: " ")))
            if let url = URL(string: auth.verificationUrl) {
                Button { openURL(url) } label: { Text(.historyImportOpenProvider(name)) }
                    .buttonStyle(.marquee(.primary))
            }
            HStack(spacing: 8) {
                ProgressView()
                Text(.historyImportWaitingForApproval).font(.footnote).foregroundStyle(.secondary)
            }
            backButton
        }
    }

    private func apiKey(name: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: name).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text(.historyImportApiKeyLead(name)).font(.callout).foregroundStyle(.secondary)
            SecureField(text: $model.apiKeyText) { Text(.historyImportApiKey) }
                .textContentType(nil)
                .modifier(FieldChrome())
            Button { Task { await model.submitAPIKey() } } label: { Text(.historyImportConnect) }
                .buttonStyle(.marquee(.primary, isLoading: model.isWorking))
                .disabled(model.apiKeyText.isEmpty || model.isWorking)
            backButton
        }
    }

    // MARK: Progress

    private func importing(_ run: HistoryImportRun) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label {
                Text(Self.status(run)).font(.title2.weight(.bold))
            } icon: {
                if run.terminal {
                    Image(systemName: run.status == "completed" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                } else {
                    ProgressView()
                }
            }
            .accessibilityAddTraits(.updatesFrequently)
            if let message = run.errorMessage, run.status == "failed" {
                Text(verbatim: message).font(.callout).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                metric(.historyImportMetricMatched, run.matched)
                metric(.historyImportMetricHistory, run.historyCreated)
                metric(.historyImportMetricProgress, run.progressUpdated)
                metric(.historyImportMetricWatchlist, run.watchlistAdded)
                metric(.historyImportMetricFavorites, run.favoritesImported)
                metric(.historyImportMetricRatings, run.ratingsImported)
                metric(.historyImportMetricUnmatched, run.unmatched)
            }
            if !run.terminal {
                Text(.historyImportKeepsGoing).font(.footnote).foregroundStyle(.secondary)
            }
            doneButton
        }
    }

    static func status(_ run: HistoryImportRun) -> LocalizedStringResource {
        switch run.status {
        case "queued": .historyImportQueued
        case "completed": .historyImportCompleted
        case "failed", "cancelled": .historyImportDidNotFinish
        default: .historyImportRunning
        }
    }

    private func metric(_ label: LocalizedStringResource, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: LocaleFormat.integer(value)).font(.title3.weight(.semibold).monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.07)))
        .accessibilityElement(children: .combine)
    }

    private func serviceSyncing(name: String, run: WatchProviderSyncRun?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label {
                Text(.historyImportServiceOn(name)).font(.title3.weight(.bold))
            } icon: {
                Image(systemName: "checkmark.circle.fill")
            }
            if let run {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    metric(.historyImportMetricHistory, run.inboundWatchedImported)
                    metric(.historyImportMetricProgress, run.inboundProgressImported)
                    metric(.historyImportMetricWatchlist, run.inboundWatchlistImported)
                    metric(.historyImportMetricFavorites, run.inboundFavoritesImported)
                    metric(.historyImportMetricRatings, run.inboundRatingsImported)
                }
            }
            Text(.historyImportServiceKeepsSyncing(name)).font(.footnote).foregroundStyle(.secondary)
            doneButton
        }
    }

    // MARK: Buttons

    private var doneButton: some View {
        Button { onFinish(model.started) } label: { Text(.historyImportDone) }
            .buttonStyle(.marquee(.primary))
    }

    private var backButton: some View {
        Button(.historyImportOtherSource) { model.backToSources() }
            .buttonStyle(.marquee(.plain))
            .disabled(model.isWorking)
    }
}

/// The filled field the sign-in forms use.
private struct FieldChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.08)))
    }
}
#endif
