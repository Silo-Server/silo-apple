#if os(iOS) || os(tvOS)
import AetherEngine
import AVFoundation
import SwiftUI

/// A cover can overlap its dismissing view. Move the existing video layer
/// to the new host and let only its current host lay it out or detach it.
private struct LiveTVPicture: UIViewRepresentable {
    final class Surface: UIView {
        weak var video: AVPlayerLayer?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let video, video.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.frame = bounds
            CATransaction.commit()
        }
    }

    let video: AVPlayerLayer

    func makeUIView(context: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        guard view.video !== video else { return }
        view.video = video
        view.layer.addSublayer(video)
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        if view.video?.superlayer === view.layer { view.video?.removeFromSuperlayer() }
    }
}
struct LiveTVVideo: View {
    let stream: LiveTVStreamPlayer
    var bottomObstruction: CGFloat = 0
    var isClearForLogo: Bool?

    var body: some View {
        if let scheduled = stream.scheduled {
            PlayerVideoSurface(viewModel: scheduled.model, bottomObstruction: bottomObstruction,
                               isClearForLogo: isClearForLogo)
                // The player keeps the picture of the channel before until the
                // next one moves.
                .overlay { if stream.phase == .tuning || stream.phase == .failed { Color.black } }
        } else if let picture = stream.direct as? LiveTVEnginePicture {
            LiveTVDirectVideo(picture: picture, bottomObstruction: bottomObstruction)
        } else {
            LiveTVPicture(video: stream.videoLayer)
        }
    }
}

/// The channel's own stream, with its closed captions.
private struct LiveTVDirectVideo: View {
    let picture: LiveTVEnginePicture
    let bottomObstruction: CGFloat

    var body: some View {
        AetherPlayerSurface(engine: picture.engine)
            .background(Color.black)
            .overlay {
                AetherSubtitleOverlay(
                    engine: picture.engine, assSubtitles: picture.assSubtitles, cueHold: picture.cueHold,
                    sourceTime: 0, primaryUsesMovieTimeline: false, secondaryUsesMovieTimeline: false,
                    livePrimaryCues: [], liveSecondaryCues: [],
                    appearance: PlayerSettings.shared.effectiveSubtitleAppearance, subtitleSyncMs: 0,
                    bottomObstruction: bottomObstruction
                )
            }
    }
}

#if os(tvOS)
/// The full screen player of a channel, over whatever page is open: a phone can
/// start one from anywhere.
struct LiveTVStreamPresentation: ViewModifier {
    let store: LiveTVStore
    /// Another cover still stands where the player goes.
    let waits: Bool
    /// The title of a phone's launch takes its place.
    var givesWay = false
    /// Whether the player is up, as the last change had it.
    @State private var shown = false
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let stream = store.stream
        content
            .fullScreenCover(isPresented: Binding(
                get: { shown },
                set: {
                    shown = $0
                    stream.expanded = $0
                }
            ), onDismiss: {
                stream.coverDismissed()
                store.tvPlayerClosings &+= 1
            }) {
                LiveTVStreamView(store: store)
                    .onAppear { stream.coverAppeared() }
            }
            .onChange(of: stream.expanded && !waits, initial: true) { _, isUp in
                withTransaction(.forCover(atOnce: givesWay || stream.viewing?.requestID != nil)) { shown = isUp }
            }
            .onChange(of: LiveTVFeatureStore.shared.supportsLive) { _, enabled in
                if !enabled && stream.channel?.isLive == true { stream.reset() }
            }
            .onChange(of: LiveTVFeatureStore.shared.isKnownUnavailable) { _, unavailable in
                if unavailable { stream.reset() }
            }
            .onChange(of: stream.channel?.id) { _, id in store.watchChannel(id) }
            // Also one whose player has not come up yet.
            .onChange(of: scenePhase) { _, phase in if phase == .background { stream.stop() } }
            // A stop from another device can come between two players.
            .onChange(of: stream.scheduled?.model.remoteDismissToken) { _, token in
                if token != nil { stream.stop() }
            }
    }
}

#endif

/// One message of the player: what it is doing, or why it stopped.
struct LiveTVMessageCard: View {
    let message: LiveTVMessage
    /// The program the channel waits for, and when it starts.
    var upNext: String?
    var retry: (() -> Void)?

    var body: some View {
        #if os(iOS)
        // Nothing of a message is cut off. One too long for the picture in the
        // viewer's text size takes the largest that fits. Above the first of
        // these a phone is too narrow for the long words of some languages.
        let sizes: [DynamicTypeSize] = [.accessibility2, .accessibility1, .xxxLarge, .xLarge, .large]
        ViewThatFits(in: .vertical) {
            ForEach(sizes, id: \.self) { card.dynamicTypeSize(...$0) }
        }
        #else
        card
        #endif
    }

    private var card: some View {
        VStack(spacing: 8) {
            if message.busy { ProgressView().tint(.white) }
            Text(message.title).font(.headline)
            if let reason = message.reason { Text(verbatim: reason).font(.subheadline).opacity(0.8) }
            // The time says more than "soon".
            if let detail = message.detail, upNext == nil || detail.key != LocalizedStringResource.tvPlayerNothingPlayingBetween.key {
                Text(detail).font(.subheadline).opacity(0.8)
            }
            if let upNext { Text(verbatim: upNext).font(.subheadline).lineLimit(1) }
            if message.canRetry, let retry {
                Button(.commonTryAgain, action: retry)
                    .siloPrimaryButton()
                    .fixedSize()
                    .padding(.top, 6)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(16)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 18))
        .frame(maxWidth: 640)
        .padding(.horizontal)
        .accessibilityElement(children: .contain)
    }
}

/// Hides the controls some time after the last press.
@MainActor
final class LiveTVHideTimer {
    private var task: Task<Void, Never>?

    func restart(_ hide: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { await hide() }
    }

    func cancel() { task?.cancel() }
}

#if os(tvOS)
@MainActor
private final class LiveTVFocusPlace {
    var place: LiveTVHUD.Place?
    /// What had focus when Up or Down went down, before tvOS moved it.
    var pressOrigin: LiveTVHUD.Place?
    /// A finger brought the timeline up, not a skip.
    var wasTouched = false
    /// A panel stands over the controls, which wait for it.
    var hasPanel = false
}
#endif

struct LiveTVStreamView: View {
    #if os(iOS)
    /// A pick goes where every other one goes, which can be a connected TV.
    @Environment(AppRouter.self) private var router
    #endif
    let store: LiveTVStore
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controls = true
    @State private var drawer = false
    @State private var hideTimer = LiveTVHideTimer()
    @State private var captions = false
    @FocusState private var focused: String?
    #if os(tvOS)
    /// The viewer opened the controls, so they own the remote. A banner that
    /// only tells what is on leaves the remote with the picture.
    @State private var takesFocus = false
    /// Where focus lands when the controls appear.
    @State private var entry = LiveTVHUD.Place.button(.pause)
    /// What has focus. Only whether that is a row matters to what is drawn here.
    @State private var focus = LiveTVFocusPlace()
    @State private var isRowFocused = false
    @State private var menu: LiveTVHUD.Menu?
    @State private var scrubber: LiveTVScrubber
    /// A skip over the picture shows only the timeline.
    @State private var showsTimelineOnly = false
    /// Why the last skip went no further.
    @State private var limit: LocalizedStringResource?
    @State private var doublePlayPause = TVDoublePlayPause()
    @State private var isDrawerHeld = false
    /// A finger rests on the remote over the picture, which keeps the timeline up.
    @State private var isPictureTouched = false
    @State private var listOpener = LiveTVListOpener.other
    #endif
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var isFullScreen = false
    @State private var transportHeight: CGFloat = 0
    @State private var fadingTransport = false
    @State private var tabletop: PlayerTabletopLayout?
    /// The iPhone Duo's strip for the time and status, at one side.
    @State private var statusColumn: StatusColumnLayout?
    @State private var corners = WindowCorners()
    @State private var browseRequest: LiveTVBrowseRequest?
    @State private var chromeBottomHeight: CGFloat = 0
    @State private var windowHeight: CGFloat = 0
    @Environment(\.layoutDirection) private var direction
    @State private var showsRemainingTime = true
    @State private var showTracks = false
    @State private var showSettings = false
    @State private var nestedSheet = false
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    private let orientation = PlayerOrientationCoordinator.shared
    #endif

    private var stream: LiveTVStreamPlayer { store.stream }
    private var format: LiveTVFormat { store.format(locale: locale) }
    #if os(tvOS)
    /// A place on the timeline waits for Select.
    private var scrubbing: Bool { scrubber.waitsForSelect }

    init(store: LiveTVStore) {
        self.store = store
        _scrubber = State(initialValue: LiveTVScrubber(stream: store.stream))
    }
    #endif

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if os(iOS)
            GeometryReader { proxy in
                let wide = tabletop == nil && proxy.size.width >= proxy.size.height
                ZStack {
                    if isFullScreen {
                        fullScreen(bottomInset: proxy.safeAreaInsets.bottom)
                    } else {
                        portrait(in: proxy)
                    }
                }
                .onChange(of: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom,
                          initial: true) { _, height in windowHeight = height }
                .onChange(of: wide, initial: true) { _, wide in
                    isFullScreen = wide
                    orientation.refreshInterfaceOrientation()
                }
            }
            .onChange(of: isFullScreen) { _, _ in
                drawer = false
                revealControls()
            }
            .ignoresSafeArea(.keyboard)
            .onPlayerTabletopLayoutChange { tabletop = $0 }
            .onWindowStatusColumnChange { statusColumn = $0 }
            .onWindowCornersChange { corners = $0 }
            .onAppear { orientation.activateLivePlayer(owner: stream) }
            .onChange(of: stream.scheduled?.model.isScrubbing) { _, _ in keepControls() }
            .onChange(of: showTracks || showSettings) { _, _ in revealControls() }
            .sheet(isPresented: $showTracks) {
                if let model = stream.scheduled?.model {
                    TrackSelectionSheet(viewModel: model, nestedSheetCoversPlayer: $nestedSheet) {
                        showTracks = false
                    }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
            }
            .sheet(isPresented: $showSettings) {
                if let model = stream.scheduled?.model {
                    PlayerSettingsSheet(viewModel: model, sleepTimer: model.sleepTimer, statsOverlayVisible: nil)
                }
            }
            .onDisappear { orientation.deactivatePlayer(owner: stream) }
            #else
            if let tune = stream.scheduled {
                PlayerView(scheduled: tune, onDismissRequested: { stream.stop() })
                    .id(ObjectIdentifier(tune.session))
            } else if let channel = stream.channel, !channel.isLive {
                // The channel before is still giving up its stream. The
                // scheduled player itself opens the same way.
                TVChannelTuningView(store: store, isListOpen: drawer, onHeld: { isDrawerHeld = $0 }) {
                    listOpener = .hold
                    drawer = true
                }
                .modifier(LiveTVChannelsLayout(
                    store: store, channelID: channel.id, presented: $drawer, isHeld: isDrawerHeld, opener: listOpener,
                    select: select
                ))
                .onExitCommand {
                    if TVControlReceiver.shared.cancelStart() { return }
                    if drawer { drawer = false } else { stream.stop() }
                }
            } else {
                fullScreen()
                    .onExitCommand(perform: back)
                    .onPlayPauseCommand(perform: playPause)
            }
            #endif
            #if os(tvOS)
            notice
            #endif
        }
        .preferredColorScheme(.dark)
        .onAppear { store.activate() }
        .onChange(of: stream.channel?.id, initial: true) { _, id in
            store.watchChannel(id)
            #if os(tvOS)
            scrubber.cancel()
            #endif
            revealControls()
        }
        #if os(tvOS)
        // The saved last channel has to be known before the controls first open.
        // A channel that starts has the network to itself for a while.
        .task(id: stream.channel?.id) {
            try? await Task.sleep(for: .seconds(LiveTVStore.completeLineupDelay))
            // Only after a restart: otherwise the player knows it by itself.
            guard !Task.isCancelled, stream.previousChannel == nil else { return }
            stream.rows.refresh(for: stream.channel, store: store)
        }
        #endif
        .onChange(of: stream.phase) { _, phase in
            #if os(tvOS)
            // A place picked on the timeline is gone with the stream it was on.
            if phase != .playing { scrubber.cancel() }
            if phase == .failed { menu = nil }
            // The failed row stands on its own. VoiceOver keeps the controls up.
            if phase == .failed { takesFocus = false } else if voiceOver { takesFocus = true }
            #endif
            if phase == .failed { revealControls() } else { keepControls() }
        }
        #if os(iOS)
        .onChange(of: stream.paused) { _, _ in revealControls() }
        .onChange(of: focused) { _, _ in keepControls() }
        .onChange(of: drawer) { _, _ in keepControls() }
        #else
        .onChange(of: stream.paused) { _, paused in
            // Play/Pause works from the picture too. Select then resumes.
            if paused { openControls() } else { keepControls() }
        }
        .onChange(of: focused) { _, _ in keepControls() }
        .background {
            // The controls do it themselves, and move focus along.
            LiveTVScrubReader(scrubber: scrubber, onLost: { if !takesFocus { scrubber.cancel() } }) { keepControls() }
        }
        .onChange(of: drawer) { _, open in
            keepControls()
            // Back returns to the button, or the picture, that opened the list.
            if !open, takesFocus { controls = true }
        }
        #endif
        .onChange(of: voiceOver, initial: true) { _, enabled in
            if enabled { revealControls() } else { keepControls() }
        }
        .onDisappear { hideTimer.cancel() }
        .onDisappear {
            #if os(tvOS)
            store.dropWaitingSteps()
            #endif
            store.deactivate()
        }
        #if os(tvOS)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !drawer, stream.scheduled == nil, stream.expanded {
                // Control Center and sleep can drop focus without a change
                // that SwiftUI sees. Clear it first so the claim is not a no-op.
                focused = nil
                if takesFocus, stream.phase != .failed {
                    // The controls land anew where they were.
                    entry = focus.place ?? entry
                    takesFocus = false
                    DispatchQueue.main.async { takesFocus = true }
                } else if !takesFocus {
                    DispatchQueue.main.async { focused = "picture" }
                }
            }
        }
        #else
        // The phone keeps the touches in its status column. Showing the status
        // beside the channels makes the column part of their safe area.
        .statusBarHidden(isFullScreen && !(drawer && statusColumn != nil))
        .background {
            Button(.playerControlsPlayPause) { stream.togglePause() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
                .accessibilityHidden(true)
                .disabled(!stream.canSeek || stream.phase != .playing || drawer || showTracks || showSettings)
        }
        #endif
    }

    /// The controls stay for a while from here on. No state of the view changes
    /// for it, or each move of focus would draw the player again.
    private func keepControls() {
        hideTimer.restart { await hideWhenDue() }
    }

    private func hideWhenDue() async {
        guard controls, !drawer, stream.phase == .playing, !voiceOver else { return }
        #if os(iOS)
        guard !stream.paused, !showTracks, !showSettings, stream.scheduled?.model.isScrubbing != true else { return }
        #else
        // While paused only what the viewer opened stays.
        guard !scrubbing, menu == nil, !stream.paused || !takesFocus else { return }
        if focus.hasPanel || showsTimelineOnly && isPictureTouched { return }
        #endif
        #if os(iOS)
        let delay = 4.0
        #else
        // As long as in the library player.
        let delay = !showsTimelineOnly ? 5.0 : focus.wasTouched ? TVPlayerMetrics.touchedTimelineStays : TVPlayerMetrics.skippedTimelineStays
        #endif
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard !Task.isCancelled, !voiceOver, controls else { return }
        #if os(iOS)
        // Keep captions above the transport until its last frame is gone.
        fadingTransport = true
        withAnimation(.easeOut(duration: 0.2), completionCriteria: .removed) {
            controls = false
        } completion: {
            fadingTransport = false
        }
        #else
        hideControls()
        #endif
    }

    private func revealControls() {
        keepControls()
        controls = true
        #if os(tvOS)
        showsTimelineOnly = false
        if voiceOver && stream.phase != .failed { takesFocus = true }
        #endif
    }

    #if os(tvOS)
    /// Pause comes first, as in the library player, where a second Select pauses.
    private func openControls() {
        guard !takesFocus else { return keepControls() }
        scrubber.settle()
        scrubber.cancel()
        entry = .button(stream.phase == .playing ? .pause : .channels)
        controls = true
        showsTimelineOnly = false
        keepControls()
        takesFocus = true
    }

    /// What captions rise above.
    private var captionObstruction: CGFloat {
        guard controls, !drawer, stream.phase == .playing, takesFocus || showsTimelineOnly else { return 0 }
        if showsTimelineOnly { return TVPlayerMetrics.peekHeight }
        if isRowFocused { return TVPlayerMetrics.openDockHeight }
        return TVPlayerMetrics.dockHeight
    }

    private var isShelfOpen: Bool { isRowFocused && takesFocus && !drawer }

    private func focusMoved(to place: LiveTVHUD.Place?) {
        focus.place = place
        let isRow = if case .shelf = place { true } else { false }
        if isRowFocused != isRow { isRowFocused = isRow }
    }

    private func hideControls() {
        withAnimation(.easeOut(duration: 0.2)) {
            controls = false
            takesFocus = false
            showsTimelineOnly = false
        }
        limit = nil
        menu = nil
        focusMoved(to: nil)
    }

    /// Back closes one layer the viewer opened at a time, as in the library player.
    private func back() {
        if TVControlReceiver.shared.cancelStart() { return }
        scrubber.settle()
        if drawer {
            drawer = false
        } else if scrubber.scrub != nil {
            scrubber.cancel()
        } else if menu != nil {
            menu = nil
        } else if takesFocus, stream.phase == .playing {
            hideControls()
        } else {
            stream.stop()
        }
    }

    /// Pauses at once. A second press right after goes to the last channel,
    /// which plays: the pause belongs to the channel left behind.
    private func playPause() {
        guard !drawer, menu == nil, !scrubbing, stream.phase == .playing, let previous = stream.previousChannel else {
            doublePlayPause.forget()
            return stream.togglePause()
        }
        if doublePlayPause.press() {
            select(previous)
        } else {
            stream.togglePause()
        }
    }

    /// Left and Right over the picture. They stop at live and at the oldest
    /// moment the channel keeps.
    private func skipOverPicture(_ direction: TVPressCaptureView.ArrowDirection) {
        if scrubber.scrub != nil { return scrubber.click(direction) }
        limit = stream.limit(direction)
        if limit == nil { scrubber.click(direction) }
        showTimeline()
    }

    /// A held Left or Right runs through what the channel keeps until Select.
    private func runOverPicture(_ direction: TVPressCaptureView.ArrowDirection) {
        limit = stream.limit(direction)
        if limit == nil { scrubber.run(direction) }
        showTimeline()
    }

    /// A finger on the remote shows the timeline, as in the library player.
    private func touchedPicture(_ isTouched: Bool) {
        isPictureTouched = isTouched
        if showsTimelineOnly { return keepControls() }
        guard isTouched, !controls, !drawer, !takesFocus, !stream.paused, stream.phase == .playing else { return }
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) { showTimeline(isTouched: true) }
    }

    private func showTimeline(isTouched: Bool = false) {
        focus.wasTouched = isTouched
        showsTimelineOnly = true
        controls = true
        keepControls()
    }

    private func showChannels(from origin: LiveTVHUD.Place?) {
        listOpener = isDrawerHeld ? .hold : origin == .button(.channels) ? .button : .other
        if let origin { entry = origin }
        drawer = true
    }

    #endif

    /// Keep the picture and its gestures separate from the chrome. Nothing
    /// fades while tuning, paused, reading an error, or browsing channels.
    private var picture: some View {
        ZStack {
            #if os(iOS)
            let covered = isFullScreen && !drawer && (controls || fadingTransport)
            LiveTVVideo(stream: stream, bottomObstruction: covered ? captionObstruction : 0, isClearForLogo: !covered)
                .allowsHitTesting(false)
            if stream.paused && stream.phase == .playing && !drawer && !(isFullScreen && isDuo) {
                if let model = stream.scheduled?.model,
                   model.selectedSubtitleId != nil || model.selectedSecondarySubtitleId != nil,
                   !isFullScreen || controls {
                    // Captions rise above the toolbar into the middle of short
                    // windows. Keep the resume gesture and the toolbar's Play
                    // button without drawing a second button over the cue.
                    Color.clear
                        .frame(width: 58, height: 58)
                        .contentShape(Circle())
                        .onTapGesture { stream.togglePause() }
                        .accessibilityHidden(true)
                } else {
                    Button { stream.togglePause() } label: {
                        Image(systemName: "play.fill").font(.title2)
                            .frame(width: 58, height: 58).background(.black.opacity(0.62), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.playerControlsPlay))
                }
            }
            #else
            LiveTVVideo(stream: stream, bottomObstruction: captionObstruction).allowsHitTesting(false)
            #endif
            // The last frame of a stream that stopped does not pass for a
            // playing one.
            if stream.phase == .reconnecting { Color.black.opacity(0.6) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .overlay {
            #if os(iOS)
            ZStack {
                playbackStatus
                notice
            }
            // Above the controls, and still there once they fade.
            .padding(.bottom, isFullScreen && !drawer ? transportHeight : 0)
            #else
            // Clear of the timeline, which stands across the middle with the rows open.
            playbackStatus.padding(.bottom, isShelfOpen ? TVPlayerMetrics.openDockHeight : 0)
            #endif
        }
    }

    @ViewBuilder
    private var notice: some View {
        if let notice = stream.notice, stream.phase == .playing {
            LiveTVMessageCard(message: notice).transition(.opacity)
        }
    }

    private var upNext: String? {
        guard let session = stream.scheduled?.session,
              let next = store.awaited(on: session.channelId, in: session.phase, locale: locale) else { return nil }
        return store.format(locale: locale).upNext(next, now: store.serverNow)
    }

    /// What stands in for the picture.
    @ViewBuilder
    private var playbackStatus: some View {
        if let status = stream.status {
            #if os(iOS)
            LiveTVMessageCard(message: status, upNext: upNext, retry: stream.retry)
            #else
            // The remote reaches "Try again" in the row of controls.
            LiveTVMessageCard(message: status, upNext: upNext)
            #endif
        }
    }

    #if os(iOS)
    /// iPad windows and the open Duo can ignore app rotation requests.
    /// Resize inside the window for all three controls, including swipes.
    private var resizesInPlace: Bool {
        UIDevice.current.userInterfaceIdiom == .pad ||
            (horizontalSize == .regular && verticalSize == .regular)
    }

    private func toggleVideoSize() {
        if resizesInPlace {
            isFullScreen.toggle()
        } else {
            orientation.rotateLivePlayer()
        }
    }

    private func pictureSwipe(fullScreen: Bool) -> some Gesture {
        DragGesture(minimumDistance: 24).onEnded { value in
            guard !drawer else { return }
            switch LiveTVPictureSwipe(translation: value.translation, fullScreen: fullScreen) {
            case .expand, .shrink: toggleVideoSize()
            case .dock: stream.expanded = false
            case nil: break
            }
        }
    }

    /// In portrait the space below the video is a channel browser. Its
    /// scroll position is independent of the guide that opened the player.
    private func portrait(in proxy: GeometryProxy) -> some View {
        // On an open Duo the hinge can run across the video. Reserve the
        // upper pane for playback and start the controls below the fold.
        let height = tabletop.map { $0.videoMaxY - proxy.frame(in: .global).minY }
        let clearance = tabletop.map { $0.controlsMinY - $0.videoMaxY } ?? 0
        // Without a picture, large text gets more room to say why.
        let needsRoom = stream.phase == .failed && typeSize >= .xxLarge
        let pictureHeight = height ?? min(needsRoom ? .infinity : proxy.size.width * 9 / 16, proxy.size.height / 2)
        let hasColumn = isDuo
        let columnBrowses = hasColumn && columnHoldsBrowsing(in: proxy, below: pictureHeight + clearance)
        return VStack(spacing: 0) {
            picture
                .frame(height: pictureHeight)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: toggleVideoSize)
                .simultaneousGesture(pictureSwipe(fullScreen: false))
                .padding(.bottom, clearance)
            let details = VStack(spacing: 4) {
                currentProgram
                if stream.scheduled == nil, stream.canSeek {
                    HStack(spacing: 6) {
                        LiveTVSkipButton(stream: stream, direction: .backward)
                        LiveTVRewindBar(stream: stream)
                        LiveTVSkipButton(stream: stream, direction: .forward)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            // Large text needs the room: the program scrolls away with the list.
            let scrolls = typeSize.isAccessibilitySize
            VStack(spacing: 0) {
                if !scrolls {
                    // VoiceOver reads the program, then the column, then the list.
                    details.accessibilitySortPriority(hasColumn ? 2 : 0)
                    Divider()
                }
                LiveTVChannelBrowser(store: store, channelID: stream.channel?.id, select: select,
                                     lead: scrolls ? AnyView(details) : nil,
                                     headerStyle: columnBrowses ? .field($browseRequest) : .full)
                if !hasColumn {
                    Divider()
                    HStack(spacing: 6) {
                        guideButton
                        Spacer(minLength: 0)
                        trackButtons
                        if stream.offersPause { pauseButton }
                        windowButton
                        rotateButton
                        closeButton
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial)
                }
            }
            .padding(sideEdge == .leading ? .leading : .trailing,
                     hasColumn && statusColumn == nil ? LiveTVSideLayout.ownColumnWidth : 0)
        }
        .overlay {
            if hasColumn { sideColumn { playerButtons(browsing: columnBrowses) } }
        }
        .background(Color.siloBackground.ignoresSafeArea())
    }

    // MARK: iPhone Duo

    /// Folded, or open on its side, the window has a column for the status.
    /// The open phone held upright has none, but is the only phone window
    /// that is regular both ways.
    private var isDuo: Bool {
        statusColumn != nil || (resizesInPlace && UIDevice.current.userInterfaceIdiom == .phone)
    }

    /// Where the column is; the physical right where iOS keeps none.
    private var sideEdge: HorizontalEdge { statusColumn?.edge ?? rightEdge }
    private var rightEdge: HorizontalEdge { direction == .rightToLeft ? .leading : .trailing }

    /// More, Pause, full screen, Close, and Picture in Picture if the device has
    /// it. Captions and the rooms of a live channel take two places.
    private var playerIcons: Int {
        let hasBoth = stream.scheduled == nil && stream.hasCaptions && showRooms != nil
        return (pictureInPicture.isSupported ? 5 : 4) + (hasBoth ? 1 : 0)
    }

    /// Pause keeps its place in the column, dimmed, while a channel opens or
    /// comes back, so that the buttons around it don't move.
    private var keepsTransport: Bool {
        stream.offersPause || stream.phase == .tuning || stream.phase == .reconnecting
    }

    /// Whether filter and search fit into the column beside the player's
    /// buttons. On the open phone it starts where the picture ends. Folded it
    /// starts below the status, which grows with a Live Activity.
    private func columnHoldsBrowsing(in proxy: GeometryProxy, below pictureEnd: CGFloat) -> Bool {
        let status = sideEdge == rightEdge ? corners.upperRight.height : corners.upperLeft.height
        return LiveTVSideLayout.holdsBrowsing(
            icons: playerIcons,
            top: statusColumn == nil ? pictureEnd : status - proxy.safeAreaInsets.top,
            windowHeight: proxy.size.height + proxy.safeAreaInsets.bottom
        )
    }

    /// Everything under the picture that is not the program or the list.
    private func playerButtons(browsing: Bool) -> some View {
        LiveTVSideControls(holdsBrowsing: browsing, reservedIcons: playerIcons) {
            browseButtons
        } playback: {
            Group {
                if !browsing { sideGuideButton }
                // As in the row: Pause and Close don't stand side by side.
                trackButtons
                if keepsTransport { pauseButton }
                windowButton
                rotateButton
                closeButton
            }
            .accessibilityShowsLargeContentViewer()
        }
    }

    @ViewBuilder private var browseButtons: some View {
        sideGuideButton
        LiveTVBrowseButtons(store: store) { browseRequest = $0 }
    }

    private var sideGuideButton: some View {
        LiveTVSideButton(.tvGuideGuide, systemImage: "tablecells") {
            store.requestFullGuide(channelID: stream.channel?.id)
        }
    }

    /// Stands controls at the bottom of the column, where the thumb is, and
    /// above the camera where that is below them.
    private func sideColumn(@ViewBuilder _ controls: () -> some View) -> some View {
        let camera = sideEdge == rightEdge ? corners.lowerRight.height : corners.lowerLeft.height
        let isCamera = camera >= StatusColumnLayout.minimumWidth
        return HStack(spacing: 0) {
            if sideEdge == .trailing { Spacer(minLength: 0) }
            let column = VStack(spacing: 0) {
                Spacer(minLength: 0)
                controls()
            }
            .padding(.bottom, isCamera ? camera + 8 : LiveTVSideLayout.bottomMargin)
            if let statusColumn {
                column.statusColumnCentered(statusColumn)
            } else {
                column.frame(width: LiveTVSideLayout.ownColumnWidth)
            }
            if sideEdge == .leading { Spacer(minLength: 0) }
        }
        .ignoresSafeArea(edges: [sideEdge == .leading ? .leading : .trailing, .bottom])
        .accessibilitySortPriority(1)
    }

    /// Full screen on the Duo: the controls of the player for films and
    /// episodes, in its places and from its parts. Channels and the guide join
    /// its row of pills, and what is live stands above the timeline.
    private var playerChrome: some View {
        // All but the timeline steps back for the preview of a drag.
        let scrubs = stream.scheduled?.model.showsScrubPreview == true
        let receding = scrubs ? 0.12 : 1
        return ZStack {
            // The picture under it takes the taps that show and hide this.
            Color.black.opacity(scrubs ? 0.55 : 0.4).ignoresSafeArea().allowsHitTesting(false)
            // Mid-screen, not mid-way between the bars.
            if showsCenterCluster {
                centerCluster
                    .opacity(receding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    closeButton
                    if showsCurrentProgram { chromeTitle }
                    Spacer(minLength: 0)
                    windowButton
                    rotateButton
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .buttonStyle(MobilePlayerGlassButtonStyle())
                .opacity(receding)
                // Open, the phone keeps the touches in its hidden status strip.
                .padding(statusColumn?.edge == .leading ? .leading : .trailing,
                         resizesInPlace ? max(0, (statusColumn?.width ?? 0) - Self.chromeMargin) : 0)
                Spacer(minLength: 0)
                VStack(spacing: 10) {
                    liveLine.opacity(receding)
                    if let model = stream.scheduled?.model, stream.phase == .playing {
                        MobilePlayerTimeline(viewModel: model, showsRemainingTime: $showsRemainingTime)
                            .disabled(stream.isShared)
                            // Its targets reach past what it draws. What is
                            // live has no button above the clocks' right end.
                            .padding(.top, -28)
                            .padding(.bottom, -14)
                    } else if stream.canSeek {
                        LiveTVRewindBar(stream: stream)
                    }
                    ViewThatFits(in: .horizontal) {
                        pillRow(words: true)
                        pillRow(words: false)
                    }
                    // Ends where the timeline ends.
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(receding)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chromeBottomHeight = $0 }
            }
            .padding([.horizontal, .top], Self.chromeMargin)
            .padding(.bottom, 2)
            // The strip with the camera is at one side only. The same room on
            // the other side centers the bars on the display.
            .padding(.leading, statusColumn?.edge == .trailing ? sideInset : 0)
            .padding(.trailing, statusColumn?.edge == .leading ? sideInset : 0)
        }
        .animation(.easeOut(duration: 0.18), value: scrubs)
    }

    private static let chromeMargin: CGFloat = 16

    /// A message takes its place.
    private var showsCenterCluster: Bool { stream.offersPause && stream.status == nil && stream.notice == nil }

    /// What captions rise above while the controls show.
    private var captionObstruction: CGFloat {
        isDuo && showsCenterCluster
            ? LiveTVSideLayout.captionObstruction(barsHeight: transportHeight, windowHeight: windowHeight)
            : transportHeight
    }

    private var centerCluster: some View {
        let playing = stream.phase == .playing
        return MobilePlayerCenterCluster(
            isPlaying: !stream.paused,
            skipIntervals: SeekIntervalPreferences.shared.pair(for: .videoPlayer),
            canSkipBackward: playing && stream.canSeek, canSkipForward: playing && stream.canSeek && stream.behindLive,
            canPlayPause: playing,
            skipBackward: { skip(.backward) },
            togglePlayPause: { stream.togglePause() },
            skipForward: { skip(.forward) }
        )
    }

    private func skip(_ direction: SeekDirection) {
        keepControls()
        let seconds = Double(SeekIntervalPreferences.shared.pair(for: .videoPlayer)[direction])
        stream.skip(by: direction == .backward ? -seconds : seconds)
    }

    /// The channel and the time over the title, as the player has the series.
    private var chromeTitle: some View {
        LiveTVNow(store: store) { instant in
            if let channel = stream.channel {
                let slot = store.nowAndNext(for: channel.id).now
                let range = slot.flatMap { $0.hasListing ? format.zonedTimeRange($0.shownRange.start, $0.shownRange.end) : nil }
                let episode = slot?.detailProgram.flatMap(format.episodeLine)
                VStack(alignment: .leading, spacing: 1) {
                    // i18n-ignore: punctuation between a channel, an episode and a time
                    Text(verbatim: [channel.displayName, episode, range].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.65))
                    Text(verbatim: slot?.gridTitle(locale: locale) ?? channel.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .marked(slot?.detailProgram?.playerMark(at: instant))
                }
                .lineLimit(1)
                .shadow(color: .black.opacity(0.5), radius: 6, y: 1)
                .layoutPriority(-1)
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// Live, or the way back to it, and what is on next.
    private var liveLine: some View {
        LiveTVNow(store: store) { _ in
            HStack(spacing: 10) {
                if stream.canSeek, stream.behindLive {
                    Button { stream.goLive(); revealControls() } label: {
                        Text(.tvPlayerGoLive)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.white, in: Capsule())
                            .padding(.vertical, 10).contentShape(Rectangle())
                    }
                    .padding(.vertical, -10)
                } else if stream.phase == .playing {
                    HStack(spacing: 6) {
                        Circle().fill(.red).frame(width: 7, height: 7)
                        Text(.tvPlayerLive)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.white.opacity(0.14), in: Capsule())
                }
                if let id = stream.channel?.id, let next = store.nowAndNext(for: id).next?.gridTitle(locale: locale) {
                    Text(.tvPlayerNext(AppLanguage.isolated(next))).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 0)
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }

    private func pillRow(words: Bool) -> some View {
        HStack(spacing: 8) {
            pill(.tvPlayerChannels, systemImage: "list.bullet", word: words) { drawer = true }
            pill(.tvGuideGuide, systemImage: "tablecells", word: words) {
                store.requestFullGuide(channelID: stream.channel?.id)
            }
            if stream.scheduled != nil {
                pill(.playerTracksTitle, systemImage: "captions.bubble", word: words) { showTracks = true }
                pill(.playerSettingsSheetTitle, systemImage: "ellipsis", word: false) { showSettings = true }
            } else if stream.hasCaptions {
                captionsButton
            }
            if let showRooms {
                pill(.remoteDevicesTitle, systemImage: SiloRemoteRoomsButton.symbol, word: false, action: showRooms)
            }
        }
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.white)
        .buttonStyle(MobilePlayerGlassButtonStyle())
    }

    private func pill(_ title: LocalizedStringResource, systemImage: String, word: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if word {
                HStack(spacing: 5) {
                    Image(systemName: systemImage)
                    Text(title)
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .frame(height: SiloTheme.topBarIconHitSize)
            } else {
                Image(systemName: systemImage).frame(width: 44, height: 44)
            }
        }
        .accessibilityLabel(Text(title))
    }

    /// Open, the column is no part of the full screen player's safe area.
    private var sideInset: CGFloat { resizesInPlace ? 0 : statusColumn?.width ?? 0 }

    @ViewBuilder
    private var trackButtons: some View {
        if stream.scheduled != nil {
            Menu {
                Button { showTracks = true } label: { Label(.playerTracksTitle, systemImage: "captions.bubble") }
                Button { showSettings = true } label: { Label(.playerSettingsSheetTitle, systemImage: "gearshape") }
                if let showRooms {
                    Button(action: showRooms) { Label(.remoteDevicesTitle, systemImage: SiloRemoteRoomsButton.symbol) }
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text(.playerSettingsSheetTitle))
        } else {
            if stream.hasCaptions { captionsButton }
            if let showRooms {
                Button(action: showRooms) {
                    Image(systemName: SiloRemoteRoomsButton.symbol).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(Text(.remoteDevicesTitle))
                .accessibilityIdentifier("live.rooms")
            }
        }
    }

    /// Nil while the server does not have this channel in its list of devices.
    private var showRooms: (() -> Void)? {
        SiloRemoteDevices.shared.channelSession.map { session in
            {
                keepControls()
                SiloRemotePickerPresenter.present(session: session)
            }
        }
    }

    @ViewBuilder
    private var windowButton: some View {
        if pictureInPicture.isSupported, pictureInPicture.hasSource {
            Button { pictureInPicture.toggle() } label: {
                Image(systemName: pictureInPicture.isActive ? "pip.exit" : "pip.enter")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
            .accessibilityLabel(Text(pictureInPicture.isActive
                ? LocalizedStringResource.playerControlsStopPictureInPicture : .playerControlsStartPictureInPicture))
        }
    }

    @ViewBuilder
    private var rotateButton: some View {
        let button = Button(action: toggleVideoSize) {
            Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        if resizesInPlace {
            button.accessibilityLabel(isFullScreen ? Text(.webPlayerControlsExitFullscreen) : Text(.webPlayerControlsFullscreen))
        } else {
            button.accessibilityLabel(Text(orientation.nextPlayerOrientation.rotateToLabel))
        }
    }
    #endif

    private func fullScreen(bottomInset: CGFloat = 0) -> some View {
        ZStack {
            #if os(tvOS)
            picture.ignoresSafeArea()
            if !takesFocus && !drawer && stream.phase != .failed {
                Color.clear.contentShape(Rectangle())
                    .focusable()
                    .focused($focused, equals: "picture")
                    .defaultFocus($focused, "picture")
                    .focusEffectDisabled()
                    .onAppear { focused = "picture" }
                    .onTapGesture { if scrubber.scrub != nil { scrubber.commit() } else { openControls() } }
                    .background {
                        ZStack {
                            TVDirectionalPressGestureView(
                                isActive: true, onArrowTap: skipOverPicture, onArrowHoldBegin: runOverPicture
                            )
                            TVVerticalSwipeObserver(isActive: !scrubbing, onTouch: touchedPicture) {
                                openControls()
                            }
                        }
                        .frame(width: 1, height: 1)
                    }
            }
            // Stays while the list is open, to hear the button come up.
            TVVerticalPressObserver(
                isActive: !drawer && !scrubbing && menu == nil && stream.phase != .failed,
                onBegan: { focus.pressOrigin = focus.place },
                onTap: { _ in if !takesFocus { openControls() } },
                onHold: { _ in
                    // A card's panel stands over the controls and has the remote.
                    guard !focus.hasPanel else { return }
                    isDrawerHeld = true
                    showChannels(from: takesFocus ? focus.pressOrigin ?? .button(.pause) : nil)
                },
                onRelease: { isDrawerHeld = false }
            )
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
            #else
            ZStack {
                picture
                // On the Duo no button stands in a paused picture. As in the
                // player for films, a tap shows and hides the controls there too.
                if drawer || (stream.phase == .playing && (!stream.paused || isDuo)) {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture {
                            if drawer { drawer = false }
                            else if controls { controls = false }
                            else { revealControls() }
                        }
                }
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .simultaneousGesture(pictureSwipe(fullScreen: true))
            #endif
            if !drawer && (controls || stream.phase == .failed) {
                #if os(iOS)
                if isDuo {
                    playerChrome
                        .onChange(of: chromeBottomHeight, initial: true) { _, height in
                            transportHeight = height + bottomInset + 14
                        }
                        .transition(.opacity)
                } else {
                    transport(bottomInset: bottomInset)
                }
                #else
                if stream.phase == .failed {
                    transport(bottomInset: bottomInset)
                } else if takesFocus {
                    LiveTVHUD(
                        store: store, scrubber: scrubber, entry: entry, onFocus: focusMoved, menu: $menu,
                        showsCaptions: showsCaptions, toggleCaptions: toggleCaptions, select: select,
                        showChannels: showChannels, onPanel: { focus.hasPanel = $0; keepControls() }, onInteraction: { keepControls() }, onHide: hideControls
                    )
                    .transition(.opacity)
                } else {
                    TVPlayerChrome(isTimelineOnly: showsTimelineOnly, isIdentityOnly: !showsTimelineOnly) {
                        LiveTVIdentity(store: store)
                    } corner: {} timeline: {
                        if showsTimelineOnly { LiveTVTimeline(store: store, scrubber: scrubber, note: limit) }
                    } buttons: {} shelf: {}
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
                #endif
            }
        }
        #if os(tvOS)
        .overlay {
            if !controls, !drawer, stream.paused, stream.phase == .playing { TVPlayerPausedCapsule() }
        }
        .task(id: stream.lastItem) { await followCaptions() }
        #endif
        .modifier(channelsLayout)
        #if os(iOS)
        .overlay {
            if drawer, case .field = channelsHeader {
                sideColumn {
                    LiveTVSideControls(holdsBrowsing: true) { browseButtons } playback: {
                        LiveTVSideButton(.commonDone, systemImage: "checkmark") { drawer = false }
                    }
                }
            }
        }
        #endif
    }

    #if os(iOS)
    /// The list beside the picture stands on the right. The buttons go into
    /// the column if that is there too.
    private var channelsHeader: LiveTVBrowserHeader {
        guard let statusColumn else { return .full }
        return statusColumn.edge == rightEdge ? .field($browseRequest) : .line(cornerClearance: corners.upperRight.width)
    }
    #endif

    /// What is on, the timeline and the row of controls, everywhere but on the Duo.
    private func transport(bottomInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsCurrentProgram { currentProgram }
            #if os(iOS)
            if let model = stream.scheduled?.model, stream.phase == .playing {
                MobilePlayerTimeline(viewModel: model, showsRemainingTime: $showsRemainingTime)
                    .disabled(stream.isShared)
                    // Its targets reach past what it draws. "Go to live"
                    // keeps its own.
                    .padding(.top, -20)
                    .padding(.bottom, -14)
            } else if stream.canSeek {
                LiveTVRewindBar(stream: stream)
            }
            controlRow
            #else
            remoteControls
            #endif
        }
        #if os(iOS)
        // Keep the whole hit target clear of iPad window resize handles.
        .padding(.horizontal, resizesInPlace ? 40 : 22)
        .padding(.bottom, resizesInPlace ? 44 : 10)
        // The video reaches the window edge. The controls start
        // inside its safe area and grow with text and the timeline.
        .padding(.top, 32)
        .onGeometryChange(for: CGFloat.self) { $0.size.height + bottomInset } action: {
            transportHeight = $0
        }
        #else
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
        .padding(.top, 64)
        #endif
        .background(LiveTVBannerShade().ignoresSafeArea())
        .frame(maxHeight: .infinity, alignment: .bottom)
        .transition(.opacity)
    }

    #if os(iOS)
    private var controlRow: some View {
        HStack(spacing: 18) {
            guideButton
            channelsButton
            Spacer(minLength: 0)
            trackButtons
            if stream.canSeek {
                LiveTVSkipButton(stream: stream, direction: .backward) { keepControls() }
                pauseButton
                LiveTVSkipButton(stream: stream, direction: .forward) { keepControls() }
            } else if stream.offersPause {
                pauseButton
            }
            windowButton
            rotateButton
            closeButton
        }
        .buttonBorderShape(.capsule)
        .buttonStyle(.plain)
    }
    #endif

    private var channelsLayout: LiveTVChannelsLayout {
        #if os(iOS)
        LiveTVChannelsLayout(store: store, channelID: stream.channel?.id, presented: $drawer,
                             header: channelsHeader, select: select)
        #else
        LiveTVChannelsLayout(store: store, channelID: stream.channel?.id, presented: $drawer, isHeld: isDrawerHeld,
                             opener: listOpener, select: select)
        #endif
    }

    /// Large text leaves no room on a phone for both this and a message.
    private var showsCurrentProgram: Bool {
        #if os(iOS)
        !typeSize.isAccessibilitySize || (stream.phase != .failed && stream.notice == nil)
        #else
        true
        #endif
    }

    private var showsProgramProgress: Bool {
        #if os(iOS)
        !(isFullScreen && stream.scheduled != nil && stream.phase == .playing)
        #else
        true
        #endif
    }

    private var currentProgram: some View {
        LiveTVNow(store: store) { instant in
            if let channel = stream.channel {
                let programs = store.nowAndNext(for: channel.id)
                let slot = programs.now
                #if os(iOS)
                let large = typeSize.isAccessibilitySize
                #else
                let large = false
                #endif
                let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    LiveTVChannelTile(channel: channel, size: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Group {
                            let station = Text(verbatim: channel.displayName).fontWeight(.semibold)
                            if let slot, slot.hasListing {
                                let range = Text(verbatim: format.zonedTimeRange(slot.shownRange.start, slot.shownRange.end))
                                    .monospacedDigit()
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 8) { station; range }.fixedSize()
                                    VStack(alignment: .leading, spacing: 2) {
                                        station
                                        range.minimumScaleFactor(0.8)
                                    }
                                }
                            } else {
                                station
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.84))
                        if let title = slot?.gridTitle(locale: locale), title != channel.name {
                            Text(verbatim: title).font(.headline)
                                .lineLimit(large ? nil : 2)
                                .opacity(slot?.isUnlisted == true ? 0.7 : 1)
                        }
                        #if os(iOS)
                        // Back-to-back episodes of one series read the same without it.
                        if let line = slot?.detailProgram.flatMap(format.episodeLine) {
                            Text(verbatim: line).font(.caption).foregroundStyle(.white.opacity(0.84))
                        }
                        #endif
                        if let program = slot?.detailProgram { LiveTVPlayerFacts(program: program, now: instant) }
                        if slot?.isUnlisted != true, let next = programs.next?.gridTitle(locale: locale) {
                            Text(.tvPlayerNext(AppLanguage.isolated(next)))
                                .font(.caption).foregroundStyle(.white.opacity(0.84))
                        }
                        if let slot, slot.hasListing, showsProgramProgress {
                            LiveTVElapsed(fraction: liveTVProgress(start: slot.shownRange.start, end: slot.shownRange.end, now: instant),
                                          tint: channel.liveTint)
                                .padding(.top, 3)
                        }
                    }
                    .lineLimit(large ? nil : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(tvOS)
                    LiveTVLag(stream: stream)
                    #else
                    if stream.canSeek, stream.behindLive {
                        Button(.tvPlayerGoLive) { stream.goLive(); revealControls() }
                            .font(.subheadline.bold()).buttonStyle(.bordered).buttonBorderShape(.capsule)
                    } else if stream.phase == .playing {
                        HStack(spacing: 5) {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            Text(.tvPlayerLive).font(.caption.bold()).textCase(.uppercase)
                        }
                    }
                    #endif
                }
            }
        }
    }

    private var guideButton: some View {
        Button { store.requestFullGuide(channelID: stream.channel?.id) } label: {
            Label(AppLanguage.string(.tvGuideGuide, locale: locale), systemImage: "tablecells")
                #if os(iOS)
                .font(.body.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                .frame(minHeight: 44).contentShape(Rectangle())
                #endif
        }
        .focused($focused, equals: "guide")
        .accessibilityLabel(Text(.tvGuideGuide))
    }

    private var channelsButton: some View {
        Button {
            #if os(tvOS)
            entry = .button(.channels)
            listOpener = .button
            #endif
            drawer = true
        } label: {
            Label(AppLanguage.string(.tvPlayerChannels, locale: locale), systemImage: "list.bullet")
                .frame(minHeight: 44)
                #if os(iOS)
                .contentShape(Rectangle())
                #endif
        }
        .focused($focused, equals: "channels")
    }

    #if os(tvOS)
    /// What a failed channel offers: another try, or a way to another channel.
    private var remoteControls: some View {
        let retries = stream.status?.canRetry == true
        let entry = retries ? "retry" : "channels"
        return HStack(spacing: 18) {
            if retries {
                Button(.commonTryAgain, action: stream.retry)
                    .focused($focused, equals: "retry")
            }
            Spacer(minLength: 0)
            if let id = stream.channel?.id, store.canStep(from: id) {
                Button { store.stepChannel(-1) } label: { Image(systemName: "chevron.up") }
                    .focused($focused, equals: "down")
                    .accessibilityLabel(Text(.tvPlayerChannelDown))
                Button { store.stepChannel(1) } label: { Image(systemName: "chevron.down") }
                    .focused($focused, equals: "up")
                    .accessibilityLabel(Text(.tvPlayerChannelUp))
            }
            guideButton
            channelsButton
            closeButton
        }
        .buttonBorderShape(.capsule)
        .buttonStyle(.bordered)
        .focusSection()
        .defaultFocus($focused, entry, priority: .userInitiated)
        .modifier(LiveTVRowLanding(focus: $focused, entry: entry))
        // The row can come with the player itself, too early for a claim. Let
        // go of the control that was replaced and land anew.
        .onAppear { focused = nil }
    }
    #endif

    private var closeButton: some View {
        Button { stream.stop() } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .focused($focused, equals: "close")
        .accessibilityLabel(Text(.playerAudioClose))
    }

    #if os(iOS)
    private var pauseButton: some View {
        Button { stream.togglePause() } label: {
            Image(systemName: stream.paused ? "play.fill" : "pause.fill")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .focused($focused, equals: "pause")
        .disabled(stream.phase != .playing)
        .accessibilityLabel(stream.paused ? Text(.playerControlsPlay) : Text(.playerControlsPause))
    }
    #endif

    private var showsCaptions: Bool { stream.direct == nil ? captions : stream.showsDirectCaptions }

    private func toggleCaptions() {
        if stream.direct != nil { return stream.toggleDirectCaptions() }
        Task {
            guard let item = stream.player.currentItem,
                  let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  stream.player.currentItem === item, let first = group.options.first else { return }
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            item.select(selected == nil ? first : nil, in: group)
        }
    }

    private func followCaptions() async {
        captions = false
        guard let item = stream.lastItem else { return }
        let changes = NotificationCenter.default.notifications(
            named: AVPlayerItem.mediaSelectionDidChangeNotification, object: item
        )
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
              !Task.isCancelled, stream.player.currentItem === item else { return }
        captions = item.currentMediaSelection.selectedMediaOption(in: group) != nil
        for await _ in changes {
            guard !Task.isCancelled, stream.player.currentItem === item else { return }
            captions = item.currentMediaSelection.selectedMediaOption(in: group) != nil
        }
    }

    #if os(iOS)
    private var captionsButton: some View {
        Button {
            keepControls()
            toggleCaptions()
        } label: {
            Image(systemName: showsCaptions ? "captions.bubble.fill" : "captions.bubble")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .focused($focused, equals: "captions")
        .accessibilityLabel(Text(.playerHudSubtitles))
        .accessibilityAddTraits(showsCaptions ? .isSelected : [])
        .task(id: stream.lastItem) { await followCaptions() }
    }
    #endif

    private func select(_ channel: LiveTVChannel) {
        #if os(tvOS)
        takesFocus = voiceOver
        menu = nil
        #endif
        #if os(iOS)
        router.watchChannel(channel, in: store)
        #else
        stream.tune(channel, store: store)
        #endif
        drawer = false
        revealControls()
    }
}

#if os(tvOS)
/// While a channel tunes: what is on its way, for either kind of channel.
struct TVChannelTuningView: View {
    let store: LiveTVStore
    let isListOpen: Bool
    let onHeld: (Bool) -> Void
    let onChannels: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TVPlayerChrome(isIdentityOnly: true) { LiveTVIdentity(store: store) } corner: {} timeline: {} buttons: {} shelf: {}
            LiveTVMessageCard(message: .tuning)
            if !isListOpen {
                // Something has to hold focus for Back and Play/Pause.
                Color.clear.contentShape(Rectangle())
                    .focusable()
                    .focused($isFocused)
                    .focusEffectDisabled()
                    .onAppear { isFocused = true }
            }
            TVVerticalPressObserver(
                isActive: !isListOpen,
                onHold: { _ in
                    onHeld(true)
                    onChannels()
                },
                onRelease: { onHeld(false) }
            )
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
        }
    }
}
#endif

/// Dark enough for white text over a bright picture. Live and scheduled
/// channels share it.
struct LiveTVBannerShade: View {
    var body: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.76), location: 0.18),
            .init(color: .black.opacity(0.92), location: 1)
        ], startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
    }
}
#endif
