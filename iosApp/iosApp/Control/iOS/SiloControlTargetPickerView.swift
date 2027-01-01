#if os(iOS)
import SwiftUI

struct SiloControlTargetPickerView: View {
    let request: SiloControlPlaybackRequest?
    /// The channel to play, in place of a title.
    var channel: LiveTVChannel?
    let controller: SiloControlClient
    /// When provided for a play request, called synchronously on tap before
    /// dismissing so the caller can open the remote sheet cleanly once the
    /// picker sheet finishes dismissing while connect + handoff run in parallel.
    var onStartPlay: ((SiloControlTarget, SiloControlPlaybackRequest) -> Void)? = nil
    /// The viewer chose an AirPlay TV for the play request: this device plays
    /// it, and the picture goes there. Called before dismissing, too.
    var onPlayOverAirPlay: ((SiloControlPlaybackRequest) -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    private var browser: SiloControlBrowser { controller.browser }
    @State private var searchTimedOut = false
    /// Read once: the picker lives for one search.
    @State private var rememberedRoku = SiloControlClient.rememberedRoku
    private let pairingKeys = SiloControlPairingKeys()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            foundList
                .siloSheetBackground()
                .statusColumnSheetWidth()
                .navigationTitle(Text(plays ? .castPickerPlayOnSiloTv : .castPickerRemoteControl))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonDone) { dismiss() }
                    }
                }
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
        .presentationDetents((!activePlaybacks.isEmpty || displayedTargets.count + phones.count > 3) ? [.medium, .large] : [.medium])
    }

    /// It was opened to play something, not to control what plays.
    private var plays: Bool { request != nil || channel != nil }

    /// Play goes to a TV until the viewer lets go of it.
    private var canDisconnect: Bool { !plays && controller.remotePlaybackEngaged }

    private var activePlaybacks: [SiloRemoteDevice] {
        guard !plays, SiloRemoteDevices.shared.isAvailable else { return [] }
        return SiloRemoteDevices.shared.activeSources
    }

    /// A phone or tablet only has to have the app open. It asks whoever holds
    /// it.
    private var phones: [SiloRemoteDevice] {
        if channel != nil { return SiloRemoteDevices.shared.channelTargets }
        return request?.fileId == nil ? [] : SiloRemoteDevices.shared.launchTargets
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
        let playbacks = activePlaybacks
        return List {
            if !playbacks.isEmpty {
                Section {
                    ForEach(playbacks) { source in
                        SiloControlActivePlaybackRow(source: source) { control(source, among: targets) }
                        .listRowBackground(Color.siloChromeRestingFill)
                    }
                } header: {
                    Text(.castPickerPlayingNow)
                }
            }

            Section {
                if !targets.isEmpty {
                    ForEach(targets) { targetRow($0, in: targets) }
                } else if searchTimedOut {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.castPickerNoneFound).font(.subheadline.weight(.medium))
                        Text(missingRokuHint ?? LocalizedStringResource.remotePickerNoneFoundHint).font(.footnote)
                    }
                    .foregroundStyle(Color.siloSecondaryText)
                    .listRowBackground(Color.clear)
                } else {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(.castPickerSearching).font(.subheadline).foregroundStyle(Color.siloSecondaryText)
                    }
                    .listRowBackground(Color.clear)
                }
            } header: {
                if !playbacks.isEmpty { Text(.castRemoteChooseTv) }
            }

            if AirPlayRoute.isOffered, channel == nil {
                Section { airPlayRow }
            }

            if plays, !phones.isEmpty {
                Section {
                    ForEach(phones) { phoneRow($0) }
                } header: {
                    Text(.remoteDevicesPhones)
                }
            }

            if canDisconnect {
                Button(role: .destructive) { controller.disconnect() } label: {
                    Text(.remoteTurnOffControlMode).frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.siloChromeRestingFill)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !targets.isEmpty, let missingRokuHint {
                Text(missingRokuHint)
                    .font(.footnote)
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.bottom, 12)
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func phoneRow(_ phone: SiloRemoteDevice) -> some View {
        Button {
            if let channel {
                SiloRemoteDevices.shared.launch(channel, on: phone)
            } else if let request {
                SiloRemoteDevices.shared.launch(request, on: phone)
            }
            dismiss()
        } label: {
            HStack(spacing: 12) {
                rowSymbol(phone.symbol)
                Text(verbatim: phone.name).font(.headline)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.siloChromeRestingFill)
    }

    /// iOS shows its TVs only in its own list, so AirPlay is one row that
    /// opens it. The system's button covers the row and takes the tap.
    private var airPlayRow: some View {
        let name = AirPlayRoute.shared.device?.name
        return HStack(spacing: 12) {
            rowSymbol("airplay.video")
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "AirPlay").font(.headline)
                (name.map { Text(.castRemoteConnectedTo($0)) } ?? Text(.playerControlsAirPlayHint))
                    .font(.subheadline)
                    .foregroundStyle(name == nil ? Color.siloSecondaryText : Color.siloPrimary)
            }
            Spacer()
        }
        .accessibilityHidden(true)
        .overlay {
            AirPlayRoutePicker(
                onPresentingRoutes: { presenting in
                    Task {
                        if presenting {
                            await AirPlayRoute.shared.listOpened()
                        } else if await AirPlayRoute.shared.listClosed() {
                            airPlayChosen()
                        }
                    }
                },
                tintColor: .clear, activeTintColor: .clear
            )
            .accessibilityValue(name.map { Text(.castRemoteConnectedTo($0)) } ?? Text(verbatim: ""))
            .accessibilityIdentifier("remote.airplay")
        }
        .listRowBackground(Color.siloChromeRestingFill)
    }

    private func airPlayChosen() {
        // Play goes to what the viewer chose last, so a remembered Silo TV
        // that is still being looked for may not come back either.
        controller.disconnect()
        guard let request, let onPlayOverAirPlay else { return }
        onPlayOverAirPlay(request)
        dismiss()
    }

    private func rowSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.title3)
            .foregroundStyle(Color.siloOnSurface)
            .frame(width: 38, height: 38)
            .background(Circle().fill(Color.siloChromeRestingFill))
            .accessibilityHidden(true)
    }

    private func targetRow(_ target: SiloControlTarget, in targets: [SiloControlTarget]) -> some View {
        Button {
            if let channel {
                controller.startPlay(on: target, channel: channel)
                dismiss()
            } else if let request {
                if let onStartPlay {
                    onStartPlay(target, request)
                    dismiss()
                } else {
                    controller.startPlay(on: target, request: request, presentRemote: true)
                    dismiss()
                }
            } else if target.isPlaying || controller.activeTarget?.id == target.id {
                showRemote(for: target)
            } else {
                Task {
                    await controller.connect(to: target)
                    dismiss()
                }
            }
        } label: {
            HStack(spacing: 12) {
                rowSymbol("tv")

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
        .disabled((plays && target.protocolVersion < 2)
                  || (target.transport.isRoku && !target.targetsActiveServer)
                  || (controller.isConnecting && controller.activeTarget?.id == target.id))
        .listRowBackground(Color.siloChromeRestingFill)
    }

    /// A TV this phone can't reach by itself is still controlled through the
    /// server.
    private func control(_ source: SiloRemoteDevice, among targets: [SiloControlTarget]) {
        let screens = SiloRemoteDevices.shared.snapshot?.participants(source) ?? [source]
        let tv = ([source] + screens).filter(\.isTV).lazy
            .compactMap { SiloControlBrowser.match($0, in: targets) }
            .first { $0.transport != .sealed || pairingKeys.key(for: $0) != nil }
        if let tv {
            showRemote(for: tv, otherwise: source.sessionId)
        } else {
            SiloRemotePickerPresenter.present(replacing: dismiss, session: source.sessionId)
        }
    }

    /// Shows the full remote for `target`, connecting to it first if needed.
    /// - Parameter session: What to show instead if that fails.
    private func showRemote(for target: SiloControlTarget, otherwise session: String? = nil) {
        let controller = controller
        SiloRemotePickerPresenter.close(dismiss) {
            if await controller.connect(to: target) {
                controller.showRemoteControl()
            } else if let session {
                SiloRemotePickerPresenter.present(session: session)
            }
        }
    }

    private func statusText(for target: SiloControlTarget) -> Text? {
        if target.transport.isRoku && !target.targetsActiveServer { return Text(.castRemoteErrorDifferentServer) }
        if target.transport == .sealed, pairingKeys.key(for: target) == nil {
            return Text(.remotePickerScanPairing)
        }
        if plays, target.protocolVersion < 2 { return Text(.castPickerUpdateTv) }
        if target.isPlaying { return Text(.castPickerPlayingNow).foregroundStyle(Color.siloPrimary) }
        guard let serverName = target.serverName else { return nil }
        return target.targetsActiveServer ? Text(verbatim: serverName) : Text(.castPickerTemporaryServer)
    }

    private var displayedTargets: [SiloControlTarget] {
        guard !plays else { return browser.found }
        guard ServerRegistry.shared.activeServer != nil else { return [] }
        return browser.found.filter(\.targetsActiveServer)
    }
}

private struct SiloControlActivePlaybackRow: View {
    let source: SiloRemoteDevice
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var artwork = SiloControlArtworkResolver()
    @State private var spoilers = EpisodeSpoilerPreferences.shared

    private var detail: ItemDetail? {
        artwork.artworkContentId == source.contentId ? artwork.detail : nil
    }

    private var title: String? {
        source.channelTitle ?? detail.flatMap { SiloControlPendingLaunch.MetadataSeed.from($0).title }
    }

    private var rooms: String {
        SiloRemoteDevices.shared.roomNames(for: source)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize {
                    thumbnail
                        .frame(width: 38)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 3) {
                    if let title {
                        Text(verbatim: title)
                            .font(.headline)
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                        Text(.castPlayingOn(rooms))
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    } else {
                        Text(.castPlayingOn(rooms))
                            .font(.headline)
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                        Text(.remoteDevicesTitle)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: source.contentId) {
            await artwork.resolve(contentId: source.contentId)
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        let slot = artwork.artworkContentId == source.contentId ? (artwork.tilePosterSlot ?? artwork.posterSlot) : nil
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        if let channel = source.channel {
            LiveTVChannelTile(channel: channel, size: 38)
        } else if let slot, !slot.url.isEmpty {
            AsyncImageView(url: slot.url, contentMode: .fill)
                .episodeSpoilerBlur(slot.hidesSpoiler(with: spoilers.settings))
                .frame(width: 34, height: 50)
                .clipShape(shape)
                .overlay { shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
        } else {
            shape
                .fill(Color.siloChromeRestingFill)
                .frame(width: 34, height: 50)
                .overlay {
                    Image(systemName: SiloRemoteRoomsButton.symbol)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.siloOnSurface)
                }
        }
    }
}

#if DEBUG
#Preview("Searching") {
    SiloControlTargetPickerView(request: nil, controller: SiloControlClient())
}
#endif
#endif
