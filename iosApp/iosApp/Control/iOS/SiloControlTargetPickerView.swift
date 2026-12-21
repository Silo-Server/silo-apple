#if os(iOS)
import SwiftUI

struct SiloControlTargetPickerView: View {
    let request: SiloControlPlaybackRequest?
    let controller: SiloControlClient
    /// When provided for a play request, called synchronously on tap before
    /// dismissing so the caller can open the remote sheet cleanly once the
    /// picker sheet finishes dismissing while connect + handoff run in parallel.
    var onStartPlay: ((SiloControlTarget, SiloControlPlaybackRequest) -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    private var browser: SiloControlBrowser { controller.browser }
    @State private var searchTimedOut = false
    @State private var showingDevices = false
    @State private var coverId = UUID()
    /// Read once: the picker lives for one search.
    @State private var rememberedRoku = SiloControlClient.rememberedRoku
    private let pairingKeys = SiloControlPairingKeys()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if !displayedTargets.isEmpty {
                    foundList
                } else if searchTimedOut {
                    emptyState
                } else {
                    searchingState
                }
            }
            .siloSheetBackground()
            .statusColumnSheetWidth()
            .navigationTitle(Text(.castPickerRemoteControl))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonDone) { dismiss() }
                }
            }
            .safeAreaInset(edge: .top) {
                if request == nil, SiloRemoteDevices.shared.snapshot?.sources.isEmpty == false {
                    Button { showingDevices = true } label: {
                        Label(.remoteDevicesTitle, systemImage: "rectangle.on.rectangle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal)
                }
            }
            .sheet(isPresented: $showingDevices) {
                SiloRemoteDevicesView(preferredSession: controller.state?.sessionId)
            }
            .onAppear { SiloRemoteDevices.shared.cover(coverId, isVisible: true) }
            .onDisappear { SiloRemoteDevices.shared.cover(coverId, isVisible: false) }
            .onChange(of: SiloRemoteDevices.shared.joining?.id) { _, id in
                if id != nil { dismiss() }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                browser.start()
                searchTimedOut = false
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { searchTimedOut = true }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents(displayedTargets.count > 3 ? [.medium, .large] : [.medium])
    }

    private var searchingState: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(.castPickerSearching)
                .font(.headline)
                .foregroundStyle(Color.siloSecondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(.castPickerNoneFound, systemImage: "tv")
        } description: {
            Text(missingRokuHint ?? LocalizedStringResource.remotePickerNoneFoundHint)
        }
    }

    /// The phone can't open Silo on a Roku, so when the Roku it last
    /// controlled hasn't turned up by the end of the search, the picker says
    /// how to bring it back.
    private var missingRokuHint: LocalizedStringResource? {
        guard searchTimedOut, let roku = rememberedRoku, !browser.found.contains(where: { $0.id == roku.id }) else { return nil }
        return .remotePickerRokuMissing(roku.name)
    }

    private var foundList: some View {
        let targets = displayedTargets
        return List(targets) { target in
            Button {
                if let request {
                    if let onStartPlay {
                        onStartPlay(target, request)
                        dismiss()
                    } else {
                        controller.startPlay(on: target, request: request, presentRemote: true)
                        dismiss()
                    }
                } else {
                    Task {
                        await controller.connect(to: target)
                        dismiss()
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "tv")
                        .font(.title3)
                        .foregroundStyle(Color.siloOnSurface)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color.siloChromeRestingFill))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(target.pickerTitle).font(.headline)
                            if let suffix = target.distinguishingSuffix(in: targets) {
                                Text(verbatim: suffix)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(Color.siloSecondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        let status = statusText(for: target)
                        HStack(spacing: 4) {
                            if let label = target.deviceLabel {
                                Text(verbatim: label)
                                if status != nil { Text(verbatim: "·") }
                            }
                            status
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSecondaryText)
                    }

                    Spacer()

                    if controller.isConnecting && controller.activeTarget?.id == target.id {
                        ProgressView().accessibilityLabel(Text(.remotePickerConnecting))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled((request != nil && target.protocolVersion < 2)
                      || (target.transport.isRoku && !target.targetsActiveServer)
                      || (controller.isConnecting && controller.activeTarget?.id == target.id))
            .listRowBackground(Color.siloSurface)
        }
        .safeAreaInset(edge: .bottom) {
            if let missingRokuHint {
                Text(missingRokuHint)
                    .font(.footnote)
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.bottom, 12)
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func statusText(for target: SiloControlTarget) -> Text? {
        if target.transport.isRoku && !target.targetsActiveServer { return Text(.castRemoteErrorDifferentServer) }
        if target.transport == .sealed, pairingKeys.key(for: target) == nil {
            return Text(.remotePickerScanPairing)
        }
        if request != nil, target.protocolVersion < 2 { return Text(.castPickerUpdateTv) }
        if target.isPlaying { return Text(.castPickerPlayingNow).foregroundStyle(Color.siloPrimary) }
        guard let serverName = target.serverName else { return nil }
        return target.targetsActiveServer ? Text(verbatim: serverName) : Text(.castPickerTemporaryServer)
    }

    private var displayedTargets: [SiloControlTarget] {
        guard request == nil else { return browser.found }
        guard ServerRegistry.shared.activeServer != nil else { return [] }
        return browser.found.filter(\.targetsActiveServer)
    }
}

#if DEBUG
#Preview("Searching") {
    SiloControlTargetPickerView(request: nil, controller: SiloControlClient())
}
#endif
#endif
