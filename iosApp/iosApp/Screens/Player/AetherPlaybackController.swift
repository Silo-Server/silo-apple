import AetherEngine
import AVFoundation
import Combine
import Foundation
import OSLog
#if os(iOS) || os(tvOS)
import MediaPlayer
import UIKit
#endif

/// Silo's single production boundary around AetherEngine.
///
/// Product/session state stays outside this type. Media load, transport, and
/// engine observation enter the app through this one generation-fenced owner.
@MainActor
final class AetherPlaybackController {
    struct EmbeddedSubtitleSelectionError: LocalizedError {
        let streamIndex: Int
        var errorDescription: String? { "The selected embedded subtitle is unavailable in the opened media." }
    }

    func validateEmbeddedSubtitleSelection(_ streamIndex: Int) throws {
        guard engine.subtitleTracks.contains(where: { !$0.isExternal && $0.id == streamIndex }) else {
            throw EmbeddedSubtitleSelectionError(streamIndex: streamIndex)
        }
    }

    struct LoadFailure: LocalizedError {
        let failure: PlaybackErrorInfo
        let underlying: Error

        var errorDescription: String? { failure.message }
    }

    struct LoadEpoch: RawRepresentable, Equatable, Hashable, Sendable {
        let rawValue: UInt64
    }

    enum Event {
        case state(PlaybackState)
        case phase(PlaybackPhase)
        case playerTime(Double)
        case duration(Double)
        case buffering(Bool)
        case subtitleLoading(Bool)
        case firstFrame
        case inventoryChanged
        case telemetryChanged
        case ended
        case failure(PlaybackErrorInfo)
        case transportRestoreFailed(String)
        /// The native route's AVPlayer appeared, went away, or changed its
        /// `timeControlStatus` or `reasonForWaitingToPlay`; read
        /// ``nativeTransport``.
        case nativeTransportChanged
        /// The current AVPlayerItem posted `playbackStalledNotification`.
        case itemStalled
        /// The current AVPlayerItem logged a failed media request
        /// (`newErrorLogEntryNotification`) on server HLS.
        case itemMediaRequestFailed
        /// ``shouldPlayWhenReady`` or ``isRestoringTransport`` changed. The
        /// engine can stay in `.loading` across a Play or Pause, so no state
        /// event follows.
        case transportIntentChanged
        /// The mounted playback route's active dynamic range changed.
        case dynamicRangeState(VideoDynamicRangeState)
    }

    /// The native route's AVPlayer transport, as AVFoundation reports it.
    struct NativeTransport: Equatable {
        let status: AVPlayer.TimeControlStatus
        /// Nil unless `status` is `.waitingToPlayAtSpecifiedRate`.
        let waitingReason: AVPlayer.WaitingReason?
        /// The player holds an item. Aether removes it when it tears the video
        /// down for the background.
        var hasItem = true
        /// Media AVPlayer has loaded past its playhead, in seconds, from the
        /// item's own loaded ranges; nil when it reports none.
        var loadedAheadSeconds: Double? = nil
    }

    struct ScopedEvent {
        let epoch: LoadEpoch
        let event: Event
    }

    /// Player/session-independent changes must still reach the product layer
    /// after a load is invalidated so Now Playing and route UI can detach.
    enum ControllerEvent {
        /// Aether changed the player/session/route that owns system media.
        case systemMediaChanged
        /// Truthful external-video capability and active-route state.
        case externalPlaybackChanged
    }

    enum SeekResult: Equatable {
        case completed(sourceSeconds: Double)
        case requiresReplan(sourceSeconds: Double)
    }

    let engine: AetherEngine
    let assSubtitles: ASSSubtitleSession
    /// Keeps a showing track's cues on screen while it is fetched again.
    let cueHold = SubtitleCueHold()
    /// Registers this engine with the process-wide audio-session ownership
    /// registry for its lifetime. Silo runs two `AetherEngine`s (audiobooks and
    /// video); without this claim the audio controller would read itself as the
    /// sole live engine and deactivate the shared `AVAudioSession` on its own
    /// teardown, cutting video playback off mid-stream. The claim also carries
    /// this engine's live activity, so the audiobook side can tell a video
    /// engine that exists from one that is actually holding audio.
    private let aetherSessionClaim: AetherAudioSessionOwnership.Claim
    var onEvent: ((ScopedEvent) -> Void)?
    var onControllerEvent: ((ControllerEvent) -> Void)?
    var onTransportAvailabilityChanged: ((Bool) -> Void)?
    /// iOS 26's Automatic Subtitles turn captions on with no read API behind
    /// them, so Aether forwarding the ask is the only observable signal. The
    /// engine has already deselected its own rendition by the time this fires;
    /// answering it means selecting a matching app track. Delivered only while
    /// a load is active, scoped to that load's epoch.
    var onSystemCaptionRequest: ((LoadEpoch, SystemCaptionRequest) -> Void)?

    private(set) var activeSpec: AetherLoadSpec?
    private(set) var activeLoadEpoch: LoadEpoch?
    /// The engine's latest seek while its picture has not reached the
    /// target, or nil. A native seek that spends its budget stops being
    /// `isSeeking` with the clock held at the target and the picture still
    /// at the old position; it stays here until a later `.landed` under its
    /// id, or the next load.
    private(set) var unlandedSeekID: UInt64?
    private var stalledSeekID: UInt64?
    /// The latest seek ran out of its budget and has still not landed.
    var seekHasStalled: Bool { unlandedSeekID != nil && stalledSeekID == unlandedSeekID }
    /// For ``syncReading`` and ``start(at:host:)``.
    var itemClock = AetherItemClock()
    var preparedStop: SyncStop?
    var isStopPrepared = false
    /// How long a Play takes to move the picture. The engine's own renderer
    /// hardly varies.
    var rendererPlayDelay = 0.25
    var playerPlayDelay = 0.1
    var timedStarts = AetherTimedStarts()
    /// Where that renderer stands still, and since when.
    var rendererStop: (time: Double, since: Double)?
    /// Playback is no longer wanted. Every pause in the app goes through
    /// ``pause()``, so a hold cannot outlast one.
    var onPause: (() -> Void)?
    /// The system took the sound away. Playback goes on after a call, but not
    /// when headphones come off (`isOver`).
    var onSoundLost: ((_ isOver: Bool) -> Void)?
    /// A call or Siri has the sound. Unlike ``isAudioSessionInterrupted``, a
    /// Play does not end this.
    var isInterrupted = false
    /// Headphones came off and stopped playback, until it is started again.
    private(set) var isOutputGone = false
    /// The engine goes on after an interruption only if it played before. One
    /// that stood still for others was meant to play as well.
    private var goesOnAfterInterruption = false
    /// The headers Aether holds for the active direct-play source, and which
    /// resolver answer installed them, so answers land in the order asked.
    private(set) var appliedRequestHeaders: [String: String] = [:]
    private var requestHeaderAsks: UInt64 = 0
    private var appliedRequestHeaderAsk: UInt64 = 0
    /// Silo's appearance for the subtitles AVPlayer draws itself
    /// (`HLSRenditionTextStyle`); nil leaves the device's caption style.
    private var hlsRenditionTextStyleRules: [AVTextStyleRule]?
    /// The last `[CMP-AUDIO]` line's load and pipeline.
    private struct LoggedAudioPipeline: Equatable {
        let epoch: LoadEpoch?
        let decoder: String?
        let delivery: AudioDelivery
    }
    private var lastLoggedAudioPipeline: LoggedAudioPipeline?

    /// Whether a transport call can reach anything. `play()`, `pause()` and
    /// `seek` all bail without a load, so a system-media surface that reports
    /// success regardless is telling the system a lie it cannot detect.
    var hasActiveLoad: Bool { activeLoadEpoch != nil && activeSpec != nil }

    /// The active spec is installed before `AetherEngine.load` so synchronous
    /// publications can be scoped to the new epoch. It is not safe to use that
    /// spec for receiver policy until the corresponding load has committed:
    /// the engine may still be exposing the outgoing AVPlayer in between.
    private(set) var hasCommittedActiveLoad = false
    private var generation: UInt64 = 0
    private var subscriptions: Set<AnyCancellable> = []
    private var didPublishFirstFrame = false
    private var didPublishEnd = false
    private var transportIntentGeneration: UInt64 = 0
    private var transportRestoreTask: Task<Void, Never>?
    /// The user's latest transport intent, independent of transient engine
    /// states such as loading, buffering, and error. A replacement load reads
    /// this after it commits so Play/Pause commands issued while loading win.
    private(set) var shouldPlayWhenReady = false {
        didSet {
            // The engine can stay in `.loading` or `.seeking` across a Play
            // or Pause, so the intent change is the only signal.
            #if os(macOS)
            refreshDisplaySleepPrevention()
            #endif
            if shouldPlayWhenReady != oldValue { publish(.transportIntentChanged) }
        }
    }
    /// A Play is rebuilding the session Aether tore down in the background:
    /// a reload of the same plan, not a stall.
    private(set) var isRestoringTransport = false {
        didSet { if isRestoringTransport != oldValue { publish(.transportIntentChanged) } }
    }
    private var transportObservations: [NSKeyValueObservation] = []
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo", category: "AetherPlayback"
    )
    private var receiverClockTask: Task<Void, Never>?
    /// Within one load.
    private var receiverClockRestarts = 0
    private var itemStallSubscription: AnyCancellable?
    private var itemErrorSubscription: AnyCancellable?

    /// Bytes the load's reader has pulled from the origin, as of the engine's
    /// latest 1 Hz telemetry; nil without a reader: server HLS, where AVPlayer
    /// fetches the origin through the engine's relay, an audio-only load,
    /// whose engine reports a constant 0 that would read as silence, or no
    /// load.
    private(set) var upstreamBytesFetched: Int64?
    /// How long that reader has waited on a full buffer in this load, from the
    /// same telemetry, for films from memory and from storage. Nil where the
    /// engine does not say, and outside Apple TV, where no film plays from
    /// memory: there the seconds ahead show a full buffer.
    private(set) var upstreamFullWaitSeconds: Double?
    /// On server HLS, the engine relay's running totals of the media bytes it
    /// received from the origin and of the time they spent arriving, each
    /// segment timed from its first byte to its last, as of the latest
    /// telemetry, with the load whose relay counted them. Nil on other routes
    /// and without a relay.
    ///
    /// Not AVPlayer's access log: it times each request on the loopback hop
    /// from when it was sent, so a segment the server answers only once its
    /// encoder has written it reads the encode as a slow link.
    private(set) var relayMediaTransfer: RelayPlanThroughput.Totals?

    /// Another reader of the load's source may be receiving beside the one
    /// `upstreamBytesFetched` counts. An embedded subtitle the engine decodes
    /// runs AetherEngine's forward subtitle prefetch, a second reader of the
    /// same file on its own connection, whose bytes the engine does not
    /// publish. Conservative: closed captions, which need no reader, and a
    /// secondary subtitle from a sidecar count too.
    var mayShareSourceLink: Bool {
        let primaryEmbedded = engine.activeSubtitleTrackIndex.map { id in
            engine.subtitleTracks.contains { $0.id == id && !$0.isExternal }
        } ?? false
        return primaryEmbedded || engine.isSecondarySubtitleActive
    }

    /// The engine reads the file again for these at the start and at each
    /// seek, whatever its reach ahead.
    var showsEmbeddedPictureSubtitle: Bool {
        engine.subtitleTracks.contains {
            ($0.id == engine.activeSubtitleTrackIndex || $0.id == engine.activeSecondarySubtitleTrackIndex)
                && !$0.isExternal && SubtitleCodecClassifier.isBitmap($0.codec)
        }
    }

    /// The native route's AVPlayer transport; nil on the software route or
    /// without a player.
    var nativeTransport: NativeTransport? {
        observedPlayer.map {
            NativeTransport(
                status: $0.timeControlStatus,
                waitingReason: $0.reasonForWaitingToPlay,
                hasItem: $0.currentItem != nil,
                loadedAheadSeconds: $0.currentItem.flatMap(Self.loadedAheadSeconds)
            )
        }
    }

    /// The end of the loaded range that holds the item's playhead, less the
    /// playhead.
    private static func loadedAheadSeconds(of item: AVPlayerItem) -> Double? {
        let time = item.currentTime()
        guard time.isNumeric else { return nil }
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            guard range.containsTime(time) || range.end == time else { continue }
            let ahead = (range.end - time).seconds
            return ahead.isFinite ? max(0, ahead) : nil
        }
        return nil
    }
    /// Watch Party resumes only through a current room command.
    var requiresExplicitTransportResume = false
    private var audioInterrupted = false
    /// An audio-session interruption (a call, Siri) stopped playback and it
    /// has not resumed: from its start until it ends with a resume, or the
    /// viewer plays.
    private(set) var isAudioSessionInterrupted = false {
        didSet { if isAudioSessionInterrupted != oldValue { publish(.transportIntentChanged) } }
    }
    private var applicationBackgrounded = false
    var isTransportInterrupted: Bool { audioInterrupted || applicationBackgrounded }
    var permitsExternalPlayback = true {
        didSet {
            configureExternalPlaybackPolicy()
            refreshExternalPlaybackState()
        }
    }
    /// The load plays a plan on the Direct gateway. Its loopback URLs reach
    /// no receiver, so the item is never handed to AirPlay; a route change
    /// replans onto the regular path instead.
    var holdsGatewayPlan = false {
        didSet {
            guard holdsGatewayPlan != oldValue else { return }
            configureExternalPlaybackPolicy()
            refreshExternalPlaybackState()
        }
    }
    private var desiredVolume: Float = 1
    private var muted = false
    private var aetherSubtitleIDByAppID: [Int64: Int] = [:]
    private var appSubtitleIDByAetherID: [Int: Int64] = [:]
    /// What each sidecar alias was registered with, so it can be registered
    /// again to fetch its file anew (see `reloadExternalSubtitleTrack`).
    private var externalSubtitleSources: [Int64: ExternalSubtitleSource] = [:]
    private var isRegisteringExternalSubtitle = false
    /// The rendition row picked before its legible option was resolved.
    /// Applied when the option appears; any later pick replaces it.
    private var pendingHLSSubtitleRenditionAppTrackID: Int64?
    /// The spec's renditions resolved to the engine ids of AVPlayer's legible
    /// options. Empty until the item publishes its legible group.
    private var hlsSubtitleRenditionEngineIDByAppID: [Int64: Int] = [:]
    /// Reads the options' playlist `NAME`s, which refine the index match.
    private var hlsSubtitleRenditionNameTask: Task<Void, Never>?
    /// The current item's playlist `NAME`s once read, so a later option
    /// publication resolves with them instead of falling back to the index.
    private var hlsSubtitleRenditionPlaylistNames: PlaylistNames?
    /// AVPlayer's automatic media selection, turned off while a stream's
    /// renditions are deselected and put back when that stream goes.
    private var automaticMediaSelectionHold = AutomaticMediaSelectionHold()
    private struct PlaylistNames {
        weak var item: AVPlayerItem?
        let names: [String?]
    }
    /// Off on a stream whose renditions are all AUTOSELECT=YES: AVPlayer may
    /// pick one by itself, so the deselect is explicit and repeated when the
    /// options are published or the item changes.
    private(set) var holdsHLSSubtitleRenditionsOff = false
    /// Listed rows chosen as the secondary subtitle play on the overlay from
    /// their inventory sidecar, registered apart from the rendition so the
    /// primary path keeps selecting the rendition for the same row.
    private var hlsRenditionSecondarySidecarIDByAppID: [Int64: Int] = [:]
    private var externalPlaybackObservation: NSKeyValueObservation?
    /// The native route's AVPlayer, observed for external playback and for
    /// ``nativeTransport``.
    private var observedPlayer: AVPlayer?
    private var externalPlaybackPolicyTask: Task<Void, Never>?
    private lazy var externalPlaybackPolicyGuard = ExternalPlaybackPolicyGuard { [weak self] player in
        self?.externalPlaybackPolicy(for: player)
    }
    /// The outgoing native player's receiver policy while Aether replaces its
    /// item. Clearing the active spec must not momentarily revoke an active
    /// AirPlay route before the successor load completes its own handoff.
    private var replacementExternalPlaybackPolicy: Bool?
    private var lastExternalPlaybackSupport = false
    private var wasOnExternalScreen = false
    /// Whether the picture is on an AirPlay receiver rather than this
    /// display; read by the macOS display-sleep rule.
    private(set) var isExternalPlaybackActive = false
    /// The same for a start in step with other screens. A TV on HDMI counts as
    /// external above, although it shows its own picture.
    private(set) var syncOutput = AetherSyncOutput()
    #if os(macOS)
    /// Holds the display and the system awake while video plays on this
    /// Mac. The native route's AVPlayer was observed playing an on-screen
    /// video with no display-sleep assertion, so the screen saver started
    /// mid-playback.
    private var displaySleepActivity: NSObjectProtocol?
    private var displaySleepReleaseTask: Task<Void, Never>?
    /// Covers an autoplay handoff: the outgoing item pauses before the
    /// successor's start-session (up to 15 s) and stream setup, and the
    /// "At end" Next Up countdown adds 10 s. A manual pause resets the idle
    /// timer and macOS's shortest idle setting is one minute, so holding this
    /// long after a pause is invisible.
    private static let displaySleepReleaseDelay: UInt64 = 60_000_000_000
    #endif

    init() throws {
        engine = try AetherEngine()
        assSubtitles = ASSSubtitleSession(engine: engine)
        assSubtitles.cueHold = cueHold
        aetherSessionClaim = AetherAudioSessionOwnership.Claim(engine: engine)
        #if os(iOS) || os(tvOS)
        engine.ownsVideoNowPlayingSession = true
        #endif
        applyBackgroundPlaybackPreference()
        observeEngine()
    }

    /// Adopts the device's background-playback choice onto the engine.
    ///
    /// The engine reads `backgroundPlaybackEnabled` when the app backgrounds,
    /// not at load time, so re-reading it at the start of every load is what
    /// makes a change taken in Settings apply to the next session even when
    /// this controller outlives the edit. Audiobooks deliberately never route
    /// through here: their engine keeps Aether's default and always plays on
    /// in the background.
    ///
    /// A receiver's stream goes on whatever the choice, and paused too:
    /// letting go of it here takes it off the TV.
    private func applyBackgroundPlaybackPreference() {
        let isForReceiver = activeSpec?.isForReceiver == true
        engine.backgroundPlaybackEnabled = isForReceiver || PlayerSettings.shared.backgroundPlaybackEnabled
        engine.retainsVideoPipelineWhenBackgrounded = isForReceiver
    }

    /// Establishes load identity synchronously, before `AetherEngine.load` can
    /// synchronously publish any state for the replacement media.
    @discardableResult
    func beginLoad(
        _ spec: AetherLoadSpec,
        shouldPlayWhenReady: Bool = true
    ) -> LoadEpoch {
        // One stream after another on the same AirPlay receiver, as for other
        // audio. Taking the receiver's permission away between them, or going
        // on without a pause, leaves AVPlayer waiting for an item for good
        // while the receiver plays on.
        if activeSpec?.isForReceiver == true, spec.isForReceiver {
            prepareForReplacement()
        }
        generation &+= 1
        transportIntentGeneration &+= 1
        transportRestoreTask?.cancel()
        transportRestoreTask = nil
        self.shouldPlayWhenReady = shouldPlayWhenReady
        let epoch = LoadEpoch(rawValue: generation)
        activeLoadEpoch = epoch
        unlandedSeekID = nil
        itemClock = AetherItemClock()
        preparedStop = nil
        hasCommittedActiveLoad = false
        receiverClockRestarts = 0
        activeSpec = spec
        applyBackgroundPlaybackPreference()
        appliedRequestHeaders = spec.options.httpHeaders
        assSubtitles.beginLoad(timelineOffset: spec.timeline.timelineOffsetSeconds)
        configureExternalPlaybackPolicy()
        refreshExternalPlaybackState()
        installDeclaredSubtitleAliases(
            spec.externalSubtitleAppTrackIDs,
            declaredTrackCount: spec.options.externalSubtitles.count
        )
        externalSubtitleSources = Self.declaredExternalSubtitleSources(spec)
        if let alias = spec.embeddedSubtitleAlias {
            aetherSubtitleIDByAppID[alias.appTrackID] = alias.streamIndex
            appSubtitleIDByAetherID[alias.streamIndex] = alias.appTrackID
        }
        for (appID, request) in spec.subtitleFontRequests {
            if let engineID = aetherSubtitleID(forAppID: appID) {
                assSubtitles.registerFontRequest(request, trackID: engineID,
                                                authorization: spec.subtitleRequestAuthorization(for: request.url))
            }
        }
        didPublishFirstFrame = false
        didPublishEnd = false
        return epoch
    }

    /// Direct play reads its source with the headers Aether holds, so a
    /// rotated access token reaches it only when pushed in (AE#792). Asked
    /// after each successful progress report, which hands over a token the app
    /// has already rotated, and on Aether's first refusal of a header set,
    /// which passes the refused set so the resolver refreshes the token first.
    /// A slow earlier answer never replaces a later one.
    func refreshRequestHeaders(afterRefusal: Bool = false) {
        guard let epoch = activeLoadEpoch, let spec = activeSpec,
              let resolve = spec.requestHeaderResolver else { return }
        requestHeaderAsks &+= 1
        let ask = requestHeaderAsks
        let rejected = afterRefusal ? appliedRequestHeaders : nil
        Task { [weak self] in
            let headers: [String: String]
            do {
                headers = try await resolve(spec.sourceURL, rejected)
            } catch {
                // A failed routine ask waits for the next progress report.
                if afterRefusal {
                    cmpLog("[CMP-AUTH] no current media headers after a refusal: \(type(of: error))")
                }
                return
            }
            guard let self, epoch == activeLoadEpoch, ask > appliedRequestHeaderAsk else { return }
            appliedRequestHeaderAsk = ask
            guard headers != appliedRequestHeaders else { return }
            appliedRequestHeaders = headers
            let outcome = engine.updateRequestHeaders(headers)
            cmpLog("[CMP-AUTH] media headers replaced \(afterRefusal ? "after a refusal" : "after rotation"): \(outcome)")
        }
    }

    /// Styles the subtitles AVPlayer draws on the current item and on every
    /// item the engine installs after it. Only a server HLS stream's own
    /// renditions are drawn there; the overlay draws the rest.
    func setHLSRenditionTextStyleRules(_ rules: [AVTextStyleRule]?) {
        hlsRenditionTextStyleRules = rules
        applyHLSRenditionTextStyle(to: engine.currentAVPlayerItem)
    }

    private func applyHLSRenditionTextStyle(to item: AVPlayerItem?) {
        guard let item, activeSpec?.options.nativeRemoteHLS == true else { return }
        item.textStyleRules = hlsRenditionTextStyleRules
    }

    func finishLoad(_ epoch: LoadEpoch) async throws {
        guard epoch == activeLoadEpoch, let spec = activeSpec else {
            throw CancellationError()
        }
        // A subtitle declared at load joins the native HLS master as one
        // whole-film rendition, and AVPlayer will not start the item until
        // that rendition has loaded. Aether answers it only once the whole
        // artifact has arrived, and the server's extract of an embedded track
        // streams until it has demuxed the whole file: tens of seconds on a
        // large remux, past the start deadline. Register those tracks after
        // mounting the media instead, on the host overlay; the cues fill in
        // while the video plays. Party playback does the same for every
        // artifact so the room barrier never waits on captions (PiP and
        // AirPlay are disabled there). The overlay does not reach PiP or
        // AirPlay, which keep the rendition for sidecar files.
        let usesSubtitleOverlay = spec.options.nativeRemoteHLS
            && (requiresExplicitTransportResume || spec.declaresEmbeddedTrackExtract)
        var options = spec.options
        if usesSubtitleOverlay { options.externalSubtitles = [] }
        #if os(iOS)
        await AetherAudioSessionOwnership.stopMixing()
        guard epoch == activeLoadEpoch else { throw CancellationError() }
        #endif
        #if os(tvOS)
        if channelDisplay.controlsDisplay { options.displayCriteriaOwner = .host }
        #endif
        do {
            try await engine.load(
                url: spec.sourceURL,
                startPosition: spec.aetherStartPosition,
                options: options,
                audioSourceStreamIndex: spec.audioSourceStreamIndex
            )
        } catch {
            guard epoch == activeLoadEpoch else { throw CancellationError() }
            let typedFailure = error is CancellationError ? nil : engine.errorInfo
            activeLoadEpoch = nil
            activeSpec = nil
            replacementExternalPlaybackPolicy = nil
            aetherSubtitleIDByAppID = [:]
            resetHLSSubtitleRenditions()
            appSubtitleIDByAetherID = [:]
            externalSubtitleSources = [:]
            configureExternalPlaybackPolicy()
            refreshExternalPlaybackState()
            publishSystemMediaChanged()
            if let typedFailure {
                throw LoadFailure(failure: typedFailure, underlying: error)
            }
            throw error
        }
        guard epoch == activeLoadEpoch else {
            throw CancellationError()
        }
        if usesSubtitleOverlay {
            isRegisteringExternalSubtitle = true
            for (ordinal, track) in spec.options.externalSubtitles.enumerated() {
                let registered = engine.addExternalSubtitleTrack(track)
                if let appID = spec.externalSubtitleAppTrackIDs[ordinal] {
                    aetherSubtitleIDByAppID[appID] = registered.id
                    appSubtitleIDByAetherID[registered.id] = appID
                    if let request = spec.subtitleFontRequests[appID] {
                        assSubtitles.registerFontRequest(request, trackID: registered.id,
                                                        authorization: spec.subtitleRequestAuthorization(for: request.url))
                    }
                }
            }
            isRegisteringExternalSubtitle = false
            publish(.inventoryChanged)
        }
        hasCommittedActiveLoad = true
        assSubtitles.finishLoad()
        replacementExternalPlaybackPolicy = nil
        configureExternalPlaybackPolicy()
        refreshExternalPlaybackState()
        publishSystemMediaChanged()
        publishFirstFrameOnceVisible(isReady: engine.hasFirstFrameReadyForDisplay)
    }

    /// The engine can have the first frame while the TV is still changing its
    /// display mode and shows nothing. The load waits for that change, so the
    /// frame counts, and the loading spinner ends, once the load is committed.
    private func publishFirstFrameOnceVisible(isReady: Bool) {
        guard isReady, hasCommittedActiveLoad, !didPublishFirstFrame else { return }
        didPublishFirstFrame = true
        publish(.firstFrame)
    }

    func play() {
        waitForBuffer()
        goesOnAfterInterruption = false
        shouldPlayWhenReady = true
        isAudioSessionInterrupted = false
        isOutputGone = false
        // `beginLoad` installs spec/epoch before `engine.load` returns, and
        // that window looks identical to a background teardown: route `.none`,
        // session not ready. Reloading here would start a second `engine.load`
        // and cancel the in-flight startup — the Siri Remote Play/Pause path
        // during the loading spinner.
        switch AetherPlayIntent.action(
            hasCommittedActiveLoad: hasCommittedActiveLoad,
            sessionRequiresRestore: sessionRequiresRestore
        ) {
        case .ignore:
            return
        case .play, .restoreThenPlay:
            break
        }

        transportIntentGeneration &+= 1
        let intentGeneration = transportIntentGeneration
        transportRestoreTask?.cancel()
        transportRestoreTask = Task { @MainActor [weak self] in
            guard let self,
                  let loadEpoch = self.activeLoadEpoch,
                  self.activeSpec != nil else { return }
            if self.hasCommittedActiveLoad, self.sessionRequiresRestore {
                self.isRestoringTransport = true
                defer { self.isRestoringTransport = false }
                do {
                    try await self.engine.reloadAtCurrentPosition()
                } catch is CancellationError {
                    return
                } catch {
                    guard intentGeneration == self.transportIntentGeneration,
                          loadEpoch == self.activeLoadEpoch else { return }
                    self.publish(
                        .transportRestoreFailed(error.localizedDescription),
                        for: loadEpoch
                    )
                    return
                }
            }
            guard !Task.isCancelled,
                  intentGeneration == self.transportIntentGeneration,
                  loadEpoch == self.activeLoadEpoch,
                  self.activeSpec != nil,
                  self.engine.videoRoute != .none else { return }
            self.engine.play()
            self.transportRestoreTask = nil
        }
    }

    /// A start that ``start(at:host:)`` times replaces any Play under way.
    func beginSyncTransport() -> UInt64 {
        shouldPlayWhenReady = true
        isAudioSessionInterrupted = false
        isOutputGone = false
        transportIntentGeneration &+= 1
        transportRestoreTask?.cancel()
        transportRestoreTask = nil
        return transportIntentGeneration
    }

    func isCurrentTransport(_ intent: UInt64) -> Bool { intent == transportIntentGeneration }

    /// Stops the picture of a screen that is meant to play. No earlier start
    /// or Play may move it again.
    func holdForSync() {
        shouldPlayWhenReady = true
        transportIntentGeneration &+= 1
        transportRestoreTask?.cancel()
        transportRestoreTask = nil
        engine.pause()
    }

    /// Plays once the call or Siri that has the sound is over.
    func goOnAfterInterruption() { goesOnAfterInterruption = isInterrupted }

    /// The session behind an active load is gone and only a reload can bring
    /// it back — the state a backgrounded app returns to once Aether has run
    /// its wedge-safe teardown.
    ///
    /// `videoRoute` is the supported surface for "which pipeline is serving",
    /// and `.none` is documented as teardown; `playbackBackend` answers the
    /// same question but hosts must not branch on it (api.md). Pairing the
    /// route with `isSessionReady`, which the README names as the flag hosts
    /// gate corrective actions on, keeps a transient reroute — where the route
    /// changes but a session still exists — from being mistaken for teardown.
    private var sessionRequiresRestore: Bool {
        engine.videoRoute == .none && !engine.isSessionReady
    }

    /// A load was committed and its session has since been torn down: only a
    /// reload brings the picture back.
    var isTransportTornDown: Bool {
        hasCommittedActiveLoad && sessionRequiresRestore
    }

    /// A committed load whose session can take a seek now.
    var hasReadyTransport: Bool {
        hasCommittedActiveLoad && !sessionRequiresRestore
    }

    /// Records a Play for the replacement load a replan is about to start,
    /// without resuming the outgoing transport at its old position.
    func playWhenReplacementLoads() {
        shouldPlayWhenReady = true
    }

    func pause() {
        shouldPlayWhenReady = false
        goesOnAfterInterruption = false
        transportIntentGeneration &+= 1
        transportRestoreTask?.cancel()
        transportRestoreTask = nil
        engine.pause()
        onPause?()
    }

    func setVolume(_ volume: Float) {
        desiredVolume = min(max(volume, 0), 1)
        engine.volume = muted ? 0 : desiredVolume
    }

    func setMuted(_ value: Bool) {
        muted = value
        engine.volume = value ? 0 : desiredVolume
    }

    var volume: Float { desiredVolume }

    var isMuted: Bool { muted }

    func setSpeed(_ rate: Double) { engine.setRate(Float(rate)) }

    /// Pauses the outgoing item while keeping Aether's native host mounted for
    /// the replacement load. The next `engine.load` then owns the teardown and
    /// can perform its native-to-native handoff without resetting the tvOS
    /// display criteria, replacing the player layer, or releasing the shared
    /// audio session in between consecutive episodes.
    func prepareForReplacement() {
        invalidateActiveLoad(preservingExternalPlaybackPolicy: true)
        engine.deactivatesAudioSessionOnStop = false
        // Aether otherwise unloads the outgoing AVPlayerItem at the start of
        // `load`, leaving the shared player layer itemless during the Next Up
        // mini-player -> full-screen transition. On tvOS that gap can strand
        // the layer black even though the successor's audio and clock advance.
        // Arm Aether's one-shot atomic item swap before pausing the old item.
        engine.prepareForItemReplacement()
        engine.pause()
        refreshExternalPlaybackState()
        publishSystemMediaChanged()
    }

    #if os(tvOS)
    let channelDisplay = ChannelDisplay()

    func configureChannelDisplay(
        rate: Bool, range: Bool, plan: PlaybackV3Plan?, version: FileVersion, dolbyVision: DolbyVisionHandling
    ) {
        if !channelDisplay.controlsDisplay, !rate || !range {
            returnPictureMode()
        }
        let expected = ExpectedVideoPresentation(version)
        let profile = plan?.source.dolbyVisionProfile ?? expected?.dolbyVisionProfile
        let format = ChannelDisplayMode.outputFormat(
            plan?.effectiveRecipe.dynamicRange ?? plan?.source.dynamicRange,
            baseOnly: dolbyVision.resolved(forDolbyVisionProfile: profile) == .baseLayerOnly,
            compatibility: plan?.source.dvBlCompatId ?? expected?.dolbyVisionCompatibilityID, profile: profile
        )
        channelDisplay.configure(
            rate: rate, range: range,
            fps: plan?.effectiveRecipe.frameRate ?? plan?.source.frameRate ?? expected?.frameRate,
            format: format
        )
    }

    /// Gives the TV its own picture mode back, before a load that asks for
    /// none. Only a stop does that. The shared audio session stays.
    func returnPictureMode() {
        guard AetherDisplayContext.holdsPictureMode else { return }
        engine.stop(resetDisplayCriteria: true, finalTeardown: false)
    }
    #endif

    var isPaused: Bool { engine.state != .playing }

    /// Another screen shows the video: an AirPlay receiver or a cabled
    /// display. False for an AirPlay speaker, which takes only the sound.
    var isOnExternalScreen: Bool { engine.currentAVPlayer?.isExternalPlaybackActive == true }

    #if os(iOS) || os(tvOS)
    /// Aether's player-scoped native-video session. It appears only after a
    /// native host has been constructed and is nil on the software route.
    var videoNowPlayingSession: MPNowPlayingSession? {
        guard engine.videoRoute == .loopback || engine.videoRoute == .remoteBypass else {
            return nil
        }
        return engine.videoNowPlayingSession
    }
    #endif

    /// The process-wide Now Playing centers are a fallback only for video
    /// routes for which Aether has no `MPNowPlayingSession`.
    var shouldUseSharedVideoNowPlayingFallback: Bool {
        #if os(macOS)
        switch engine.videoRoute {
        case .loopback, .remoteBypass, .software:
            return true
        case .none, .audio:
            return false
        }
        #else
        return engine.videoRoute == .software
        #endif
    }

    func selectAudioTrack(id: Int) { engine.selectAudioTrack(index: id) }

    func selectSubtitleTrack(id: Int64?) {
        cueHold.release(.primary)
        pendingHLSSubtitleRenditionAppTrackID = nil
        holdsHLSSubtitleRenditionsOff = false
        if let id, isHLSSubtitleRendition(appTrackID: id), hlsSubtitleRenditionEngineIDByAppID[id] == nil {
            // The legible group surfaces with the item, sometimes only after
            // readiness. Clearing here would deselect the rendition AVPlayer
            // may already show; select it once the option is published.
            pendingHLSSubtitleRenditionAppTrackID = id
            return
        }
        if let id, refetchStaleExternalSubtitleTrack(appTrackID: id, primary: true) { return }
        if let id, let aetherID = aetherSubtitleID(forAppID: id) {
            engine.selectSubtitleTrack(index: aetherID)
            // The overlay draws a sidecar; a rendition AVPlayer still shows
            // would draw under it.
            if !isHLSSubtitleRendition(appTrackID: id) { deselectHLSSubtitleRenditions() }
        } else {
            engine.clearSubtitle()
            // The engine deselects only a rendition it knows is selected, and
            // AVPlayer may have picked one itself.
            if hasHLSSubtitleRenditions {
                holdsHLSSubtitleRenditionsOff = true
                deselectHLSSubtitleRenditions()
            }
        }
    }

    /// Whether the active stream carries subtitle renditions AVPlayer draws.
    var hasHLSSubtitleRenditions: Bool {
        activeSpec?.hlsSubtitleRenditions.isEmpty == false
    }

    /// Takes down whatever legible option AVPlayer shows, unless a rendition
    /// was picked since. Only for a stream with renditions: its plan declares
    /// no sidecar, so the engine injected none whose option this could hit.
    private func deselectHLSSubtitleRenditions(on newItem: AVPlayerItem? = nil) {
        guard hasHLSSubtitleRenditions,
              let player = engine.currentAVPlayer, let item = newItem ?? player.currentItem else { return }
        automaticMediaSelectionHold.suspend(on: player)
        Task { @MainActor [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  let self, player.currentItem === item,
                  !self.isShowingAnyHLSSubtitleRendition else { return }
            item.select(nil, in: group)
        }
    }

    private var isShowingAnyHLSSubtitleRendition: Bool {
        pendingHLSSubtitleRenditionAppTrackID != nil
            || engine.activeSubtitleTrackIndex.map { hlsSubtitleRenditionEngineIDByAppID.values.contains($0) } == true
    }

    /// Whether AVPlayer shows, or is about to show, this row's rendition.
    func isShowingHLSSubtitleRendition(appTrackID: Int64) -> Bool {
        guard isHLSSubtitleRendition(appTrackID: appTrackID) else { return false }
        if pendingHLSSubtitleRenditionAppTrackID == appTrackID { return true }
        guard let active = engine.activeSubtitleTrackIndex else { return false }
        return hlsSubtitleRenditionEngineIDByAppID[appTrackID] == active
    }

    /// Registers a listed row's inventory sidecar for the secondary slot.
    func registerHLSRenditionSecondarySidecar(_ track: ExternalSubtitleTrack, appTrackID: Int64,
                                              fontRequest: URLRequest? = nil) {
        guard isHLSSubtitleRendition(appTrackID: appTrackID),
              hlsRenditionSecondarySidecarIDByAppID[appTrackID] == nil else { return }
        isRegisteringExternalSubtitle = true
        let registered = engine.addExternalSubtitleTrack(track)
        hlsRenditionSecondarySidecarIDByAppID[appTrackID] = registered.id
        appSubtitleIDByAetherID[registered.id] = appTrackID
        if let fontRequest {
            assSubtitles.registerFontRequest(fontRequest, trackID: registered.id,
                                            authorization: activeSpec?.subtitleRequestAuthorization(for: fontRequest.url))
        }
        isRegisteringExternalSubtitle = false
        publish(.inventoryChanged)
    }

    func selectSecondarySubtitleTrack(id: Int64?) {
        cueHold.release(.secondary)
        if let id, isHLSSubtitleRendition(appTrackID: id) {
            // AVPlayer renders a single legible option, the primary one. Any
            // other listed row plays on the overlay from its sidecar.
            if !isShowingHLSSubtitleRendition(appTrackID: id),
               let sidecarID = hlsRenditionSecondarySidecarIDByAppID[id] {
                engine.selectSecondarySubtitleTrack(index: sidecarID)
            } else {
                engine.clearSecondarySubtitle()
            }
            return
        }
        if let id, refetchStaleExternalSubtitleTrack(appTrackID: id, primary: false) { return }
        if let id, let aetherID = aetherSubtitleID(forAppID: id) {
            engine.selectSecondarySubtitleTrack(index: aetherID)
        } else {
            engine.clearSecondarySubtitle()
        }
    }

    func appSubtitleID(forAetherID id: Int) -> Int64 {
        if let appID = hlsSubtitleRenditionEngineIDByAppID.first(where: { $0.value == id })?.key {
            return appID
        }
        return appSubtitleIDByAetherID[id] ?? Int64(id)
    }

    /// Whether a rendition pick waits for AVPlayer to publish its option.
    /// Off still has to reach `selectSubtitleTrack` then, even though the
    /// engine already reports no subtitle, or the option would be selected
    /// when it appears.
    var hasPendingHLSSubtitleRenditionSelection: Bool {
        pendingHLSSubtitleRenditionAppTrackID != nil
    }

    /// Whether a picker row is one of the active plan's in-stream subtitle
    /// renditions: the plan's selected one, or under
    /// `hls_subtitle_renditions_all_v1` any listed row.
    func isHLSSubtitleRendition(appTrackID: Int64) -> Bool {
        activeSpec?.hlsSubtitleRenditions[appTrackID] != nil
    }

    private func resetHLSSubtitleRenditions() {
        pendingHLSSubtitleRenditionAppTrackID = nil
        hlsSubtitleRenditionEngineIDByAppID = [:]
        hlsSubtitleRenditionNameTask?.cancel()
        hlsSubtitleRenditionNameTask = nil
        hlsSubtitleRenditionPlaylistNames = nil
        holdsHLSSubtitleRenditionsOff = false
        hlsRenditionSecondarySidecarIDByAppID = [:]
        automaticMediaSelectionHold.release()
    }

    /// Turns a player's automatic media selection off and later puts back the
    /// value it had. Aether keeps its native player across consecutive loads,
    /// so without the release a later stream, renditions or not, would start
    /// with automatic selection still off.
    @MainActor
    struct AutomaticMediaSelectionHold {
        private weak var player: AVPlayer?
        private var wasOn = true

        mutating func suspend(on player: AVPlayer) {
            if self.player !== player {
                release()
                self.player = player
                wasOn = player.appliesMediaSelectionCriteriaAutomatically
            }
            player.appliesMediaSelectionCriteriaAutomatically = false
        }

        mutating func release() {
            player?.appliesMediaSelectionCriteriaAutomatically = wasOn
            player = nil
        }
    }

    /// A replacement item starts on AVPlayer's own selection again. Called as
    /// the engine publishes the item, before it is the player's current one.
    private func reassertHLSSubtitleRenditionsOff(on item: AVPlayerItem?) {
        guard let item, holdsHLSSubtitleRenditionsOff else { return }
        deselectHLSSubtitleRenditions(on: item)
    }

    /// Maps the spec's renditions onto the stream's legible options as the
    /// engine publishes them. The 1-based group index answers at once; the
    /// options' playlist `NAME`s, read from the item, then confirm or correct
    /// it, because AVFoundation does not promise to keep playlist order.
    private func resolveHLSSubtitleRenditions(in tracks: [TrackInfo]) {
        guard let spec = activeSpec, !spec.hlsSubtitleRenditions.isEmpty else { return }
        let published = Self.legibleOptionTrackIDs(in: tracks)
        guard !published.isEmpty else { return }
        let item = engine.currentAVPlayer?.currentItem
        // Names already read for this item keep answering: an index-only pass
        // would move a row the names placed elsewhere.
        let knownNames = hlsSubtitleRenditionPlaylistNames.flatMap { $0.item != nil && $0.item === item ? $0.names : nil }
        adoptHLSSubtitleRenditionEngineIDs(Self.hlsSubtitleRenditionEngineIDs(
            slots: spec.hlsSubtitleRenditions, playlistNames: knownNames, legibleOptionTrackIDs: published))
        guard knownNames == nil, let item else { return }
        hlsSubtitleRenditionNameTask?.cancel()
        let epoch = activeLoadEpoch
        hlsSubtitleRenditionNameTask = Task { @MainActor [weak self] in
            guard let names = await Self.legiblePlaylistNames(of: item),
                  let self, !Task.isCancelled, epoch == self.activeLoadEpoch,
                  self.engine.currentAVPlayer?.currentItem === item,
                  let spec = self.activeSpec else { return }
            self.hlsSubtitleRenditionPlaylistNames = PlaylistNames(item: item, names: names)
            self.adoptHLSSubtitleRenditionEngineIDs(Self.hlsSubtitleRenditionEngineIDs(
                slots: spec.hlsSubtitleRenditions, playlistNames: names, legibleOptionTrackIDs: published))
        }
    }

    /// Installs a resolution, keeps a showing rendition on its row when the
    /// names moved it to another option, and applies a pick that waited.
    private func adoptHLSSubtitleRenditionEngineIDs(_ resolved: [Int64: Int]) {
        guard resolved != hlsSubtitleRenditionEngineIDByAppID else {
            applyPendingHLSSubtitleRenditionSelection()
            return
        }
        let showing = engine.activeSubtitleTrackIndex.flatMap { active in
            hlsSubtitleRenditionEngineIDByAppID.first { $0.value == active }?.key
        }
        hlsSubtitleRenditionEngineIDByAppID = resolved
        if pendingHLSSubtitleRenditionAppTrackID == nil, let showing, let engineID = resolved[showing],
           engineID != engine.activeSubtitleTrackIndex {
            engine.selectSubtitleTrack(index: engineID)
        }
        applyPendingHLSSubtitleRenditionSelection()
        if holdsHLSSubtitleRenditionsOff { deselectHLSSubtitleRenditions() }
        publish(.inventoryChanged)
    }

    /// Applies a rendition pick that arrived before its legible option.
    private func applyPendingHLSSubtitleRenditionSelection() {
        guard let appID = pendingHLSSubtitleRenditionAppTrackID,
              let engineID = hlsSubtitleRenditionEngineIDByAppID[appID] else { return }
        pendingHLSSubtitleRenditionAppTrackID = nil
        engine.selectSubtitleTrack(index: engineID)
    }

    /// The engine ids of the stream's legible options, in group order: the
    /// remote-HLS bypass publishes each option as a natively rendered,
    /// non-external track numbered by its place in the group. Sidecars the
    /// engine injects are external.
    nonisolated static func legibleOptionTrackIDs(in tracks: [TrackInfo]) -> [Int] {
        tracks.filter { $0.isNativelyRenderedSubtitle && !$0.isExternal }.map(\.id).sorted()
    }

    /// Which legible option each rendition row selects. A row matches the
    /// option whose playlist `NAME` it carries, else the option at its group
    /// index. `playlistNames` is in group order, nil when the item exposes
    /// none; a list whose length differs from the published options cannot be
    /// lined up with them and is ignored. Every NAME match is placed before
    /// any index fallback, and the fallback never takes an option named for
    /// a row. A row matching no option, or one another row already took, stays
    /// unresolved rather than selecting the wrong track.
    nonisolated static func hlsSubtitleRenditionEngineIDs(
        slots: [Int64: HLSSubtitleRenditionSlot],
        playlistNames: [String?]?,
        legibleOptionTrackIDs: [Int]
    ) -> [Int64: Int] {
        let names = playlistNames?.count == legibleOptionTrackIDs.count ? playlistNames : nil
        var resolved: [Int64: Int] = [:]
        var taken = Set<Int>()
        var unmatched: [(appID: Int64, slot: HLSSubtitleRenditionSlot)] = []
        for (appID, slot) in slots.sorted(by: { $0.value.index < $1.value.index }) {
            if let ordinal = names?.firstIndex(where: { $0 == slot.name }), taken.insert(ordinal).inserted {
                resolved[appID] = legibleOptionTrackIDs[ordinal]
            } else {
                unmatched.append((appID, slot))
            }
        }
        let slotNames = Set(slots.values.map(\.name))
        for (appID, slot) in unmatched {
            let ordinal = slot.index - 1
            guard legibleOptionTrackIDs.indices.contains(ordinal),
                  names?[ordinal].map(slotNames.contains) != true,
                  taken.insert(ordinal).inserted else { continue }
            resolved[appID] = legibleOptionTrackIDs[ordinal]
        }
        return resolved
    }

    /// The playlist `NAME` of each legible option, in group order.
    /// `displayName` is AVFoundation's localized language name, so two English
    /// renditions read the same there; the verbatim attribute survives only
    /// in the option's metadata under `m3u8/NAME`.
    private static func legiblePlaylistNames(of item: AVPlayerItem) async -> [String?]? {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return nil }
        let identifier = AVMetadataIdentifier(rawValue: "m3u8/NAME")
        var names: [String?] = []
        for option in group.options {
            var name: String?
            for metadata in option.commonMetadata where metadata.identifier == identifier {
                name = try? await metadata.load(.stringValue)
            }
            names.append(name)
        }
        return names
    }

    func subtitleUsesMovieTimeline(appTrackID: Int64?, slot: SubtitleSlot) -> Bool {
        let engineID: Int?
        if let appTrackID {
            // A listed rendition row plays in the secondary slot from its
            // sidecar, not from the rendition its primary id resolves to.
            let secondarySidecar = slot == .secondary ? hlsRenditionSecondarySidecarIDByAppID[appTrackID] : nil
            engineID = secondarySidecar ?? aetherSubtitleID(forAppID: appTrackID)
        } else {
            // Only the primary slot has an engine-published active identity.
            engineID = slot == .primary ? engine.activeSubtitleTrackIndex : nil
        }
        return engine.subtitleTracks.contains { $0.id == engineID && $0.isExternal }
    }

    func containsSubtitle(appTrackID: Int64) -> Bool {
        // The rendition belongs to the mounted stream even before AVPlayer
        // publishes it. Reporting it absent would make the view model mount
        // the inventory sidecar for the same track: the whole-file extraction
        // the rendition exists to avoid.
        aetherSubtitleIDByAppID[appTrackID] != nil || isHLSSubtitleRendition(appTrackID: appTrackID)
    }

    func containsEmbeddedSubtitleTrack(streamIndex: Int, codec: String) -> Bool {
        engine.subtitleTracks.contains(where: {
            !$0.isExternal && $0.id == streamIndex
                && ApplePlaybackV3Capabilities.normalizedSubtitleCodec($0.codec)
                    == ApplePlaybackV3Capabilities.normalizedSubtitleCodec(codec)
        })
    }

    /// Bind a picker row to a stream already in the current demuxer. Validate
    /// the actual inventory before replacing a possible extracted-file alias.
    @discardableResult
    func registerEmbeddedSubtitleTrack(streamIndex: Int, codec: String, appTrackID: Int64,
                                       fontRequest: URLRequest? = nil) -> Bool {
        guard containsEmbeddedSubtitleTrack(streamIndex: streamIndex, codec: codec) else { return false }
        if let previous = aetherSubtitleIDByAppID[appTrackID], previous != streamIndex {
            appSubtitleIDByAetherID.removeValue(forKey: previous)
        }
        if let previousAppID = appSubtitleIDByAetherID[streamIndex], previousAppID != appTrackID {
            aetherSubtitleIDByAppID.removeValue(forKey: previousAppID)
        }
        aetherSubtitleIDByAppID[appTrackID] = streamIndex
        appSubtitleIDByAetherID[streamIndex] = appTrackID
        externalSubtitleSources[appTrackID] = nil
        if let fontRequest {
            assSubtitles.registerFontRequest(fontRequest, trackID: streamIndex,
                                            authorization: activeSpec?.subtitleRequestAuthorization(for: fontRequest.url))
        }
        return true
    }

    @discardableResult
    func addExternalSubtitleTrack(_ track: ExternalSubtitleTrack, appTrackID: Int64, fontRequest: URLRequest? = nil) -> Int64 {
        if let engineID = aetherSubtitleIDByAppID[appTrackID] {
            if let fontRequest {
                assSubtitles.registerFontRequest(fontRequest, trackID: engineID,
                                                authorization: activeSpec?.subtitleRequestAuthorization(for: fontRequest.url))
            }
            return appTrackID
        }
        // Aether publishes its inventory synchronously before returning the
        // new id. Publish to Silo only after the alias and fonts are ready;
        // otherwise inventory reconciliation can try to register it again.
        isRegisteringExternalSubtitle = true
        let registered = engine.addExternalSubtitleTrack(track)
        aetherSubtitleIDByAppID[appTrackID] = registered.id
        appSubtitleIDByAetherID[registered.id] = appTrackID
        externalSubtitleSources[appTrackID] = ExternalSubtitleSource(track: track, fontRequest: fontRequest)
        if let fontRequest {
            assSubtitles.registerFontRequest(fontRequest, trackID: registered.id,
                                            authorization: activeSpec?.subtitleRequestAuthorization(for: fontRequest.url))
        }
        isRegisteringExternalSubtitle = false
        publish(.inventoryChanged)
        return appTrackID
    }

    /// Registers the sidecar behind `appTrackID` again under a new Aether id
    /// and moves the given selections to it, so Aether fetches the file
    /// again. Selecting the old id again is not enough: a track declared at
    /// load is backfilled from the copy Aether already decoded. The app id
    /// stays the same, so the picker does not change. Returns false when the
    /// id names no registered sidecar, or when an unselected track cannot be
    /// registered again without risking an automatic selection; that track
    /// is registered again when it is next selected.
    @discardableResult
    func reloadExternalSubtitleTrack(appTrackID: Int64, primary: Bool, secondary: Bool) -> Bool {
        guard aetherSubtitleIDByAppID[appTrackID] != nil, externalSubtitleSources[appTrackID] != nil else { return false }
        // Registering a track runs Aether's preferred-language selection when
        // nothing is selected; an unselected reload must not turn subtitles on.
        if !primary, !secondary, activeSpec?.options.preferredSubtitleLanguages.isEmpty == false {
            externalSubtitleSources[appTrackID]?.isStale = true
            return false
        }
        replaceExternalSubtitleTrack(appTrackID: appTrackID, primary: primary, secondary: secondary, holdingCues: true)
        return true
    }

    /// Selecting a stale sidecar registers it again first, so Aether fetches
    /// its current timing. Any automatic selection the registration makes is
    /// replaced by this one at once. Returns false when the track is not stale.
    private func refetchStaleExternalSubtitleTrack(appTrackID: Int64, primary: Bool) -> Bool {
        guard externalSubtitleSources[appTrackID]?.isStale == true,
              aetherSubtitleIDByAppID[appTrackID] != nil else { return false }
        // The cues on screen belong to another track, so nothing is held.
        replaceExternalSubtitleTrack(appTrackID: appTrackID, primary: primary, secondary: !primary, holdingCues: false)
        return true
    }

    private func replaceExternalSubtitleTrack(appTrackID: Int64, primary: Bool, secondary: Bool, holdingCues: Bool) {
        guard let previousID = aetherSubtitleIDByAppID[appTrackID],
              let source = externalSubtitleSources[appTrackID] else { return }
        externalSubtitleSources[appTrackID]?.isStale = false
        let wasLoadingPrimary = engine.isLoadingSubtitles
        let wasLoadingSecondary = engine.isLoadingSecondarySubtitles
        isRegisteringExternalSubtitle = true
        let registered = engine.addExternalSubtitleTrack(source.track)
        aetherSubtitleIDByAppID[appTrackID] = registered.id
        appSubtitleIDByAetherID.removeValue(forKey: previousID)
        appSubtitleIDByAetherID[registered.id] = appTrackID
        if let fontRequest = source.fontRequest {
            assSubtitles.registerFontRequest(fontRequest, trackID: registered.id,
                                            authorization: activeSpec?.subtitleRequestAuthorization(for: fontRequest.url))
        }
        isRegisteringExternalSubtitle = false
        // A showing track keeps its cues on screen until the refetched ones
        // are decoded, instead of going blank while they load.
        if holdingCues, primary { cueHold.begin(.primary, trackID: registered.id, alreadyLoading: wasLoadingPrimary) }
        if holdingCues, secondary { cueHold.begin(.secondary, alreadyLoading: wasLoadingSecondary) }
        // Select the new id before dropping the old one: removing a selected
        // track clears that selection.
        if primary { engine.selectSubtitleTrack(index: registered.id) }
        if secondary { engine.selectSecondarySubtitleTrack(index: registered.id) }
        engine.removeExternalSubtitleTrack(id: previousID)
        publish(.inventoryChanged)
    }

    private static func declaredExternalSubtitleSources(_ spec: AetherLoadSpec) -> [Int64: ExternalSubtitleSource] {
        guard spec.externalSubtitleAppTrackIDs.count == spec.options.externalSubtitles.count else { return [:] }
        var sources: [Int64: ExternalSubtitleSource] = [:]
        for (appID, track) in zip(spec.externalSubtitleAppTrackIDs, spec.options.externalSubtitles) {
            guard let appID else { continue }
            sources[appID] = ExternalSubtitleSource(track: track, fontRequest: spec.subtitleFontRequests[appID])
        }
        return sources
    }

    private var preconnectedAt: ContinuousClock.Instant?

    /// Opens the stream's connections while the server still plans the start.
    /// A pinned local route has its own origin and trust, and is close enough
    /// not to need this.
    func preconnect() {
        guard LocalRoute.active == nil,
              preconnectedAt.map({ ContinuousClock.now - $0 > .seconds(10) }) ?? true,
              let server = ServerRegistry.shared.activeServer.flatMap({ URL(string: $0.url) }) else { return }
        preconnectedAt = .now
        AetherEngine.preconnect(to: server.appending(path: ConnectionMonitor.healthPath))
    }

    /// Starts the TV's mode switch for `version` before its plan and source
    /// are open, so the switch runs beside them instead of after them. The
    /// load that follows takes the switch over, and corrects it if the source
    /// turns out different; `stop()` puts the display back if none follows.
    func prepareDisplay(for version: FileVersion, dolbyVisionHandling: DolbyVisionHandling, hdrEnabled: Bool) {
        #if os(tvOS)
        guard hdrEnabled, AetherDisplayContext.matchContentEnabled,
              let expected = ExpectedVideoPresentation(version) else { return }
        engine.prepareDisplay(for: expected, options: LoadOptions(dolbyVisionHandling: dolbyVisionHandling))
        #endif
    }

    /// `tolerance` lets a skip land on a nearby picture that needs no decode
    /// run-up; 0 lands on the exact position.
    func seek(toSourceTime sourceSeconds: Double, tolerance: Double = 0) async -> SeekResult {
        guard let timeline = activeSpec?.timeline else {
            return .requiresReplan(sourceSeconds: max(0, sourceSeconds))
        }
        switch timeline.seekDisposition(forSourceTime: sourceSeconds) {
        case .local(let playerSeconds):
            let seekGeneration = generation
            waitForBuffer()
            await engine.seek(to: playerSeconds, tolerance: tolerance)
            guard seekGeneration == generation else {
                return .requiresReplan(sourceSeconds: max(0, sourceSeconds))
            }
            return .completed(sourceSeconds: timeline.sourcePosition(
                forPlayerTime: engine.clock.currentTime
            ))
        case .replan(let sourceSeconds):
            return .requiresReplan(sourceSeconds: sourceSeconds)
        }
    }

    func stop() {
        #if os(tvOS)
        channelDisplay.clear()
        #endif
        invalidateActiveLoad()
        shouldPlayWhenReady = false
        // Leaving video is the app's last use of the shared `AVAudioSession` unless an
        // audiobook is live. Aether never releases the session unless the host opts in
        // per teardown (#215, README "Who owns the audio session"), and a session left
        // active keeps whatever Silo interrupted — another app's music, a podcast —
        // paused or ducked for the rest of the process's life. Opting in here releases
        // it with `.notifyOthersOnDeactivation` so that audio resumes, and also closes
        // the E-AC-3/Atmos passthrough render ring the flag exists for. Gated on no
        // *other* Aether engine actually holding audio, not on engine existence: the
        // audiobook engine can outlive its playback.
        engine.deactivatesAudioSessionOnStop = AetherAudioSessionOwnership
            .canReleaseSharedSession(excluding: aetherSessionClaim)
        engine.stop(finalTeardown: true)
        refreshExternalPlaybackState()
        publishSystemMediaChanged()
    }

    private func invalidateActiveLoad(preservingExternalPlaybackPolicy: Bool = false) {
        cueHold.releaseAll()
        assSubtitles.stop()
        replacementExternalPlaybackPolicy = preservingExternalPlaybackPolicy
            ? observedPlayer?.allowsExternalPlayback
            : nil
        generation &+= 1
        transportIntentGeneration &+= 1
        transportRestoreTask?.cancel()
        transportRestoreTask = nil
        activeLoadEpoch = nil
        unlandedSeekID = nil
        itemClock = AetherItemClock()
        preparedStop = nil
        hasCommittedActiveLoad = false
        activeSpec = nil
        configureExternalPlaybackPolicy()
        aetherSubtitleIDByAppID = [:]
        resetHLSSubtitleRenditions()
        appSubtitleIDByAetherID = [:]
        externalSubtitleSources = [:]
        didPublishFirstFrame = false
        didPublishEnd = false
    }

    /// Seeds the alias map for the tracks Aether registers itself during
    /// `load`, whose ids are only knowable by position: Aether numbers
    /// `options.externalSubtitles` sequentially from
    /// `externalSubtitleTrackIDBase`.
    ///
    /// The positional read is sound only while the alias array is parallel to
    /// the declared array, so a mismatch installs nothing rather than a shifted
    /// map: an alias bound to the wrong Aether id silently renders a different
    /// language than the one the UI reports as selected, whereas an absent
    /// alias just means the id is re-established at registration time.
    private func installDeclaredSubtitleAliases(
        _ appIDs: [Int64?],
        declaredTrackCount: Int
    ) {
        aetherSubtitleIDByAppID = [:]
        resetHLSSubtitleRenditions()
        appSubtitleIDByAetherID = [:]
        guard appIDs.count == declaredTrackCount else {
            assertionFailure(
                "declared subtitle aliases (\(appIDs.count)) must be parallel to "
                    + "options.externalSubtitles (\(declaredTrackCount))"
            )
            return
        }
        for (ordinal, appID) in appIDs.enumerated() {
            guard let appID else { continue }
            let aetherID = AetherEngine.externalSubtitleTrackIDBase + ordinal
            aetherSubtitleIDByAppID[appID] = aetherID
            appSubtitleIDByAetherID[aetherID] = appID
        }
    }

    /// The inverse of `appSubtitleID(forAetherID:)`. Internal so the boundary
    /// tests can assert the translation round-trips.
    func aetherSubtitleID(forAppID id: Int64) -> Int? {
        if let translated = aetherSubtitleIDByAppID[id] {
            return translated
        }
        if isHLSSubtitleRendition(appTrackID: id) {
            return hlsSubtitleRenditionEngineIDByAppID[id]
        }
        // A Silo sidecar id is not an Aether id. Passing an unaliased value
        // through reaches Aether as an unknown external id and is silently
        // ignored, leaving the previously selected subtitle on screen.
        guard !SubtitleTrackIdSpace.isSidecar(id) else { return nil }
        return Int(exactly: id)
    }

    /// Whether this device's display must stay awake. Loading and seeking
    /// count while the user still intends to play, so an episode boundary or a
    /// scrub does not open a gap for the screen saver. Paused does not count
    /// even with that intent set: the engine can pause without the controller
    /// hearing about it, and a paused video must let the display sleep.
    nonisolated static func shouldPreventDisplaySleep(
        state: PlaybackState,
        route: VideoRoute,
        playWhenReady: Bool,
        audioOnly: Bool,
        externalPlaybackActive: Bool
    ) -> Bool {
        // The picture is on the AirPlay receiver, not on this display.
        guard !externalPlaybackActive else { return false }
        switch state {
        case .playing:
            switch route {
            case .loopback, .remoteBypass, .software:
                return true
            case .none, .audio:
                return false
            }
        case .loading, .seeking:
            // The route is not settled while a load is in flight, so the
            // load's own declaration rules out audio-only media.
            return playWhenReady && !audioOnly && route != .audio
        case .idle, .paused, .ended, .error:
            return false
        }
    }

    #if os(macOS)
    private func refreshDisplaySleepPrevention() {
        let prevented = Self.shouldPreventDisplaySleep(
            state: engine.state,
            route: engine.videoRoute,
            playWhenReady: shouldPlayWhenReady,
            audioOnly: activeSpec?.options.audioOnly == true,
            externalPlaybackActive: isExternalPlaybackActive
        )
        if prevented {
            displaySleepReleaseTask?.cancel()
            displaySleepReleaseTask = nil
            guard displaySleepActivity == nil else { return }
            displaySleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "Silo video playback"
            )
        } else if displaySleepActivity != nil, displaySleepReleaseTask == nil {
            // The engine stays paused or idle between episodes until the
            // successor starts loading. Releasing at once would let the
            // screen saver start in that gap after an episode watched
            // without input.
            displaySleepReleaseTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.displaySleepReleaseDelay)
                guard !Task.isCancelled, let self else { return }
                releaseDisplaySleepPrevention()
            }
        }
    }

    /// Ends the activity without the release delay. For closing the player:
    /// `stop()` alone keeps the delay because a failed load can stop the
    /// engine and then replan onto another route.
    func releaseDisplaySleepPrevention() {
        displaySleepReleaseTask?.cancel()
        displaySleepReleaseTask = nil
        if let activity = displaySleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            displaySleepActivity = nil
        }
    }
    #endif

    private func observeEngine() {
        engine.$state
            .sink { [weak self] state in
                guard let self else { return }
                publish(.state(state))
                if state == .ended, !didPublishEnd {
                    didPublishEnd = true
                    publish(.ended)
                }
            }
            .store(in: &subscriptions)

        engine.$playbackPhase
            .sink { [weak self] phase in self?.publish(.phase(phase)) }
            .store(in: &subscriptions)

        engine.seekEvents
            .sink { [weak self] event in
                guard let self else { return }
                switch event.outcome {
                case .began:
                    unlandedSeekID = event.id
                case .landed:
                    if unlandedSeekID == event.id { unlandedSeekID = nil }
                case .stalled:
                    // It can still land later under its id.
                    stalledSeekID = event.id
                case .superseded, .rejected:
                    // A superseding seek has already replaced it with `.began`.
                    break
                }
            }
            .store(in: &subscriptions)

        engine.clock.$currentTime
            .sink { [weak self] time in self?.clockTicked(time) }
            .store(in: &subscriptions)

        engine.$duration
            .sink { [weak self] duration in self?.publish(.duration(duration)) }
            .store(in: &subscriptions)

        engine.$isBuffering
            .sink { [weak self] buffering in self?.publish(.buffering(buffering)) }
            .store(in: &subscriptions)

        engine.$isLoadingSubtitles
            .removeDuplicates()
            .sink { [weak self] loading in
                self?.cueHold.loadingChanged(loading, for: .primary)
                self?.publish(.subtitleLoading(loading))
            }
            .store(in: &subscriptions)

        engine.$isLoadingSecondarySubtitles
            .removeDuplicates()
            .sink { [weak self] loading in self?.cueHold.loadingChanged(loading, for: .secondary) }
            .store(in: &subscriptions)

        engine.$hasFirstFrameReadyForDisplay
            .sink { [weak self] ready in
                self?.publishFirstFrameOnceVisible(isReady: ready)
            }
            .store(in: &subscriptions)

        engine.$errorInfo
            .compactMap { $0 }
            .sink { [weak self] error in self?.publish(.failure(error)) }
            .store(in: &subscriptions)

        engine.sourceAuthorizationRefused
            .sink { [weak self] _ in self?.refreshRequestHeaders(afterRefusal: true) }
            .store(in: &subscriptions)

        Publishers.Merge3(
            engine.$audioTracks.map { _ in () },
            engine.$subtitleTracks.map { _ in () },
            engine.$mediaChapters.map { _ in () }
        )
        .sink { [weak self] in
            guard let self, !isRegisteringExternalSubtitle else { return }
            publish(.inventoryChanged)
        }
        .store(in: &subscriptions)

        // `@Published` emits before the property changes, so the pending pick
        // resolves against the emitted list rather than `engine.subtitleTracks`.
        engine.$subtitleTracks
            .sink { [weak self] tracks in self?.resolveHLSSubtitleRenditions(in: tracks) }
            .store(in: &subscriptions)

        engine.$currentAVPlayerItem
            .sink { [weak self] item in self?.reassertHLSSubtitleRenditionsOff(on: item) }
            .store(in: &subscriptions)

        // The audio pipeline the engine built, once it settles: TrueHD Atmos
        // rendered for its heights reads "… Atmos → APAC 7.1.4", the channel
        // bridge names its codec. Essential tier, like the decision line.
        // Deduplicated per load, so the next item on the same pipeline still
        // gets its line.
        engine.$activeAudioDecoder.combineLatest(engine.$audioDelivery)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] decoder, delivery in
                guard let self, delivery != .none else { return }
                let logged = LoggedAudioPipeline(epoch: activeLoadEpoch, decoder: decoder, delivery: delivery)
                guard logged != lastLoggedAudioPipeline else { return }
                lastLoggedAudioPipeline = logged
                cmpLog("[CMP-AUDIO] pipeline=\"\(decoder ?? "none")\" delivery=\(delivery.rawValue)")
            }
            .store(in: &subscriptions)

        // `@Published` sends before the engine stores the value, so the
        // reader's total is taken from what it sends.
        engine.diagnostics.$liveTelemetry
            .sink { [weak self] telemetry in
                guard let self else { return }
                let serverHLS = activeSpec?.options.nativeRemoteHLS == true
                let hasReader = !serverHLS && activeSpec?.options.audioOnly != true
                upstreamBytesFetched = hasReader ? telemetry?.demuxerBytesFetched : nil
                #if os(tvOS)
                upstreamFullWaitSeconds = hasReader ? telemetry?.bufferFullWaitSeconds : nil
                #endif
                if serverHLS, let load = activeLoadEpoch, let bytes = telemetry?.relayMediaReceivedBytes,
                   let receivingMs = telemetry?.relayMediaReceivingMs {
                    relayMediaTransfer = .init(
                        load: load.rawValue,
                        bytes: bytes,
                        receivingMs: receivingMs,
                        segmentBytes: telemetry?.relayMediaSegmentBytes ?? 0,
                        segmentReceivingMs: telemetry?.relayMediaSegmentReceivingMs ?? 0,
                        segmentCount: telemetry?.relayMediaSegmentCount ?? 0
                    )
                } else {
                    relayMediaTransfer = nil
                }
                publish(.telemetryChanged)
            }
            .store(in: &subscriptions)

        engine.systemCaptionRequest
            .sink { [weak self] request in
                guard let self, let epoch = activeLoadEpoch else { return }
                onSystemCaptionRequest?(epoch, request)
            }
            .store(in: &subscriptions)

        engine.$currentAVPlayer
            .sink { [weak self] player in
                guard let self else { return }
                bindExternalPlayback(to: player)
                bindNativeTransport(to: player)
                publishSystemMediaChanged()
            }
            .store(in: &subscriptions)

        // An Aether native host can keep the same AVPlayer while replacing
        // its item. Reassert the host policy and session binding at that seam.
        engine.$currentAVPlayerItem
            .sink { [weak self] item in
                guard let self else { return }
                bindItemStalls(to: item)
                applyHLSRenditionTextStyle(to: item)
                configureExternalPlaybackPolicy()
                refreshExternalPlaybackState()
                publishSystemMediaChanged()
            }
            .store(in: &subscriptions)

        engine.$videoRoute
            .sink { [weak self] _ in
                guard let self else { return }
                configureExternalPlaybackPolicy()
                refreshExternalPlaybackState()
                publishSystemMediaChanged()
            }
            .store(in: &subscriptions)

        // `@Published` emits before the property settles, so forward the emitted
        // state directly rather than reading `engine.dynamicRangeState` here.
        engine.$dynamicRangeState
            .removeDuplicates()
            .sink { [weak self] state in
                self?.publish(.dynamicRangeState(state))
            }
            .store(in: &subscriptions)

        #if os(macOS)
        // `@Published` emits before the property changes; hop once so the
        // refresh reads the settled state and route.
        engine.$state.combineLatest(engine.$videoRoute)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDisplaySleepPrevention() }
            .store(in: &subscriptions)
        #endif

        #if os(iOS)
        // A display can come and go while the sound stays where it is.
        NotificationCenter.default.publisher(for: UIScreen.didConnectNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIScreen.didDisconnectNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.externalPlaybackPolicyGuard.apply()
                self?.refreshExternalPlaybackState()
            }
            .store(in: &subscriptions)
        #endif

        #if os(iOS) || os(tvOS)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { [weak self] notification in
                // It does not arrive on the main thread.
                Task { @MainActor in
                    self?.externalPlaybackPolicyGuard.apply()
                    self?.refreshExternalPlaybackState()
                }
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
                let gone = previous?.outputs.map(\.portType)
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                      gone.map(AetherSyncOutput.pauses(withoutPorts:)) ?? true else { return }
                Task { @MainActor in
                    self?.isOutputGone = true
                    self?.onSoundLost?(true)
                }
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] notification in
                guard let self else { return }
                let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                isInterrupted = raw == AVAudioSession.InterruptionType.began.rawValue
                if isInterrupted {
                    isAudioSessionInterrupted = true
                    onSoundLost?(false)
                } else if let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                          AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    // The engine resumes; without that the viewer plays again.
                    isAudioSessionInterrupted = false
                    if goesOnAfterInterruption { play() }
                }
                if !isInterrupted { goesOnAfterInterruption = false }
                guard requiresExplicitTransportResume else { return }
                let wasInterrupted = isTransportInterrupted
                audioInterrupted = raw == AVAudioSession.InterruptionType.began.rawValue
                // Aether handles this notification asynchronously. Clearing
                // its play intent here also disarms its automatic resume.
                pause()
                publish(.telemetryChanged)
                if wasInterrupted != isTransportInterrupted {
                    onTransportAvailabilityChanged?(!isTransportInterrupted)
                }
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.setApplicationBackgrounded(true) }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.setApplicationBackgrounded(false) }
            .store(in: &subscriptions)
        #endif
    }

    private func setApplicationBackgrounded(_ value: Bool) {
        guard requiresExplicitTransportResume else { return }
        let wasInterrupted = isTransportInterrupted
        applicationBackgrounded = value
        if value { pause() }
        publish(.telemetryChanged)
        if wasInterrupted != isTransportInterrupted {
            onTransportAvailabilityChanged?(!isTransportInterrupted)
        }
    }

    private func bindExternalPlayback(to player: AVPlayer?) {
        externalPlaybackPolicyTask?.cancel()
        externalPlaybackPolicyTask = nil
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        observedPlayer = player
        externalPlaybackPolicyGuard.bind(to: player)
        configureExternalPlaybackPolicy()

        guard let player else {
            refreshExternalPlaybackState()
            return
        }
        externalPlaybackObservation = player.observe(
            \.isExternalPlaybackActive,
            options: [.initial, .new]
        ) { [weak self, weak player] _, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player,
                      self.observedPlayer === player,
                      self.engine.currentAVPlayer === player else { return }
                self.refreshExternalPlaybackState()
            }
        }
    }

    /// Follows the native AVPlayer's transport for the buffering controller.
    private func bindNativeTransport(to player: AVPlayer?) {
        transportObservations.forEach { $0.invalidate() }
        transportObservations = []
        defer {
            watchReceiverClock()
            publish(.nativeTransportChanged)
        }
        guard let player else { return }
        let changed: (AVPlayer) -> Void = { [weak self] player in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.observedPlayer === player else { return }
                self.watchReceiverClock()
                self.publish(.nativeTransportChanged)
            }
        }
        transportObservations = [
            player.observe(\.timeControlStatus, options: [.new]) { player, _ in changed(player) },
            player.observe(\.reasonForWaitingToPlay, options: [.new]) { player, _ in changed(player) },
            player.observe(\.currentItem, options: [.new]) { player, _ in changed(player) },
        ]
    }

    /// AVPlayer can wait for good while a receiver plays: after AirPlay drops
    /// and comes back as an item starts, which iOS does to a TV that was not
    /// chosen as one for films, and after a TV is chosen in the player. The
    /// clock then stands still here, and with it the position, the controls
    /// and the lock screen. Play it again: the receiver keeps its item and
    /// its place.
    private func watchReceiverClock() {
        guard observedPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              activeSpec?.isForReceiver == true else {
            receiverClockTask?.cancel()
            receiverClockTask = nil
            return
        }
        guard receiverClockTask == nil else { return }
        receiverClockTask = Task { @MainActor [weak self] in
            var stoodFor = 0
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                stoodFor = self.receiverClockStandsStill ? stoodFor + 1 : 0
                guard stoodFor >= 3, self.receiverClockRestarts < 3 else { continue }
                stoodFor = 0
                self.receiverClockRestarts += 1
                Self.logger.info("The receiver plays and the clock here stands still: playing again (\(self.receiverClockRestarts, privacy: .public))")
                self.engine.pause()
                self.engine.play()
            }
        }
    }

    private var receiverClockStandsStill: Bool {
        guard hasCommittedActiveLoad, shouldPlayWhenReady, !isInterrupted, isOnExternalScreen,
              let player = observedPlayer, player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              let item = player.currentItem else { return false }
        // Not while the receiver itself runs out of media.
        return item.status == .readyToPlay && item.isPlaybackLikelyToKeepUp
    }

    /// A load brings its timeline before the engine lets go of the outgoing
    /// stream. That one's last ticks say nothing about a place on the new one.
    /// Internal for tests.
    func clockTicked(_ time: Double) {
        syncClockTicked(time)
        guard hasCommittedActiveLoad else { return }
        publish(.playerTime(time))
    }

    private func bindItemStalls(to item: AVPlayerItem?) {
        itemStallSubscription = item.map { item in
            NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.publish(.itemStalled) }
        }
        // AVPlayer logs its failed playlist and segment requests here. Only
        // on server HLS do they reach the origin: the engine's relay forwards
        // each request and answers with what the origin sent or a failure.
        // On direct play AVPlayer reads the engine's own server on
        // 127.0.0.1, and its no-response timeouts there (-12889) only mean
        // the reader behind it is slow; the reader reports the origin itself
        // (``upstreamBytesFetched`` and the engine's `.stalled` phase).
        // Subtitle renditions are not media: their failures start no outage.
        itemErrorSubscription = item.map { item in
            NotificationCenter.default.publisher(for: AVPlayerItem.newErrorLogEntryNotification, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] _ in
                    guard let self, activeSpec?.options.nativeRemoteHLS == true else { return }
                    let uri = item?.errorLog()?.events.last?.uri
                    guard !Self.isSubtitleRenditionRequest(uri: uri) else { return }
                    publish(.itemMediaRequestFailed)
                }
        }
    }

    /// Whether a request AVPlayer logged is for a subtitle rendition: the
    /// engine's `/subs_{N}.m3u8` and `/subs_{N}_{segment}.vtt`, or the
    /// server's rendition playlist (`silo_rendition=subtitles`) and its
    /// WebVTT segments. An unknown request counts as media.
    nonisolated static func isSubtitleRenditionRequest(uri: String?) -> Bool {
        guard let uri, let components = URLComponents(string: uri) else { return false }
        let file = (components.path as NSString).lastPathComponent.lowercased()
        if file.hasPrefix("subs_") || file.hasSuffix(".vtt") || file.hasSuffix(".webvtt") { return true }
        return components.queryItems?.contains { $0.name == "silo_rendition" && $0.value == "subtitles" } ?? false
    }

    private func configureExternalPlaybackPolicy() {
        guard let player = observedPlayer,
              engine.currentAVPlayer === player else { return }
        externalPlaybackPolicyGuard.apply()

        // `@Published` publishes from `willSet`, so a sink such as `$videoRoute`
        // runs while the engine still reports the previous route. Re-evaluate
        // once that publishing job finishes. Other writers of the flags are
        // corrected by the guard's KVO, not by this pass.
        externalPlaybackPolicyTask?.cancel()
        externalPlaybackPolicyTask = Task { @MainActor [weak self, weak player] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self, let player,
                  self.observedPlayer === player,
                  self.engine.currentAVPlayer === player else { return }
            self.externalPlaybackPolicyGuard.apply()
            self.refreshExternalPlaybackState()
            self.externalPlaybackPolicyTask = nil
        }
    }

    /// The value the bound player's external-playback flags must hold, or nil
    /// when the controller does not own `player`: it is not both the observed
    /// player and the one the engine currently publishes.
    private func externalPlaybackPolicy(for player: AVPlayer) -> Bool? {
        guard observedPlayer === player,
              engine.currentAVPlayer === player else { return nil }
        return permitsExternalPlayback && !holdsGatewayPlan && Self.externalPlaybackAllowed(
            activePolicy: externalPlaybackIsReceiverFetchable,
            preservedReplacementPolicy: replacementExternalPlaybackPolicy,
            preservedPolicyIsReceiverSafe: preservedReplacementPolicyIsReceiverSafe
        )
    }

    #if os(iOS)
    /// A display on a cable. Its sound may go elsewhere, such as to Bluetooth
    /// headphones, so the audio route alone does not tell. Screen mirroring
    /// over AirPlay also connects a screen, and takes the sound with it.
    nonisolated static func hasCabledDisplay(screenCount: Int, audioPorts: [AVAudioSession.Port]) -> Bool {
        screenCount > 1 && !audioPorts.contains(.airPlay)
    }
    #endif

    /// An AirPlay receiver only ever gets media it fetches from the server
    /// itself: server HLS on a signed URL, without request headers, which
    /// stay on the sending device. Aether's own loopback stream may still go
    /// to a display on a cable, which this device feeds.
    private var externalPlaybackIsReceiverFetchable: Bool {
        guard permitsExternalPlayback, !holdsGatewayPlan, hasCommittedActiveLoad, activeSpec != nil else { return false }
        switch engine.videoRoute {
        case .loopback:
            return loopbackMayLeaveThisDevice
        case .remoteBypass:
            return activeSpec?.options.httpHeaders.isEmpty == true
        case .none, .software, .audio:
            return false
        }
    }

    /// Aether's own stream, which this device serves, goes to no receiver.
    private var loopbackMayLeaveThisDevice: Bool {
        #if os(iOS)
        Self.hasCabledDisplay(
            screenCount: UIScreen.screens.count,
            audioPorts: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        )
        #elseif os(macOS)
        false
        #else
        true
        #endif
    }

    /// The outgoing player policy can survive only when the successor can use
    /// that same receiver route. Header-authenticated remote HLS cannot: its
    /// AVURLAsset headers remain on the sender. Evaluate this as soon as
    /// `beginLoad` installs the successor spec, before Aether swaps the item on
    /// its retained AVPlayer.
    private var preservedReplacementPolicyIsReceiverSafe: Bool {
        // Between two loads the outgoing item is still the one attached.
        guard let activeSpec else { return true }
        guard activeSpec.options.nativeRemoteHLS else { return loopbackMayLeaveThisDevice }
        return activeSpec.options.httpHeaders.isEmpty
    }

    nonisolated static func externalPlaybackAllowed(
        activePolicy: Bool,
        preservedReplacementPolicy: Bool?,
        preservedPolicyIsReceiverSafe: Bool
    ) -> Bool {
        guard preservedPolicyIsReceiverSafe else { return activePolicy }
        return preservedReplacementPolicy ?? activePolicy
    }

    private func refreshExternalPlaybackState() {
        let player = engine.currentAVPlayer
        let playerIsActive = player?.isExternalPlaybackActive == true
        #if os(iOS) || os(tvOS)
        let ports = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        let isExternalOutputRoute = ports.contains(.airPlay) || ports.contains(.HDMI)
        syncOutput = AetherSyncOutput(player: player, ports: ports)
        #else
        let isExternalOutputRoute = false
        syncOutput = AetherSyncOutput(player: player)
        #endif
        let isNativeVideoRoute = engine.videoRoute == .loopback
            || engine.videoRoute == .remoteBypass
        let routeIsActive = playerIsActive
            || (isNativeVideoRoute && isExternalOutputRoute)
        let allowed = Self.externalPlaybackAllowed(
            activePolicy: externalPlaybackIsReceiverFetchable,
            preservedReplacementPolicy: replacementExternalPlaybackPolicy,
            preservedPolicyIsReceiverSafe: preservedReplacementPolicyIsReceiverSafe
        )
        let supported = player != nil && (allowed || routeIsActive)
        isExternalPlaybackActive = routeIsActive
        #if os(macOS)
        refreshDisplaySleepPrevention()
        #endif
        guard supported != lastExternalPlaybackSupport || playerIsActive != wasOnExternalScreen else { return }
        lastExternalPlaybackSupport = supported
        wasOnExternalScreen = playerIsActive
        onControllerEvent?(.externalPlaybackChanged)
    }

    private func publishSystemMediaChanged() {
        onControllerEvent?(.systemMediaChanged)
    }

    private func publish(_ event: Event, for epoch: LoadEpoch? = nil) {
        guard let activeLoadEpoch,
              epoch == nil || epoch == activeLoadEpoch else { return }
        onEvent?(ScopedEvent(epoch: activeLoadEpoch, event: event))
    }
}

/// Whether `play()` may restore a torn-down session or must wait for the
/// in-flight load to commit.
///
/// Split out as a pure decision because the hazard is invisible in the happy
/// path: `beginLoad` publishes spec/epoch before `AetherEngine.load` returns,
/// and that window matches the background-teardown restore predicate. A Play
/// in that window calls `reloadAtCurrentPosition()`, which is another `load`
/// and supersedes the startup generation.
enum AetherPlayIntent {
    enum Action: Equatable {
        /// No committed load yet. The in-flight `engine.load` still owns
        /// startup and will play when it commits.
        case ignore
        /// Session is live; start transport.
        case play
        /// Committed load was torn down in the background; rebuild then play.
        case restoreThenPlay
    }

    static func action(
        hasCommittedActiveLoad: Bool,
        sessionRequiresRestore: Bool
    ) -> Action {
        guard hasCommittedActiveLoad else { return .ignore }
        return sessionRequiresRestore ? .restoreThenPlay : .play
    }
}

#if os(iOS)
extension AetherAudioSessionOwnership {
    /// Makes the audio session Silo's own before something plays. The remote
    /// and the AirPlay list let it mix with other apps, and Aether keeps the
    /// options of a session that is set to play. iOS shows nothing that mixes
    /// on the lock screen or in Control Center.
    static func stopMixing() async {
        // Off the main actor: the system can take its time to answer.
        await Task.detached {
            let session = AVAudioSession.sharedInstance()
            guard session.category == .playback, session.categoryOptions.contains(.mixWithOthers) else { return }
            try? session.setCategory(
                .playback, mode: session.mode, policy: session.routeSharingPolicy,
                options: session.categoryOptions.subtracting(.mixWithOthers)
            )
        }.value
    }
}
#endif

extension AetherAudioSessionOwnership.Claim {
    /// A claim that reports its engine's live audio activity.
    ///
    /// Lives here rather than in `AetherAudioSessionOwnership.swift` because that
    /// file is shared into extension targets (Top Shelf) that compile against but
    /// do not link AetherEngine; naming the engine type there breaks their link.
    ///
    /// `.idle` is pre-load or torn down and `.ended` reached end-of-media; every
    /// other state has a live session behind it, including `.paused` — a paused
    /// audiobook still owns its route and must not have the session pulled from
    /// under it. The engine is held weakly: a deallocated engine holds nothing.
    convenience init(engine: AetherEngine) {
        self.init(isHoldingAudio: { [weak engine] in
            guard let engine else { return false }
            switch engine.state {
            case .idle, .ended:
                return false
            default:
                return true
            }
        })
    }
}

private struct ExternalSubtitleSource {
    let track: ExternalSubtitleTrack
    let fontRequest: URLRequest?
    /// The server changed this file's timing while it was not showing and it
    /// could not be registered again then; it is, once it is selected.
    var isStale = false
}
