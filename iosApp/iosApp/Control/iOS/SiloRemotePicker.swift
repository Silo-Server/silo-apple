#if os(iOS)
import SwiftUI

/// Which rooms play. Each is a switch: it shows what the viewer wants at once,
/// and ``SiloRemoteDevices`` gets there. Nothing here waits, and nothing is
/// disabled because something else is under way.
struct SiloRemotePicker: View {
    let preferredSession: String?
    var devices = SiloRemoteDevices.shared
    let dismiss: () -> Void
    let setTall: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var panel = UUID()
    @State private var artwork = SiloControlArtworkResolver()
    @State private var channelInfo = SiloControlChannelInfo()
    @State private var tint: Color?
    /// Rows keep their place while the picker is open, whatever turns on.
    @State private var order: [String] = []
    @State private var editing: SiloRemoteGroupDraft?
    @State private var taps = 0
    @State private var refusals = 0
    @State private var pointsAtStop = false

    var body: some View {
        ScrollViewReader { scroll in
            content.onChange(of: refusals) { withAnimation(motion) { scroll.scrollTo(Self.stop) } }
        }
    }

    private static let stop = "stop"

    private var content: some View {
        // `arrange` can set the order before there are rows to read it, and
        // SwiftUI would then draw them with the old one.
        _ = order
        return Group {
            if let source = devices.source {
                playingContent(source)
            } else {
                idleContent
            }
        }
        .background { backdrop }
        .overlay(alignment: .bottom) { failure }
        .foregroundStyle(Color.siloOnSurface)
        .statusColumnSheetWidth()
        .preferredColorScheme(.dark)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.6), trigger: refusals)
        .sheet(item: $editing) { SiloRemoteGroupEditor(draft: $0, devices: devices) }
        .task(id: devices.source?.contentId) { await artwork.resolve(contentId: devices.source?.contentId) }
        .onChange(of: channelId, initial: true) { _, id in
            channelInfo.follow(id)
            // Channel up and down go through every channel.
            if id != nil { LiveTVStore.shared.remoteStepsThroughLineup = true }
        }
        .task(id: artworkURL) { await sampleTint() }
        .onAppear { devices.panel(panel, isVisible: true, session: preferredSession) }
        .onDisappear { devices.panel(panel, isVisible: false) }
        .onChange(of: devices.snapshot?.devices.map(\.id), initial: true) { arrange() }
        // The player this device is about to open needs the screen.
        .onChange(of: devices.joining?.id) { _, id in if id != nil { dismiss() } }
        .onChange(of: devices.isAvailable) { _, available in if !available { dismiss() } }
        // Nothing is left to choose. A player that restarts is away for a moment.
        .task(id: isOver) {
            guard isOver else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { dismiss() }
        }
    }

    /// The one the rooms are on, or changing to.
    private var channelId: String? { devices.selectedTuning?.channel.id ?? devices.source?.channelId }

    private var artworkURL: String? {
        channelId == nil ? artwork.tilePosterURL ?? artwork.posterURL : channelInfo.picture ?? channelInfo.poster
    }

    @ViewBuilder private func header(_ source: SiloRemoteDevice, _ style: SiloRemotePickerLayout.Header) -> some View {
        if source.channelId != nil {
            SiloRemoteChannelHeader(source: source, devices: devices, info: channelInfo, style: style)
        } else {
            SiloRemotePickerHeader(source: source, devices: devices, artwork: artwork, style: style)
        }
    }

    private func playingContent(_ source: SiloRemoteDevice) -> some View {
        GeometryReader { proxy in
            let fold = ActiveFoldDivision.from(proxy)
            let layout = SiloRemotePickerLayout(size: proxy.size, fold: fold, typeSize: typeSize)
            layout.arrangement {
                if !layout.headerScrolls {
                    header(source, layout.header)
                        .frame(width: layout.headerWidth, height: layout.headerHeight)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if layout.headerScrolls {
                            header(source, layout.header)
                                .padding(.horizontal, -SiloRemotePickerLayout.margin)
                                .padding(.bottom, 12)
                        }
                        rooms(layout, source: source)
                    }
                    .padding(.horizontal, SiloRemotePickerLayout.margin)
                    .padding(.top, layout.isColumn ? 4 : 20)
                    .padding(.bottom, 24)
                }
                // The rows bring their own, in line with the header.
                .contentMargins(.horizontal, 0, for: .scrollContent)
                .scrollBounceBehavior(.basedOnSize)
                .mask { SiloRemotePickerFade() }
            }
            .animation(motion, value: layout)
            // Set up like a laptop, the sheet has to reach well above the
            // crease for the header to fit there.
            .onChange(of: ActiveFoldDivision.isTabletop(proxy), initial: true) { _, isTabletop in setTall(isTabletop) }
        }
    }

    private var isOver: Bool { !devices.hasActivePlayback && devices.failure == nil && editing == nil }

    /// What the sheet was about has ended. Other rooms may still play.
    private var idleContent: some View {
        let others = devices.activeSources
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                if !others.isEmpty {
                    Text(.remoteDevicesTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer()
                closeButton
            }
            .frame(minHeight: 44)
            .padding(.horizontal, SiloRemotePickerLayout.margin)
            .padding(.top, 20)

            if !others.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(others) { device in
                            SiloRemoteOtherPlaybackRow(device: device, name: devices.title(device), suffix: suffix(device)) {
                                taps += 1
                                withAnimation(motion) { devices.choose(device) }
                            }
                        }
                    }
                    .padding(.horizontal, SiloRemotePickerLayout.margin)
                    .padding(.bottom, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                ContentUnavailableView {
                    Label(.remoteDevicesTitle, systemImage: "play.tv")
                } description: {
                    Text(.castRemoteIdleHint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    // MARK: Look

    static let surface = Color(hex: "#101115")

    private var backdrop: some View {
        ZStack {
            Self.surface
            LinearGradient(colors: [(tint ?? Color.siloSurfaceElevated).opacity(0.85), .clear],
                           startPoint: .top, endPoint: .init(x: 0.5, y: 0.62))
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: tint)
        .ignoresSafeArea()
    }

    private func sampleTint() async {
        guard let url = artworkURL.flatMap(URL.init(string:)) else {
            if devices.source == nil || channelId != nil { tint = nil }
            return
        }
        if let sampled = await HeroBackdropPalette.tintColor(for: url), !Task.isCancelled { tint = sampled }
    }

    /// A control or saved group that failed. A room's own failure is in its row.
    private var failure: some View {
        ZStack {
            if let failure = devices.failure {
                SiloRemoteStatusPill(status: .failed(failure), dismiss: devices.dismissFailure)
                    .padding(12)
                    .transition(.opacity)
            }
        }
        .animation(motion, value: devices.failure)
    }

    // MARK: Rooms

    private func arrange() {
        guard let snapshot = devices.snapshot else { return }
        if order.isEmpty {
            let on = devices.roomsOn
            func rank(_ device: SiloRemoteDevice) -> Int {
                if on.contains(device.id) { return device.leader == true ? 0 : 1 }
                return device.id == snapshot.selfId ? 2 : 3
            }
            order = snapshot.devices.enumerated()
                .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element.id)
        } else {
            order += snapshot.devices.map(\.id).filter { !order.contains($0) }
        }
    }

    private var listed: [SiloRemoteDevice] {
        let known = devices.roster?.devices ?? []
        return order.compactMap { id in known.first { $0.id == id } }
    }

    @ViewBuilder private func rooms(_ layout: SiloRemotePickerLayout, source: SiloRemoteDevice) -> some View {
        let shown = listed.filter { !devices.playsSomethingElse($0) && devices.canJoin($0) }
        let others = listed.filter(devices.playsSomethingElse)
        let tvs = devices.availableTVs
        title(layout)
        if tvs.count > 1 { everywhere(tvs) }
        if let groups = devices.snapshot?.groups, !groups.isEmpty { saved(groups) }
        ForEach(shown) { row($0) }
        ForEach(others) { device in
            SiloRemoteOtherPlaybackRow(device: device, name: devices.title(device), suffix: suffix(device)) {
                taps += 1
                withAnimation(motion) { devices.choose(device) }
            }
        }
        if !listed.contains(where: \.isTV) {
            Text(.remotePickerNoneFoundHint)
                .font(.footnote)
                .foregroundStyle(Color.siloSecondaryText)
                .padding(.vertical, 12)
        }
        footer(source)
    }

    /// A sheet that rises from the bottom closes with a pull. One that fills
    /// the screen, or floats, has a button for it.
    private func title(_ layout: SiloRemotePickerLayout) -> some View {
        HStack {
            Text(.remoteDevicesTitle)
                .font(layout.isColumn ? .footnote.weight(.semibold) : .title3.weight(.semibold))
                .foregroundStyle(layout.isColumn ? Color.siloSecondaryText : Color.siloOnSurface)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if !layout.isColumn {
                closeButton
            }
        }
        .frame(minHeight: layout.isColumn ? 28 : 44)
    }

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark")
                .font(.footnote.weight(.bold))
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(Color.siloSecondaryText)
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.08)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -9)
        .accessibilityLabel(Text(.commonDone))
    }

    private func suffix(_ device: SiloRemoteDevice) -> String? { devices.roster?.suffix(device) }

    private func status(_ device: SiloRemoteDevice, isOn: Bool, isJoining: Bool) -> (text: Text, isProblem: Bool)? {
        if let problem = devices.rooms.problems[device.id] {
            return (Text(verbatim: SiloRemoteDevices.message(for: problem, [device.name])), true)
        }
        guard isOn else { return nil }
        if isJoining { return (Text(devices.rooms.isMoving ? .remoteDevicesMoving : .remoteDevicesJoining), false) }
        let paused = devices.source.map(devices.isPaused) == true
        return (Text(paused ? LocalizedStringResource.playerStatsPhasePaused : .playerStatsPhasePlaying), false)
    }

    private func row(_ device: SiloRemoteDevice) -> some View {
        let isOn = devices.roomsOn.contains(device.id)
        let isJoining = isOn && devices.rooms.joining.contains(device.id)
        let status = status(device, isOn: isOn, isJoining: isJoining)
        return VStack(spacing: 0) {
            SiloRemoteRoomRow(
                symbol: device.symbol, name: devices.title(device), suffix: suffix(device), status: status?.text,
                isProblem: status?.isProblem == true, isOn: isOn, isJoining: isJoining,
                action: { toggle(device) }
            )
            .contextMenu { actions(device, isOn: isOn) }
            // One switch for VoiceOver, not a row and a check.
            .accessibilityRepresentation {
                let label = suffix(device).map { devices.title(device) + Text(verbatim: " \($0)") } ?? devices.title(device)
                Toggle(isOn: Binding(get: { isOn }, set: { _ in toggle(device) })) {
                    label
                    if let status { status.text }
                }
                .accessibilityActions { actions(device, isOn: isOn) }
            }
            if isOn, !isJoining, let control = devices.control, let session = device.sessionId,
               control.state?.sessionId == session, !control.volumeIsMuteOnly {
                SiloRemoteVolume(control: control)
                    .padding(.leading, SiloRemoteRoomRow.textInset)
                    .padding(.bottom, 10)
            }
        }
        .animation(motion, value: isOn)
        .animation(motion, value: isJoining)
        .animation(motion, value: devices.rooms.problems[device.id])
    }

    @ViewBuilder private func actions(_ device: SiloRemoteDevice, isOn: Bool) -> some View {
        let count = devices.roomsOn.count
        if !isOn {
            Button { toggle(device) } label: { Label(.remoteDevicesAdd, systemImage: "plus") }
            Button { only(device) } label: {
                if device.id == devices.snapshot?.selfId {
                    Label(.remoteDevicesHere, systemImage: device.symbol)
                } else if count == 1 {
                    Label(.remoteDevicesMove, systemImage: "arrow.right")
                } else {
                    Label(.remoteDevicesOnly, systemImage: "1.circle")
                }
            }
        } else if count > 1 {
            Button { only(device) } label: { Label(.remoteDevicesOnly, systemImage: "1.circle") }
            Button { toggle(device) } label: { Label(.remoteDevicesRemove, systemImage: "minus") }
        }
    }

    private func toggle(_ device: SiloRemoteDevice) {
        if devices.toggle(device.id) { taps += 1 } else { nudge() }
    }

    /// The last room stays on, since turning it off would end playback. This
    /// points at the button for that, wherever the list is.
    private func nudge() {
        refusals += 1
        pointsAtStop = true
        Task {
            try? await Task.sleep(for: .milliseconds(1_000))
            pointsAtStop = false
        }
    }

    private func only(_ device: SiloRemoteDevice) {
        if devices.play(in: [device.id]) { taps += 1 }
    }

    private func everywhere(_ tvs: [SiloRemoteDevice]) -> some View {
        let isOn = devices.roomsOn.isSuperset(of: tvs.map(\.id))
        let toggle = { taps += 1; devices.toggleAllTVs() }
        return SiloRemoteRoomRow(symbol: "tv.and.hifispeaker.fill", name: Text(.remoteDevicesAll), isOn: isOn,
                                 action: toggle)
            .accessibilityRepresentation {
                Toggle(isOn: Binding(get: { isOn }, set: { _ in toggle() })) { Text(.remoteDevicesAll) }
            }
            .animation(motion, value: isOn)
    }

    // MARK: Saved groups

    private func saved(_ groups: [SiloRemoteSnapshot.Group]) -> some View {
        let available = Set(listed.filter { !devices.playsSomethingElse($0) && devices.canJoin($0) }.map(\.id))
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groups) { group in
                    let rooms = available.intersection(group.deviceIds)
                    chip(group.name, isOn: !rooms.isEmpty && devices.roomsOn == rooms) {
                        if devices.play(in: rooms) { taps += 1 }
                    }
                    .contextMenu {
                        Button { editing = SiloRemoteGroupDraft(group) } label: {
                            Label(.remoteDevicesSave, systemImage: "pencil")
                        }
                        Button(role: .destructive) { devices.perform("delete_group", groupId: group.id) } label: {
                            Label(.remoteDevicesRemove, systemImage: "trash")
                        }
                    }
                }
            }
        }
        .scrollClipDisabled()
        .padding(.vertical, 2)
    }

    private func chip(_ name: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isOn ? Color.siloBackground : Color.siloOnSurface)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(isOn ? Color.siloOnSurface : .white.opacity(0.1)))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .animation(motion, value: isOn)
    }

    /// Naming these rooms, and ending playback, away from the switches.
    private func footer(_ source: SiloRemoteDevice) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { footerButtons(source) }
            VStack(spacing: 0) { footerButtons(source) }
        }
        .padding(.top, 10)
    }

    @ViewBuilder private func footerButtons(_ source: SiloRemoteDevice) -> some View {
        if listed.count > 1 {
            footerButton(.remoteDevicesSave) { editing = SiloRemoteGroupDraft(rooms: devices.roomsOn) }
        }
        footerButton(devices.roomsOn.count > 1 ? .remoteDevicesStopAll : .castRemoteStopPlayback, isLit: pointsAtStop) {
            taps += 1
            devices.perform("stop_all", from: source)
            dismiss()
        }
        .id(Self.stop)
    }

    private func footerButton(_ label: LocalizedStringResource, isLit: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isLit ? Color.siloOnSurface : Color.siloSecondaryText)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(isLit ? 0.16 : 0)))
                .contentShape(Rectangle())
                .animation(motion, value: isLit)
        }
        .buttonStyle(.plain)
    }
}

/// Where the header and the rooms go. Beside each other wherever there is the
/// width, and on either side of a fold rather than across it.
struct SiloRemotePickerLayout: Equatable {
    static let margin: CGFloat = 20

    enum Header: Equatable { case compact, regular, stage(artwork: CGFloat) }

    var header = Header.compact
    /// Large text leaves no room to keep the header in place.
    var headerScrolls = false
    var isColumn = true
    var headerWidth: CGFloat?
    var headerHeight: CGFloat?
    private var gap: CGFloat = 0

    init(size: CGSize, fold: ActiveFoldDivision?, typeSize: DynamicTypeSize) {
        let isLarge = typeSize.isAccessibilitySize
        if let fold, fold.orientation == .horizontal {
            headerHeight = fold.frame.minY - ActiveFoldDivision.clearance
            gap = fold.frame.height + ActiveFoldDivision.clearance * 2
            header = isLarge ? .compact : .stage(artwork: max(80, (headerHeight ?? 0) - 215))
        } else if fold != nil || size.width >= 600 || (size.width > size.height && size.width >= 540) {
            isColumn = false
            if let fold {
                headerWidth = fold.frame.minX - ActiveFoldDivision.clearance
                gap = fold.frame.width + ActiveFoldDivision.clearance * 2
            } else {
                headerWidth = min(400, (size.width * 0.46).rounded())
            }
            // As tall as the column is wide enough for.
            let width = (headerWidth ?? size.width) - Self.margin * 2
            header = isLarge ? .compact : .stage(artwork: min(width * 1.4, 380, max(72, size.height - 270)))
        } else {
            headerScrolls = isLarge || size.height < 320
            header = size.height > 700 && !isLarge ? .regular : .compact
        }
    }

    var arrangement: AnyLayout {
        isColumn ? AnyLayout(VStackLayout(spacing: gap)) : AnyLayout(HStackLayout(alignment: .top, spacing: gap))
    }
}

/// Rows go out softly under the header instead of at a hard edge.
private struct SiloRemotePickerFade: View {
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 14)
            Color.black
        }
        .ignoresSafeArea(edges: .bottom)
    }
}
#endif
