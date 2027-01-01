#if os(tvOS)
import SwiftUI

/// The controls of a live channel, laid out as the library player's are.
struct LiveTVHUD: View {
    enum Button: Hashable { case pause, channels, captions, audio, playback, goLive }
    /// The control that has focus, for the way back to it.
    enum Place: Equatable { case timeline, button(Button), shelf(TVPlayerShelfPlace) }
    enum Menu: Hashable { case audio, playback, info }

    let store: LiveTVStore
    let scrubber: LiveTVScrubber
    /// Where focus lands when the controls open.
    let entry: Place
    let onFocus: (Place?) -> Void
    @Binding var menu: Menu?
    let showsCaptions: Bool
    let toggleCaptions: () -> Void
    let select: (LiveTVChannel) -> Void
    /// Opens the list. It leads back to the place, or to the picture without one.
    let showChannels: (Place?) -> Void
    /// A panel over the controls opened or closed.
    let onPanel: (Bool) -> Void
    /// Keeps the controls up.
    let onInteraction: () -> Void
    let onHide: () -> Void

    @State private var note: LocalizedStringResource?
    @State private var noteCount = 0
    /// The way back from the rows. Kept without drawing anything.
    @State private var last = LastButton()
    /// A card's panel has focus.
    @State private var hasPanel = false
    @State private var hasShelfFocus = false
    @FocusState private var button: Button?
    @FocusState private var isTimelineFocused: Bool
    @FocusState private var shelf: TVPlayerShelfRow?
    @State private var places = TVPlayerShelfPlaces()
    @Environment(\.locale) private var locale

    private var stream: LiveTVStreamPlayer { store.stream }
    private var format: LiveTVFormat { store.format(locale: locale) }
    private var isShelfOpen: Bool { hasShelfFocus || menu == .info || hasPanel }

    @MainActor
    private final class LastButton { var button = Button.pause }

    private func moved(to place: Place?) {
        if let place { onFocus(place) }
        onInteraction()
    }

    var body: some View {
        ZStack {
            TVPlayerChrome(isShelfOpen: isShelfOpen, isMenuOpen: menu != nil, isCovered: menu == .info) {
                LiveTVIdentity(store: store)
            } corner: {
                clock
            } timeline: {
                LiveTVTimeline(
                    store: store, scrubber: scrubber, focus: $isTimelineFocused, note: note, onLimit: show
                )
            } buttons: {
                buttons.disabled(hasPanel)
            } shelf: {
                rows.disabled(scrubber.waitsForSelect).opacity(scrubber.waitsForSelect ? 0 : 1)
            }
            .disabled(menu != nil)
            .accessibilityHidden(menu != nil)
            if stream.canSeek, stream.behindLive, !scrubber.waitsForSelect, menu != .info {
                TVPlayerButton(
                    title: .tvPlayerGoLive, systemImage: "dot.radiowaves.left.and.right", focus: $button, target: .goLive,
                    identifier: "player.go-live", isProminent: true
                ) {
                    // This button leaves with the delay.
                    button = .pause
                    stream.goLive()
                }
                .focusSection()
                .disabled(menu != nil)
                .modifier(TVPlayerCornerPlace(isShelfOpen: isShelfOpen))
            }
            if let menu { panel(menu) }
        }
        .onAppear {
            land(entry)
            // The picture still holds focus in this update, and tvOS then
            // picks the nearest button itself. Claim again once it is gone.
            DispatchQueue.main.async { land(entry) }
            store.stream.rows.refresh(for: stream.channel, store: store)
        }
        .onChange(of: stream.channel?.id) { _, _ in store.stream.rows.refresh(for: stream.channel, store: store) }
        .task(id: slot?.detailProgram?.id) {
            await stream.rows.readProgram(slot?.detailProgram?.id, store: store)
        }
        .background {
            LiveTVScrubReader(scrubber: scrubber, onChange: onInteraction)
            TimelineFocusReader(focus: $isTimelineFocused) { moved(to: $0 ? .timeline : nil) }
            TVFocusReader(focus: $button) { _, now in
                if let now, now != .goLive { last.button = now }
                moved(to: now.map { .button($0) })
            }
            TVFocusReader(focus: $shelf) { _, now in
                if hasShelfFocus != (now != nil) { hasShelfFocus = now != nil }
                moved(to: now.map { .shelf(places[$0]) })
            }
        }
        .onChange(of: menu) { _, _ in onInteraction() }
        .onChange(of: stream.canSeek) { _, canSeek in
            // The timeline takes no focus once there is nothing to go back
            // through, and a place picked on it disabled the buttons.
            guard !canSeek else { return }
            let wasPicking = scrubber.scrub != nil
            scrubber.cancel()
            if isTimelineFocused || wasPicking { DispatchQueue.main.async { button = .pause } }
        }
        .onChange(of: stream.audioTracks.count > 1) { _, hasChoice in
            // The channel went on from a stream without a choice.
            guard !hasChoice, menu == .audio || button == .audio else { return }
            close(to: .playback)
        }
        .onChange(of: stream.behindLive) { _, behind in
            if !behind, button == .goLive { button = .pause }
        }
        .task(id: noteCount) {
            guard note != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { note = nil }
        }
    }

    private var rowOpenedOn: TVPlayerShelfRow? { if case .shelf(let place) = entry { place.row } else { nil } }

    private func land(_ place: Place) {
        switch place {
        case .timeline: isTimelineFocused = true
        case .button(let target): button = target
        case .shelf(let place):
            places.place(in: place.row).item = place.item
            shelf = place.row
        }
    }

    private func show(_ limit: LocalizedStringResource) {
        note = limit
        noteCount += 1
        onInteraction()
    }

    private var clock: some View {
        TVPlayerClock(timeZone: store.displayTimeZone, ends: { _ in
            let now = stream.channel.flatMap { store.nowAndNext(for: $0.id).now }
            return now?.hasListing == true ? now?.shownEnd : nil
        }) {
            TVPlayerSleepCapsule(timer: stream.sleepTimer)
        }
    }

    // MARK: Buttons

    private var buttons: some View {
        ButtonRow(focus: $button) {
            control(stream.paused ? .playerControlsPlay : .playerControlsPause, stream.paused ? "play.fill" : "pause.fill", .pause) {
                stream.togglePause()
            }
            // Disabled, it would hand the highlight to another button while the
            // channel reconnects. `togglePause` waits for the picture itself.
            .opacity(stream.phase == .playing ? 1 : 0.5)
            control(.tvPlayerChannels, "list.bullet", .channels) { showChannels(.button(.channels)) }
            if stream.hasCaptions {
                control(
                    showsCaptions ? .tvPlayerSubtitlesOn : .tvPlayerSubtitlesOff,
                    showsCaptions ? "captions.bubble.fill" : "captions.bubble", .captions
                ) {
                    onInteraction()
                    toggleCaptions()
                }
            }
            if stream.audioTracks.count > 1 {
                control(.optionsTabAudio, "speaker.wave.2", .audio, isOpen: menu == .audio) { menu = .audio }
            }
            control(.playerHudPlayback, "slider.horizontal.3", .playback, isOpen: menu == .playback) { menu = .playback }
        }
        .onMoveCommand { direction in
            // Nothing above to go to: say why.
            if direction == .up, !stream.canSeek { show(.tvPlayerRewindUnavailable) }
        }
        .mediaLayoutDirection()
        .disabled(scrubber.waitsForSelect)
        .opacity(scrubber.waitsForSelect ? 0 : 1)
        .overlay(alignment: .leading) {
            if scrubber.waitsForSelect {
                Text(.playerScrubberHint).font(.system(size: 25, weight: .semibold)).foregroundStyle(.white)
            }
        }
    }

    private func control(
        _ title: LocalizedStringResource, _ systemImage: String, _ target: Button, isOpen: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        TVPlayerButton(
            title: title, systemImage: systemImage, focus: $button, target: target, identifier: "player.live.\(target)",
            isOpen: isOpen, action: action
        )
    }

    /// Captions and Audio go with the stream that had them.
    private func isShown(_ button: Button) -> Bool {
        switch button {
        case .captions: stream.hasCaptions
        case .audio: stream.audioTracks.count > 1
        default: true
        }
    }

    // MARK: Rows

    private var shelfRows: [TVPlayerShelfRow] {
        (stream.rows.recent.isEmpty ? [] : [.recentChannels]) + (stream.rows.neighbours == nil ? [] : [.neighbours]) + [.info]
    }

    private var rows: some View {
        TVPlayerShelf(rows: shelfRows, focus: $shelf, title: title, isHeld: hasPanel, opensOn: rowOpenedOn, onBack: { button = isShown(last.button) ? last.button : .pause }) { row in
            if row == .info {
                TVPlayerInfoRow(
                    version: "\(showsCaptions) \(locale.identifier)", overview: overview, time: time, facts: { facts }, focus: $shelf
                ) { menu = .info }
                .equatable()
            } else {
                TVPlayerChannelRow(
                    row: row, store: store, focus: $shelf, place: places.place(in: row), select: select,
                    showList: { scope, channelID in
                        store.show(scope)
                        store.playerListEntry = channelID
                        onHide()
                        showChannels(nil)
                    },
                    close: onHide,
                    onPanel: {
                        hasPanel = $0
                        onPanel($0)
                    },
                    onMove: { moved(to: .shelf(places[row])) }
                )
                .equatable()
            }
        }
    }

    private func title(_ row: TVPlayerShelfRow) -> Text {
        switch row {
        case .recentChannels: Text(.tvPlayerRecentChannels)
        case .neighbours: Text(.tvPlayerMoreIn(AppLanguage.isolated(stream.rows.neighbours?.scope.name ?? "")))
        default: Text(.optionsTabInfo)
        }
    }

    // MARK: Info

    private var slot: LiveTVGuideBlock? { stream.channel.flatMap { store.nowAndNext(for: $0.id).now } }
    private var overview: String? {
        guard let program = slot?.detailProgram else { return nil }
        return stream.rows.program?.id == program.id ? stream.rows.program?.description : program.description
    }
    private var time: String? {
        slot.flatMap { $0.hasListing ? format.zonedTimeRange($0.shownStart, $0.shownEnd) : nil }
    }

    private var facts: [TVPlayerFact] {
        let stats = stream.direct?.stats
        var facts: [TVPlayerFact] = []
        if let video = stats?.video.summary { facts.append(.init(label: .playerHudVideo, value: video)) }
        if let audio = stream.audioTracks.first(where: \.isSelected) {
            facts.append(.init(
                label: .playerHudAudio, value: [audio.name, audio.detail].compactMap { $0 }.joined(separator: " · ")
            ))
        }
        facts.append(.init(
            label: .playerHudSubtitles,
            value: AppLanguage.string(showsCaptions ? .optionsOn : .optionsOff, locale: locale)
        ))
        if let method = stats?.playMethod { facts.append(.init(label: .playerHudPlayback, value: method)) }
        if let id = stream.channel?.id, let next = store.nowAndNext(for: id).next, let title = next.gridTitle(locale: locale) {
            facts.append(.init(label: .tvPlayerNextLabel, value: "\(title), \(format.time(next.shownStart))"))
        }
        return facts
    }

    // MARK: Menus

    private func close(to target: Button?) {
        menu = nil
        DispatchQueue.main.async { if let target { button = target } else { shelf = .info } }
    }

    @ViewBuilder private func panel(_ menu: Menu) -> some View {
        switch menu {
        case .audio:
            LiveTVAudioMenu(tracks: stream.audioTracks) { id in
                stream.direct?.selectAudio(id)
                close(to: .audio)
            }
            .playerMenuPosition()
            .focusSection()
            .onExitCommand { close(to: .audio) }
        case .playback:
            LiveTVPlaybackMenu(stream: stream) { close(to: .playback) }
                .focusSection()
                .onExitCommand { close(to: .playback) }
        case .info:
            TVPlayerDetailsSheet(
                title: slot?.gridTitle(locale: locale) ?? stream.channel?.displayName ?? "",
                lines: [slot?.detailProgram.flatMap(format.episodeLine), stream.channel?.displayName, time].compactMap { $0 },
                overview: overview, stats: { stream.direct?.stats }, onClose: { close(to: nil) }
            )
        }
    }
}

/// The buttons, entered at the one used last. Only the row itself is built
/// again when focus moves along it.
private struct ButtonRow<Content: View>: View {
    let focus: FocusState<LiveTVHUD.Button?>.Binding
    @ViewBuilder let content: Content
    @State private var last = LiveTVHUD.Button.pause

    var body: some View {
        HStack(spacing: 14) { content }
            .fixedSize()
            .focusSection()
            .defaultFocus(focus, last, priority: .userInitiated)
            .onChange(of: focus.wrappedValue) { _, now in
                if let now, now != .goLive { last = now }
            }
    }
}

private struct TimelineFocusReader: View {
    let focus: FocusState<Bool>.Binding
    let onChange: (Bool) -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: focus.wrappedValue) { _, now in onChange(now) }
    }
}

/// Hears the picked place move, ten times a second while a held button runs,
/// for a view that is not to be built again with it.
struct LiveTVScrubReader: View {
    let scrubber: LiveTVScrubber
    /// The channel can't be rewound any more.
    var onLost: () -> Void = {}
    let onChange: () -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: scrubber.scrub) { _, _ in onChange() }
            .onChange(of: scrubber.canSeek) { _, canSeek in if !canSeek { onLost() } }
    }
}

/// The channel and its program, at the top of the picture.
struct LiveTVIdentity: View {
    let store: LiveTVStore
    @Environment(\.locale) private var locale

    var body: some View {
        LiveTVNow(store: store) { now in
            if let channel = store.stream.channel {
                let format = store.format(locale: locale)
                let slot = store.nowAndNext(for: channel.id).now
                let program = slot?.detailProgram
                TVPlayerChannelHeader(
                    channel: channel, title: slot?.gridTitle(locale: locale) ?? channel.name, mark: program?.playerMark(at: now),
                    line: [program.flatMap(format.episodeLine), program?.rating].compactMap { $0 }
                        .joined(separator: " · "), // i18n-ignore: punctuation between an episode and its rating
                    kind: program?.programKind
                ) {
                    if store.stream.phase == .playing { LiveTVBehindBadge(stream: store.stream) }
                }
            }
        }
    }
}

private struct LiveTVBehindBadge: View {
    let stream: LiveTVStreamPlayer
    var body: some View { TVPlayerLiveBadge(behind: stream.behindLive ? stream.rewind?.behind : nil) }
}

private struct LiveTVAudioMenu: View {
    let tracks: [LiveTVAudioTrack]
    let select: (Int) -> Void
    @FocusState private var focused: Int?

    var body: some View {
        let first = tracks.first(where: \.isSelected)?.id ?? tracks.first?.id
        HUDMenuList {
            HUDPaneColumn(.optionsTabAudio) {
                VStack(spacing: 2) {
                    ForEach(tracks) { track in
                        HUDTrackRow(name: track.name, attributes: track.detail, isSelected: track.isSelected) { select(track.id) }
                            .focused($focused, equals: track.id)
                    }
                }
            }
        }
        .defaultFocus($focused, first)
        .modifier(HUDPaneEntry { focused = first })
    }
}

private struct LiveTVPlaybackMenu: View {
    let stream: LiveTVStreamPlayer
    let close: () -> Void
    private enum Field: Hashable { case aspect, rooms, sleepTimer, stats }
    @State private var picker: HUDPickerPresentation<Field>?
    @State private var showsStats = false
    @State private var showsRooms = false
    @FocusState private var focused: Field?
    @Environment(\.locale) private var locale

    var body: some View {
        let settings = PlayerSettings.shared
        HUDMenuList {
            HUDPaneColumn(.playerHudPlayback) {
                VStack(spacing: 2) {
                    HUDSettingRow(label: .playerHudAspect, value: settings.videoGravity.label) {
                        picker = HUDPickerPresentation(
                            returnField: .aspect, title: .playerHudAspect,
                            options: VideoGravity.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                            selection: settings.videoGravity.rawValue
                        ) { value in
                            guard let gravity = VideoGravity(rawValue: value) else { return }
                            settings.setVideoGravity(gravity)
                            stream.applyVideoGravity()
                        }
                    }
                    .focused($focused, equals: .aspect)
                    if SiloRemoteDevices.shared.channelSession != nil {
                        HUDSettingRow(label: .remoteDevicesTitle, value: "", systemImage: "tv.and.hifispeaker.fill") {
                            showsRooms = true
                        }
                        .focused($focused, equals: .rooms)
                    }
                    HUDSleepTimerRow(timer: stream.sleepTimer) {
                        picker = HUDPickerPresentation(
                            returnField: .sleepTimer, title: .playerSleepTimerPickerTitle,
                            options: SleepTimer.durationOptions.map {
                                .init(id: String($0), label: AppLanguage.string(SleepTimer.durationLabel(minutes: $0), locale: locale))
                            },
                            selection: String(stream.sleepTimer.selectedDurationOption)
                        ) { value in
                            // Off is 0, which cancels.
                            if let minutes = Int(value) { stream.sleepTimer.start(minutes: minutes) }
                        }
                    }
                    .focused($focused, equals: .sleepTimer)
                    if stream.direct != nil {
                        HUDSettingRow(label: .optionsTabStats, value: "", systemImage: "chart.bar") { showsStats = true }
                            .focused($focused, equals: .stats)
                    }
                }
            }
        }
        .defaultFocus($focused, .aspect)
        .modifier(HUDPaneEntry { if picker == nil, !showsStats, !showsRooms { focused = .aspect } })
        .hiddenBehindPlayerDialog(picker != nil || showsStats || showsRooms)
        .onChange(of: stream.direct == nil) { _, isGone in
            // The channel went on from a stream without stats.
            guard isGone, showsStats || focused == .stats else { return }
            showsStats = false
            DispatchQueue.main.async { focused = .aspect }
        }
        .onChange(of: SiloRemoteDevices.shared.channelSession == nil) { _, isGone in
            guard isGone, showsRooms || focused == .rooms else { return }
            showsRooms = false
            DispatchQueue.main.async { focused = .aspect }
        }
        .playerMenuPosition()
        .tvFocusCover(isPresented: showsStats) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let stats = stream.direct?.stats { HUDStatsPane(stats: stats) }
            }
            .padding(28)
            .frame(width: 1040)
            .tvPlayerGlassPanel()
            .onExitCommand { showsStats = false }
            .playerMenuPosition()
        }
        .tvFocusCover(isPresented: showsRooms) {
            SiloRemoteTVPicker(preferredSession: stream.viewing?.id) { showsRooms = false }
        }
        .playerDialogCover(item: picker) { shown in
            HUDPickerDialog(presentation: shown, onClose: { picker = nil }, onCommit: close)
        }
    }
}
#endif
