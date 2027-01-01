#if os(iOS)
import SwiftUI

/// What plays, and its controls for every room that is on.
struct SiloRemotePickerHeader: View {
    let source: SiloRemoteDevice
    let devices: SiloRemoteDevices
    let artwork: SiloControlArtworkResolver
    let style: SiloRemotePickerLayout.Header

    @State private var spoilers = EpisodeSpoilerPreferences.shared
    @State private var scrubbed: Double?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var detail: ItemDetail? { artwork.artworkContentId == source.contentId ? artwork.detail : nil }
    private var seed: SiloControlPendingLaunch.MetadataSeed? { detail.map { .from($0) } }

    private var duration: Double {
        let version = detail?.versions?.first { String($0.fileId) == source.fileId }
        if let known = version?.duration, known > 0 { return known }
        if let state = devices.control?.state, state.sessionId == source.sessionId, state.duration > 0 { return state.duration }
        return Double(detail?.runtime ?? 0) * 60
    }

    var body: some View {
        switch style {
        case .compact:
            VStack(spacing: 10) {
                HStack(spacing: 14) {
                    if !typeSize.isAccessibilitySize { poster(height: 60) }
                    titles(.leading)
                    Spacer(minLength: 0)
                    playPause(diameter: 44)
                }
                HStack(alignment: .top, spacing: 8) {
                    skip(.backward)
                    scrubber
                    skip(.forward)
                }
                .mediaLayoutDirection()
            }
            .padding(.horizontal, SiloRemotePickerLayout.margin)
            .padding(.top, 24)
            .padding(.bottom, 4)
        case .regular:
            VStack(spacing: 18) {
                HStack(spacing: 16) {
                    poster(height: 104)
                    titles(.leading)
                    Spacer(minLength: 0)
                }
                scrubber
                transport
            }
            .padding(.horizontal, SiloRemotePickerLayout.margin)
            .padding(.top, 30)
            .padding(.bottom, 14)
        case .stage(let height):
            VStack(spacing: 0) {
                poster(height: height)
                    .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
                titles(.center).padding(.top, 18)
                scrubber.padding(.top, 14)
                transport.padding(.top, 6)
                Spacer(minLength: 0)
            }
            .padding(.leading, SiloRemotePickerLayout.margin)
            .padding(.trailing, 12)
            // Level with the first room.
            .padding(.top, 30)
            .padding(.bottom, 16)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    // MARK: Pieces

    /// The series poster for an episode, so its still cannot spoil it.
    private func poster(height: CGFloat) -> some View {
        let slot = artwork.tilePosterSlot ?? artwork.posterSlot
        let shape = RoundedRectangle(cornerRadius: min(14, height * 0.1), style: .continuous)
        return ZStack {
            Color.white.opacity(0.06)
            if let slot, !slot.url.isEmpty {
                AsyncImageView(url: slot.url, contentMode: .fill)
                    .episodeSpoilerBlur(slot.hidesSpoiler(with: spoilers.settings))
            } else {
                Image(systemName: "film").font(.title3).foregroundStyle(Color.siloSecondaryText)
            }
        }
        .aspectRatio(2.0 / 3.0, contentMode: .fit)
        .frame(height: height)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private func titles(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            Text(verbatim: seed?.title ?? " ")
                .font(style == .compact ? .headline : .title3.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
            if let subtitle = seed?.subtitle {
                Text(verbatim: subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(style == .compact ? 1 : 2)
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .accessibilityElement(children: .combine)
    }

    private var isPaused: Bool { devices.isPaused(source) }

    private func playPause(diameter: CGFloat) -> some View {
        SiloRemotePlayPause(source: source, devices: devices, diameter: diameter)
    }

    private func skip(_ direction: SeekDirection) -> some View {
        let seconds = SeekIntervalPreferences.shared.pair(for: .videoRemoteControl)[direction]
        return Button {
            let target = devices.requestedPosition(source) + Double(direction == .backward ? -seconds : seconds)
            seek(to: target)
        } label: {
            Image(systemName: SeekIntervalLabel.symbolName(direction, seconds: seconds))
                .font(.system(size: 24))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(direction, seconds: seconds))
    }

    private var transport: some View {
        HStack(spacing: 34) {
            skip(.backward)
            playPause(diameter: 62)
            skip(.forward)
        }
        .mediaLayoutDirection()
    }

    private func seek(to target: Double) {
        let end = duration > 0 ? duration : .infinity
        devices.perform("seek", from: source, position: min(max(0, target), end))
    }

    private var scrubber: some View {
        TimelineView(.periodic(from: .now, by: isPaused ? 60 : 0.5)) { _ in
            let now = scrubbed ?? devices.requestedPosition(source)
            let total = max(duration, 1)
            VStack(spacing: 2) {
                Slider(value: Binding(get: { min(now, total) }, set: { scrubbed = $0 }), in: 0...total) { editing in
                    guard !editing, let target = scrubbed else { return }
                    scrubbed = nil
                    seek(to: target)
                }
                // A finger still on it as the next episode starts lets go, or
                // it would take that one to where it stood in this one.
                .id(source.contentId)
                .tint(Color.siloOnSurface)
                .modifier(SiloRemoteQuietSlider())
                .frame(height: 44)
                .disabled(duration <= 0)
                .accessibilityLabel(Text(.playerProgressPosition))
                .accessibilityValue(PlayerTimeFormatter.formatHMS(now))
                HStack {
                    Text(verbatim: PlayerTimeFormatter.formatHMS(now))
                    Spacer()
                    if duration > 0 {
                        Text(verbatim: "-" + PlayerTimeFormatter.formatHMS(max(0, duration - now)))
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.siloSecondaryText)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.top, -10)
                .accessibilityHidden(true)
            }
        }
        .mediaLayoutDirection()
        .onChange(of: source.contentId) { scrubbed = nil }
    }
}

private struct SiloRemotePlayPause: View {
    let source: SiloRemoteDevice
    let devices: SiloRemoteDevices
    let diameter: CGFloat

    var body: some View {
        let isPaused = devices.isPaused(source)
        Button { devices.perform(isPaused ? "play" : "pause", from: source) } label: {
            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                .font(.system(size: diameter * 0.42, weight: .medium))
                .foregroundStyle(Color.siloBackground)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(Color.siloOnSurface))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(isPaused ? LocalizedStringResource.playerControlsPlay : .playerControlsPause))
    }
}

/// The header for a TV channel. Every room is at its own live point, so there
/// is no time line. Channel up and down change all of them.
struct SiloRemoteChannelHeader: View {
    let source: SiloRemoteDevice
    let devices: SiloRemoteDevices
    let info: SiloControlChannelInfo
    let style: SiloRemotePickerLayout.Header

    @Environment(\.dynamicTypeSize) private var typeSize

    /// The channel the rooms are changing to shows at once.
    private var channel: LiveTVChannel? { devices.selectedTuning?.channel ?? info.item?.channel ?? source.channel }
    private var isChanging: Bool { devices.selectedTuning != nil }

    private var title: String {
        let program = isChanging ? nil : info.item?.now?.program.title
        return program.flatMap { $0.isEmpty ? nil : $0 } ?? channel?.name ?? " "
    }

    var body: some View {
        switch style {
        case .compact:
            VStack(spacing: 10) {
                HStack(spacing: 14) {
                    if !typeSize.isAccessibilitySize { picture(height: 60) }
                    titles(.leading)
                    Spacer(minLength: 0)
                }
                transport(diameter: 44)
            }
            .padding(.horizontal, SiloRemotePickerLayout.margin)
            .padding(.top, 24)
            .padding(.bottom, 4)
        case .regular:
            VStack(spacing: 18) {
                HStack(spacing: 16) {
                    picture(height: 84)
                    titles(.leading)
                    Spacer(minLength: 0)
                }
                transport(diameter: 62)
            }
            .padding(.horizontal, SiloRemotePickerLayout.margin)
            .padding(.top, 30)
            .padding(.bottom, 14)
        case .stage(let height):
            VStack(spacing: 0) {
                picture(height: min(height, 180)).shadow(color: .black.opacity(0.4), radius: 20, y: 10)
                titles(.center).padding(.top, 18)
                transport(diameter: 62).padding(.top, 18)
                Spacer(minLength: 0)
            }
            .padding(.leading, SiloRemotePickerLayout.margin)
            .padding(.trailing, 12)
            .padding(.top, 30)
            .padding(.bottom, 16)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// The program's picture, or the channel's tile.
    private func picture(height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: min(14, height * 0.1), style: .continuous)
        return ZStack {
            Color.white.opacity(0.06)
            if !isChanging, let picture = info.picture {
                AsyncImageView(url: picture, contentMode: .fill)
            } else if let channel {
                LiveTVChannelTile(channel: channel, size: height * 0.56)
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        // Lower where the column is narrow.
        .frame(maxWidth: height * 16 / 9)
        .layoutPriority(1)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
        .accessibilityHidden(true)
    }

    private func titles(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            Text(verbatim: title)
                .font(style == .compact ? .headline : .title3.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
            if let channel {
                Text(verbatim: channel.displayName)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            if isChanging {
                Text(.tvPlayerTuning).font(.footnote).foregroundStyle(Color.siloSecondaryText)
            } else if !devices.isPaused(source) {
                HStack(spacing: 5) {
                    Circle().fill(.red).frame(width: 6, height: 6)
                    Text(.tvPlayerLive)
                }
                .font(.footnote)
                .foregroundStyle(Color.siloSecondaryText)
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .accessibilityElement(children: .combine)
    }

    private func transport(diameter: CGFloat) -> some View {
        HStack(spacing: 34) {
            step(-1, symbol: "chevron.down", label: .tvPlayerChannelDown, id: "rooms.channel-down")
            SiloRemotePlayPause(source: source, devices: devices, diameter: diameter)
                .disabled(isChanging)
                .opacity(isChanging ? 0.4 : 1)
            step(1, symbol: "chevron.up", label: .tvPlayerChannelUp, id: "rooms.channel-up")
        }
        .frame(maxWidth: .infinity)
    }

    private func step(_ step: Int, symbol: String, label: LocalizedStringResource, id: String) -> some View {
        let next = channel.flatMap { LiveTVStore.shared.lineupNeighbour(of: $0.id, step: step) }
        return Button { if let next { devices.tune(next, from: source) } } label: {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(next == nil ? 0.32 : 1)
        .disabled(next == nil)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }
}

/// A bar without a thumb where the system offers one.
private struct SiloRemoteQuietSlider: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.sliderThumbVisibility(.hidden)
        } else {
            content.controlSize(.mini)
        }
    }
}

/// Says where playback is, and opens the rooms picker to change that.
struct SiloRemoteRoomsButton: View {
    let label: Text
    let action: () -> Void

    static let symbol = "tv.and.hifispeaker.fill"

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: Self.symbol).font(.system(size: 14, weight: .semibold))
                label.font(.subheadline.weight(.semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).opacity(0.6)
            }
            .foregroundStyle(Color.siloOnSurface)
            .padding(.horizontal, 16)
            .frame(minHeight: 38)
            .background(Capsule().fill(.white.opacity(0.12)))
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(.remoteDevicesChooseHint))
        .accessibilityIdentifier("remote.rooms")
    }
}

/// One room, a switch as a whole. A row that did something else than its check
/// would be an easy way to stop the other rooms by mistake.
struct SiloRemoteRoomRow: View {
    let symbol: String
    let name: Text
    var suffix: String?
    var status: Text?
    var isProblem = false
    let isOn: Bool
    var isJoining = false
    var hasCheck = true
    let action: () -> Void

    static let glyph: CGFloat = 42
    static let textInset: CGFloat = glyph + 14

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                HStack(spacing: 14) {
                    SiloRemoteRoomGlyph(symbol: symbol, isOn: isOn)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            name.font(.body.weight(.medium))
                            if let suffix {
                                Text(verbatim: suffix).font(.footnote.monospaced()).foregroundStyle(Color.siloSecondaryText)
                            }
                        }
                        if let status {
                            status
                                .font(.footnote)
                                .foregroundStyle(isProblem ? Color.siloErrorInk : Color.siloSecondaryText)
                                .transition(.opacity)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                }
                .padding(.vertical, 9)
                .frame(minHeight: 64)
                if hasCheck {
                    SiloRemoteCheck(isOn: isOn, isJoining: isJoining)
                        .frame(width: 56)
                        .padding(.trailing, -14)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SiloRemoteRowButtonStyle())
    }
}

struct SiloRemoteRoomGlyph: View {
    let symbol: String
    let isOn: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(isOn ? Color.siloOnSurface : Color.siloSecondaryText)
            .frame(width: SiloRemoteRoomRow.glyph, height: SiloRemoteRoomRow.glyph)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(isOn ? 0.16 : 0.07)))
            .accessibilityHidden(true)
    }
}

private struct SiloRemoteCheck: View {
    let isOn: Bool
    let isJoining: Bool

    var body: some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(isOn ? 0 : 0.32), lineWidth: 1.5)
            Circle().fill(Color.siloOnSurface).scaleEffect(isOn ? 1 : 0.5).opacity(isOn ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.siloBackground)
                .opacity(isOn ? 1 : 0)
        }
        .frame(width: 26, height: 26)
        .overlay {
            if isJoining {
                SiloControlLoadingRing(diameter: 36, lineWidth: 2, trackColor: .white.opacity(0.12))
                    .transition(.opacity)
            }
        }
    }
}

private struct SiloRemoteRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// A room with something else on. Tapping it turns the picker to that.
struct SiloRemoteOtherPlaybackRow: View {
    let device: SiloRemoteDevice
    let name: Text
    let suffix: String?
    let action: () -> Void

    @State private var artwork = SiloControlArtworkResolver()

    var body: some View {
        SiloRemoteRoomRow(symbol: device.isTV ? "play.tv" : device.symbol, name: name, suffix: suffix,
                          status: (device.channelTitle ?? artwork.detail?.title).map { Text(verbatim: $0) } ?? Text(.castPickerPlayingNow),
                          isOn: false, hasCheck: false, action: action)
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.trailing, 8)
                    .accessibilityHidden(true)
            }
            .task(id: device.contentId) { await artwork.resolve(contentId: device.contentId) }
    }
}

/// The volume of the TV that this phone's Remote already controls.
struct SiloRemoteVolume: View {
    let control: SiloControlClient
    @State private var dragged: Double?
    @State private var pacer = RemoteVolumePacer()

    var body: some View {
        let isMuted = control.state?.isMuted ?? false
        let level = dragged ?? (isMuted ? 0 : control.state?.volume ?? 1)
        HStack(spacing: 10) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.fill")
            Slider(value: Binding(get: { level }, set: { drag(to: $0) }), in: 0...1) { editing in
                guard !editing else { return }
                pacer.flush()
                dragged = nil
            }
            .tint(Color.siloOnSurface)
            .modifier(SiloRemoteQuietSlider())
            .accessibilityLabel(Text(.remoteVolume))
            .accessibilityValue(Text(.remoteVolumePercent(LocaleFormat.integer(Int(level * 100)))))
            Image(systemName: "speaker.wave.3.fill")
        }
        .font(.footnote)
        .foregroundStyle(Color.siloSecondaryText)
        .onDisappear { pacer.cancel() }
    }

    private func drag(to level: Double) {
        dragged = level
        pacer.move(to: level) { control.setVolume($0) }
    }
}

// MARK: Saved groups

struct SiloRemoteGroupDraft: Identifiable {
    let id = UUID()
    var group: SiloRemoteSnapshot.Group?
    var name = ""
    var rooms: Set<String> = []

    init(rooms: Set<String>) { self.rooms = rooms }

    init(_ group: SiloRemoteSnapshot.Group) {
        self.group = group
        name = group.name
        rooms = Set(group.deviceIds)
    }
}

/// Names a set of rooms, on its own so the picker stays a list of switches.
struct SiloRemoteGroupEditor: View {
    @State var draft: SiloRemoteGroupDraft
    let devices: SiloRemoteDevices
    @Environment(\.dismiss) private var dismiss
    @FocusState private var naming: Bool

    var body: some View {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = devices.snapshot?.devices ?? []
        let rooms = devices.snapshot?.members(draft.rooms, editing: draft.group) ?? []
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TextField(text: $draft.name) { Text(.remoteDevicesName) }
                        .font(.title3.weight(.medium))
                        .focused($naming)
                        .submitLabel(.done)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 54)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.08)))
                        .padding(.bottom, 14)
                    ForEach(known) { device in
                        let isOn = draft.rooms.contains(device.id)
                        let toggle = { draft.rooms.formSymmetricDifference([device.id]) }
                        SiloRemoteRoomRow(
                            symbol: device.symbol, name: devices.title(device), suffix: devices.snapshot?.suffix(device),
                            isOn: isOn, action: toggle)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(isOn ? .isSelected : [])
                    }
                }
                .padding(.horizontal, SiloRemotePickerLayout.margin)
                .padding(.vertical, 12)
            }
            .navigationTitle(Text(.remoteDevicesSave))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonSave) {
                        devices.perform("save_group", targets: rooms, name: name, groupId: draft.group?.id)
                        dismiss()
                    }
                    .disabled(name.isEmpty || name.count > 80 || !(2...16).contains(rooms.count))
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .onAppear { naming = draft.group == nil }
    }
}

extension SiloRemoteDevice {
    /// Its channel, with the logo if this phone has read it.
    @MainActor var channel: LiveTVChannel? {
        channelId.map { LiveTVStore.shared.channel($0) ?? LiveTVChannel(id: $0, number: channelNumber, name: channelName ?? "") }
    }
}

extension SiloRemoteDevices {
    /// Everything that plays on this profile. `source` is one of them, and is
    /// only chosen once the picker opens.
    var activeSources: [SiloRemoteDevice] { roster?.sources ?? [] }

    var hasActivePlayback: Bool { !activeSources.isEmpty }

    func roomNames(for source: SiloRemoteDevice) -> String {
        if let names = roomNames(playing: source.sessionId) { return names }
        if source.id == roster?.selfId { return AppLanguage.string(.remoteDevicesThisDevice) }
        return source.name
    }
}
#endif
