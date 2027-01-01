#if os(iOS) || os(tvOS)
import SwiftUI
#endif

#if os(tvOS)
/// The rooms as rows with a check. Select turns one on or off, and holding it
/// offers playing only there. Nothing is ever disabled, so focus stays put.
struct SiloRemoteTVPicker: View {
    let preferredSession: String?
    var devices = SiloRemoteDevices.shared
    /// Also called when playback comes here or Remote goes away.
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var panel = UUID()
    @State private var order: [String] = []
    @State private var editing: SiloRemoteTVGroupDraft?

    private struct SiloRemoteTVGroupDraft: Identifiable {
        let id = UUID()
        var group: SiloRemoteSnapshot.Group?
        var rooms: Set<String>
    }

    var body: some View {
        SiloRemoteTVPanel {
            Text(.remoteDevicesTitle)
                .font(.title3.weight(.semibold))
                .padding(.bottom, 14)
            if devices.source != nil { playing } else { idle }
        }
        .overlay(alignment: .bottom) { failure }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: devices.rooms)
        .onExitCommand(perform: onClose)
        .hiddenBehindPlayerDialog(editing != nil)
        .tvFocusCover(item: editing) {
            SiloRemoteTVGroupEditor(group: $0.group, rooms: $0.rooms, devices: devices) { editing = nil }
        }
        .onAppear { devices.panel(panel, isVisible: true, session: preferredSession) }
        .onDisappear { devices.panel(panel, isVisible: false) }
        .onChange(of: devices.snapshot?.devices.map(\.id), initial: true) { arrange() }
        .onChange(of: devices.joining?.id) { _, id in if id != nil { onClose() } }
        .onChange(of: devices.isAvailable) { _, available in if !available { onClose() } }
    }

    private var failure: some View {
        ZStack {
            if let failure = devices.failure {
                SiloRemoteStatusPill(status: .failed(failure), dismiss: devices.dismissFailure).padding(24)
            }
        }
    }

    private var idle: some View {
        Label(.castRemoteIdleHint, systemImage: "play.tv")
            .foregroundStyle(.secondary)
            // There are no rows then, and Back only reaches what has focus.
            .focusable()
    }

    private func arrange() {
        guard let snapshot = devices.snapshot else { return }
        let on = devices.roomsOn
        let ids = snapshot.devices.map(\.id)
        order += (order.isEmpty ? ids.filter(on.contains) + ids.filter { !on.contains($0) } : ids).filter { !order.contains($0) }
    }

    @ViewBuilder private var playing: some View {
        let listed = order.compactMap { id in devices.roster?.devices.first { $0.id == id } }.filter { !devices.playsSomethingElse($0) && devices.canJoin($0) }
        let tvs = devices.availableTVs
        if tvs.count > 1 {
            SiloRemoteTVRow(symbol: "tv.and.hifispeaker.fill", name: Text(.remoteDevicesAll),
                            isOn: devices.roomsOn.isSuperset(of: tvs.map(\.id)), action: devices.toggleAllTVs)
        }
        ForEach(devices.snapshot?.groups ?? []) { group in
            let rooms = Set(listed.map(\.id)).intersection(group.deviceIds)
            SiloRemoteTVRow(symbol: "rectangle.3.group", name: Text(verbatim: group.name),
                            isOn: !rooms.isEmpty && devices.roomsOn == rooms) { devices.play(in: rooms) }
                .tvCardMenu {
                    [
                        TVCardMenuAction(title: AppLanguage.string(.remoteDevicesSave, locale: locale), systemImage: "pencil") {
                            editing = .init(group: group, rooms: Set(group.deviceIds))
                        },
                        TVCardMenuAction(title: AppLanguage.string(.remoteDevicesRemove, locale: locale),
                                         systemImage: "trash", isDestructive: true) {
                            devices.perform("delete_group", groupId: group.id)
                        },
                    ]
                }
        }
        ForEach(listed) { row($0) }
        if listed.count > 1 {
            SiloRemoteTVRow(symbol: "plus", name: Text(.remoteDevicesSave), isOn: nil) {
                editing = .init(group: nil, rooms: devices.roomsOn)
            }
            .padding(.top, 24)
        }
        if let source = devices.source {
            let title: LocalizedStringResource = devices.roomsOn.count > 1 ? .remoteDevicesStopAll : .castRemoteStopPlayback
            SiloRemoteTVRow(symbol: "stop.fill", name: Text(title), isOn: nil) { devices.perform("stop_all", from: source) }
        }
    }

    private func row(_ device: SiloRemoteDevice) -> some View {
        let isOn = devices.roomsOn.contains(device.id)
        let isJoining = isOn && devices.rooms.joining.contains(device.id)
        let status: Text? = if let problem = devices.rooms.problems[device.id] {
            Text(verbatim: SiloRemoteDevices.message(for: problem, [device.name]))
        } else if isJoining {
            Text(devices.rooms.isMoving ? .remoteDevicesMoving : .remoteDevicesJoining)
        } else if isOn {
            Text(devices.source.map(devices.isPaused) == true ? LocalizedStringResource.playerStatsPhasePaused : .playerStatsPhasePlaying)
        } else {
            nil
        }
        return SiloRemoteTVRow(
            symbol: device.symbol, name: devices.title(device), suffix: devices.roster?.suffix(device),
            status: status, isOn: isOn, isJoining: isJoining
        ) { devices.toggle(device.id) }
            .tvCardMenu {
                let isOnly = isOn || devices.roomsOn.count > 1
                return [TVCardMenuAction(
                    title: AppLanguage.string(isOnly ? .remoteDevicesOnly : .remoteDevicesMove, locale: locale),
                    systemImage: isOnly ? "1.circle" : "arrow.right"
                ) { devices.play(in: [device.id]) }]
            }
    }
}

/// The centered panel of the picker and its group editor. It hugs a short list
/// and scrolls a long one. The rows are narrow enough for a row's menu to open
/// beside it.
private struct SiloRemoteTVPanel<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10, content: content)
                .frame(width: 672)
                .padding(60)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: 792, height: min(contentHeight ?? 960, 960))
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .tvPlayerGlassPanel()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }
}

private struct SiloRemoteTVRow: View {
    let symbol: String
    let name: Text
    var suffix: String?
    var status: Text?
    /// Nil for a plain button.
    let isOn: Bool?
    var isJoining = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 24) {
                Image(systemName: symbol).frame(width: 48)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        name.font(.headline)
                        if let suffix { Text(verbatim: suffix).font(.caption.monospaced()).opacity(0.7) }
                    }
                    if let status { status.font(.caption).opacity(0.7) }
                }
                Spacer()
                if let isOn {
                    ZStack {
                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.title3)
                        if isJoining { SiloRemoteTVJoiningRing() }
                    }
                    .frame(width: 60)
                }
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, minHeight: 88)
        }
        .buttonStyle(SiloRemoteTVRowStyle())
        .accessibilityAddTraits(isOn == true ? .isSelected : [])
    }
}

private struct SiloRemoteTVJoiningRing: View {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isTVMenuOpen) private var isMenuOpen

    var body: some View {
        // The focused row is light.
        let color = isFocused || isMenuOpen ? Color.siloBackground : .siloOnSurface
        SiloControlLoadingRing(diameter: 58, lineWidth: 3, color: color, trackColor: color.opacity(0.18))
    }
}

private struct SiloRemoteTVRowStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isTVMenuOpen) private var isMenuOpen

    func makeBody(configuration: Configuration) -> some View {
        let isFocused = isFocused || isMenuOpen
        configuration.label
            .foregroundStyle(isFocused ? Color.siloBackground : Color.siloOnSurface)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(isFocused ? Color.siloOnSurface : .white.opacity(0.07)))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}

private struct SiloRemoteTVGroupEditor: View {
    let group: SiloRemoteSnapshot.Group?
    let devices: SiloRemoteDevices
    let onClose: () -> Void
    @State private var name: String
    @State private var rooms: Set<String>

    init(group: SiloRemoteSnapshot.Group?, rooms: Set<String>, devices: SiloRemoteDevices, onClose: @escaping () -> Void) {
        self.group = group
        self.devices = devices
        self.onClose = onClose
        _name = State(initialValue: group?.name ?? "")
        _rooms = State(initialValue: rooms)
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = devices.snapshot?.devices ?? []
        let chosen = devices.snapshot?.members(rooms, editing: group) ?? []
        SiloRemoteTVPanel {
            TextField(text: $name) { Text(.remoteDevicesName) }.padding(.bottom, 14)
            ForEach(known) { device in
                SiloRemoteTVRow(
                    symbol: device.symbol, name: devices.title(device), suffix: devices.snapshot?.suffix(device),
                    isOn: rooms.contains(device.id)
                ) { rooms.formSymmetricDifference([device.id]) }
            }
            Button(.remoteDevicesSave) {
                devices.perform("save_group", targets: chosen, name: trimmed, groupId: group?.id)
                onClose()
            }
            .disabled(trimmed.isEmpty || trimmed.count > 80 || !(2...16).contains(chosen.count))
            .padding(.top, 14)
        }
        .onExitCommand(perform: onClose)
    }
}
#endif

#if os(iOS) || os(tvOS)
struct SiloRemoteLaunchOverlay: View {
    let start: SiloRemoteStart?
    let title: String
    let incoming: SiloRemoteCommand?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = start != nil && incoming?.playbackAttemptId == start?.attemptId
        ZStack {
            if visible {
                Color.black.ignoresSafeArea()
                VStack(spacing: 20) {
                    #if os(tvOS)
                    SiloControlLoadingMark(size: 130)
                    #else
                    SiloControlLoadingMark(size: 88)
                    #endif
                    Text(incoming?.operationAction == "move" ? LocalizedStringResource.remoteDevicesMoving : .remoteDevicesJoining)
                        .font(.headline)
                    if !title.isEmpty {
                        Text(verbatim: title).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    SiloControlShimmerProgressBar().frame(maxWidth: 250)
                }
                .padding(.horizontal, 24)
                .multilineTextAlignment(.center)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: visible)
    }
}
#endif
