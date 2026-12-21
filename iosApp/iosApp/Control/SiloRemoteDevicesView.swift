#if os(iOS) || os(tvOS)
import SwiftUI

/// Keep controls bound to the exact source session. If a room changes title
/// while the panel is open, the next button press must address its new state.
struct SiloRemoteDevicesView: View {
    let preferredSession: String?
    var devices = SiloRemoteDevices.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedDeviceId: String?
    @State private var preview: TVPreview?
    @State private var editingId: String?

    private struct TVPreview {
        let source: SiloRemoteDevice
        let targets: [SiloRemoteDevice]
    }
    @State private var groupName = ""
    @State private var members = Set<String>()
    @State private var editing = false
    @State private var showProgress = false
    @State private var coverId = UUID()

    var body: some View {
        NavigationStack {
            List {
                if let snapshot = devices.snapshot {
                    let active = source(in: snapshot)
                    if snapshot.sources.count > 1 || active == nil {
                        sources(snapshot, selected: active)
                    }
                    if let source = active {
                        control(source, snapshot)
                        destinations(source, snapshot)
                        saved(source, snapshot)
                        stop(source)
                    } else if devices.pending == nil, snapshot.sources.isEmpty {
                        Label(.castPickerNoneFound, systemImage: "tv")
                            .foregroundStyle(.secondary)
                    }
                    if snapshot.devices.count > 1 {
                        editor(snapshot)
                    }
                }
            }
            #if os(tvOS)
            .frame(maxWidth: 1040)
            #endif
            .allowsHitTesting(devices.pending == nil)
            .navigationTitle(Text(.remoteDevicesTitle))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonDone) { dismiss() }
                }
            }
            #endif
            .safeAreaInset(edge: .top, spacing: 0) {
                status
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showProgress)
            }
        }
        .preferredColorScheme(.dark)
        .tint(.siloPrimary)
        .alert(Text(.remoteDevicesAll), isPresented: Binding(
            get: { preview != nil }, set: { if !$0 { preview = nil } }
        ), presenting: preview) { proposed in
            Button(.remoteDevicesAdd) {
                devices.perform("add", from: proposed.source, targets: proposed.targets.map(\.id))
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { proposed in
            Text(verbatim: proposed.targets.map(\.name).joined(separator: " · "))
        }
        #if os(iOS)
        .onAppear { devices.cover(coverId, isVisible: true) }
        .onDisappear { devices.cover(coverId, isVisible: false) }
        #endif
        .task(id: devices.pending?.id) {
            showProgress = false
            guard devices.pending != nil else { return }
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { showProgress = true }
        }
        .onChange(of: devices.snapshot?.devices, initial: true) { _, _ in
            if selectedDeviceId == nil, let snapshot = devices.snapshot {
                selectedDeviceId = initialDevice(in: snapshot)?.id
            }
        }
        .onChange(of: devices.joining?.id) { _, id in if id != nil { dismiss() } }
        .onChange(of: devices.snapshot?.selfId) { _, id in if id == nil { dismiss() } }
    }

    private func initialDevice(in snapshot: SiloRemoteSnapshot) -> SiloRemoteDevice? {
        if let preferredSession { return snapshot.devices.first { $0.sessionId == preferredSession } }
        return snapshot.sources.count == 1 ? snapshot.sources.first : nil
    }

    private func source(in snapshot: SiloRemoteSnapshot) -> SiloRemoteDevice? {
        let deviceId = selectedDeviceId ?? initialDevice(in: snapshot)?.id
        guard let selected = snapshot.devices.first(where: { $0.id == deviceId }) else { return nil }
        return snapshot.sources.first { $0.id == selected.id || ($0.groupId != nil && $0.groupId == selected.groupId) }
    }

    @ViewBuilder private var status: some View {
        if let failure = devices.failure {
            Label(failure, systemImage: "exclamationmark.circle")
                .font(.callout)
                .padding()
                .frame(maxWidth: .infinity)
                .background(.thinMaterial)
        } else if showProgress, let request = devices.pending {
            VStack(spacing: 10) {
                if request.action == "move" || request.action == "add" {
                    Text(request.action == "move" ? LocalizedStringResource.remoteDevicesMoving : .remoteDevicesJoining)
                        .font(.callout.weight(.medium))
                }
                SiloControlShimmerProgressBar()
            }
            .padding()
            .background(.thinMaterial)
            .transition(.opacity)
        }
    }

    private func sources(_ snapshot: SiloRemoteSnapshot, selected: SiloRemoteDevice?) -> some View {
        Section {
            ForEach(snapshot.sources) { device in
                Button { selectedDeviceId = device.id } label: {
                    HStack {
                        label(device, snapshot)
                        Spacer()
                        if selected?.id == device.id { Image(systemName: "checkmark") }
                    }
                }
            }
        }
    }

    private func control(_ source: SiloRemoteDevice, _ snapshot: SiloRemoteSnapshot) -> some View {
        Section {
            VStack(spacing: 12) {
                HStack {
                    label(source, snapshot)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(verbatim: PlayerTimeFormatter.formatHMS(devices.position(source)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                let paused = source.paused == true
                let intervals = SeekIntervalPreferences.shared.pair(for: .videoRemoteControl)
                HStack(spacing: 32) {
                    skip(.backward, seconds: intervals.backward, source: source)
                    Button { devices.perform(paused ? "play" : "pause", from: source) } label: {
                        Image(systemName: paused ? "play.circle.fill" : "pause.circle.fill")
                            .font(.largeTitle)
                            .frame(minWidth: 48, minHeight: 48)
                    }
                    .accessibilityLabel(Text(paused ? LocalizedStringResource.playerControlsPlay : .playerControlsPause))
                    skip(.forward, seconds: intervals.forward, source: source)
                }
                .mediaLayoutDirection()
                #if os(iOS)
                .buttonStyle(.borderless)
                #else
                .buttonStyle(.bordered)
                #endif
            }
            .padding(.vertical, 6)
        }
    }

    private func skip(_ direction: SeekDirection, seconds: Int, source: SiloRemoteDevice) -> some View {
        Button {
            let delta = direction == .backward ? -seconds : seconds
            devices.perform("seek", from: source, position: max(0, devices.position(source) + Double(delta)))
        } label: {
            Image(systemName: SeekIntervalLabel.symbolName(direction, seconds: seconds))
                .font(.title2)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(direction, seconds: seconds))
    }

    private func stop(_ source: SiloRemoteDevice) -> some View {
        Section {
            Button(role: .destructive) { devices.perform("stop_all", from: source) } label: {
                Label(source.groupId == nil ? LocalizedStringResource.castRemoteStopPlayback : .remoteDevicesStopAll,
                      systemImage: "stop.fill")
            }
        }
    }

    private func label(_ device: SiloRemoteDevice, _ snapshot: SiloRemoteSnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: device.isTV ? "tv" : "iphone")
                .frame(minWidth: 26)
                .foregroundStyle(.secondary)
            if device.id == snapshot.selfId {
                Text(.remoteDevicesThisDevice)
            } else {
                Text(verbatim: device.name)
                if snapshot.devices.contains(where: { $0.name == device.name && $0.id != device.id }) {
                    Text(verbatim: String(device.id.suffix(4))).monospaced().foregroundStyle(.secondary)
                }
            }
        }
        .font(.body.weight(.medium))
        .lineLimit(2)
    }

    @ViewBuilder private func targetRow<Actions: View>(_ device: SiloRemoteDevice, _ snapshot: SiloRemoteSnapshot,
                                                       @ViewBuilder actions: () -> Actions) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                label(device, snapshot).fixedSize(horizontal: true, vertical: false)
                Spacer()
                actions().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 10) {
                label(device, snapshot)
                HStack { actions() }
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .frame(minHeight: 52)
    }

    @ViewBuilder private func destinations(_ source: SiloRemoteDevice, _ snapshot: SiloRemoteSnapshot) -> some View {
        if source.groupId != nil {
            Section {
                ForEach(snapshot.participants(source)) { device in
                    targetRow(device, snapshot) {
                        Button(.remoteDevicesOnly) { devices.perform("only", from: source, targets: [device.id]) }
                        Button(.remoteDevicesRemove, role: .destructive) {
                            devices.perform("remove", from: source, targets: [device.id])
                        }
                    }
                }
            }
        }
        let idle = snapshot.devices.filter(\.isIdle)
        let tvs = idle.filter(\.isTV)
        Section {
            ForEach(idle) { device in
                targetRow(device, snapshot) {
                    if source.groupId == nil {
                        Button {
                            devices.perform("move", from: source, targets: [device.id])
                        } label: {
                            Text(device.id == snapshot.selfId ? LocalizedStringResource.remoteDevicesHere : .remoteDevicesMove)
                        }
                    }
                    Button(.remoteDevicesAdd) { devices.perform("add", from: source, targets: [device.id]) }
                }
            }
            if !tvs.isEmpty {
                Button { preview = TVPreview(source: source, targets: tvs) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tv.and.hifispeaker.fill")
                        Text(.remoteDevicesAll)
                    }
                }
            }
        }
    }

    @ViewBuilder private func saved(_ source: SiloRemoteDevice, _ snapshot: SiloRemoteSnapshot) -> some View {
        let active = Set(snapshot.participants(source).map(\.id))
        let idle = Set(snapshot.devices.filter(\.isIdle).map(\.id))
        ForEach(snapshot.groups) { group in
            let targets = group.deviceIds.filter { !active.contains($0) }
            Section {
                Button(.remoteDevicesAdd) { devices.perform("add", from: source, targets: targets) }
                    .disabled(targets.isEmpty || !idle.isSuperset(of: targets))
                Button {
                    editing = true
                    editingId = group.id
                    groupName = group.name
                    members = Set(group.deviceIds)
                } label: {
                    Label(.remoteDevicesSave, systemImage: "pencil")
                }
                Button(.remoteDevicesRemove, role: .destructive) {
                    devices.perform("delete_group", groupId: group.id)
                }
            } header: { Label(group.name, systemImage: "rectangle.3.group") }
        }
    }

    @ViewBuilder private func editor(_ snapshot: SiloRemoteSnapshot) -> some View {
        Section {
            if editing {
                TextField(text: $groupName) { Text(.remoteDevicesName) }
                ForEach(snapshot.devices) { device in
                    Button {
                        if !members.insert(device.id).inserted { members.remove(device.id) }
                    } label: {
                        HStack {
                            label(device, snapshot)
                            Spacer()
                            if members.contains(device.id) { Image(systemName: "checkmark") }
                        }
                    }
                }
                let name = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
                let selected = snapshot.devices.map(\.id).filter(members.contains)
                Button(.remoteDevicesSave) {
                    devices.perform("save_group", targets: selected, name: name, groupId: editingId)
                    editing = false
                }
                .disabled(name.isEmpty || name.count > 80 || !(2...16).contains(selected.count))
                Button(.commonCancel, role: .cancel) { editing = false }
            } else {
                Button {
                    editingId = nil
                    groupName = ""
                    members.removeAll()
                    editing = true
                } label: {
                    Label(.remoteDevicesSave, systemImage: "plus.rectangle.on.rectangle")
                }
            }
        }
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
