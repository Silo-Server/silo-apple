import AetherEngine
import Foundation
import OSLog

@Observable
@MainActor
final class AudioPlayerViewModel {
    private let api: SiloAPI
    private struct StartedAudioSession {
        let session: PlaybackSessionResponse
        let authority: PlaybackV2SessionAuthority
        let track: AudioPlaybackTrack
        let streamHeaders: [String: String]
        let timeline: PlaybackTimelineMapper
    }

    private let engine = AetherAudioPlaybackController()
    private let nowPlaying = AudioNowPlayingCoordinator(supportedRates: AudioPlayerViewModel.availableRates)
    private var syncTask: Task<Void, Never>?
    /// The retained book is a recovery surface. Its interrupted stream
    /// already queued its one final save, even when the offer is dismissed.
    private var streamProgressFinalized = false
    /// A sync can be acknowledged without applying a below-threshold
    /// position. Keep the detail's baseline in the context independently.
    private var lastAcknowledgedPosition: Double?
    private var submittedPosition: Double?
    /// The last place saved, once the server has confirmed it. Any other place
    /// that is sent or queued ends it.
    @ObservationIgnored private var confirmedPlace: (milliseconds: Int64, isInDownload: Bool)?
    private var activeTrackIndex: Int?
    /// Standard playback session for the file currently loaded in the
    /// engine. Audiobooks get one session per file; crossing a part
    /// boundary retires this session and starts a fresh one.
    private var activeSession: PlaybackSessionResponse?
    /// The owner and installation `activeSession` was started under; its
    /// progress and stop run under them and nothing else.
    private var activeAuthority: PlaybackV2SessionAuthority?
    /// The engine can already be reading the new stream before it becomes
    /// active. A close that takes over its stop must also own its cleanup.
    private final class LoadingStream {
        let session: PlaybackSessionResponse
        let authority: PlaybackV2SessionAuthority
        var stopQueued = false

        init(session: PlaybackSessionResponse, authority: PlaybackV2SessionAuthority) {
            self.session = session
            self.authority = authority
        }
    }
    @ObservationIgnored private var loadingStream: LoadingStream?
    /// Sequences the session-local progress samples of each server session.
    private var progressSequence = PlaybackProgressSequence()
    /// Converts Aether's player axis to the active file's source axis and
    /// determines whether a seek can stay within the current V3 transport.
    private var activeTimeline: PlaybackTimelineMapper?
    private var loadingEngineEpoch: AetherAudioPlaybackController.LoadEpoch?
    private var activeEngineEpoch: AetherAudioPlaybackController.LoadEpoch?
    /// The load whose source failed. The engine can report playing again after
    /// that, when a seek was under way.
    private var failedEngineEpoch: AetherAudioPlaybackController.LoadEpoch?
    /// The newest seek the engine is still carrying out. It reports the target
    /// at once, so the playhead waits until that seek has worked.
    @ObservationIgnored private var seekInEngine: (epoch: AetherAudioPlaybackController.LoadEpoch, generation: Int)?
    /// Invalidates an in-flight track load when the user seeks again or
    /// closes the player while `/playback/start` is still on the wire.
    private var loadGeneration = 0
    /// Serializes `start(contentId:)` requests: bumped before the
    /// item-detail load so a slower, older start cannot overwrite the
    /// context of a newer book that superseded it. Kept separate from
    /// `loadGeneration`, which fences seeks and per-file session loads.
    private var startGeneration = 0
    /// Explicit play/pause intent across startup and replacement track loads so
    /// seeks during loading preserve startup autoplay while honoring any pause
    /// or play tapped while a load is in flight.
    private var requestedPlayback = false
    /// Where the latest requested seek will land while its load is still in
    /// flight. Relative skips build on it so quick repeated presses add up.
    private var pendingSeekTarget: Double?
    /// Identifies the seek that owns `pendingSeekTarget`. A seek that ends
    /// (loaded, failed, or superseded by a non-seek load such as an
    /// automatic part advance) releases the target only if no newer seek
    /// has claimed it.
    private var seekSequence = 0
    /// Engine epoch whose `.ended` transition was deferred while an explicit
    /// seek was in flight. If the seek fails or cancels without replacing that
    /// epoch, the deferred track-end advance/completion retries immediately.
    @ObservationIgnored private var deferredTrackEndEpoch: AetherAudioPlaybackController.LoadEpoch?
    /// Active seek-settle filter window: drops queued pre-seek clock ticks
    /// nearer `origin` than `target` right after an explicit seek commits.
    @ObservationIgnored private var seekFilterWindow: AudioPlayheadTickFilter.SeekWindow?
    @ObservationIgnored private var seekFilterTimeoutTask: Task<Void, Never>?
    private static let seekFilterTimeout: Duration = .seconds(3)
    /// Profile-wide audiobook skip intervals, read at each press so a change
    /// applies without restarting the book.
    let seekIntervalPreferences = SeekIntervalPreferences.shared
    @ObservationIgnored private var isObservingSeekIntervals = false
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "Playback"
    )
    /// Stops a streamed book when the device is set to Direct only
    /// (``stopStreamForDirectOnly()``).
    @ObservationIgnored private var directOnlyObserverToken: NSObjectProtocol?

    private(set) var context: AudiobookPlaybackContext?
    /// The book opened from its download without the server: every part
    /// plays from disk and progress waits in the offline queue.
    private(set) var isOfflineSession = false
    /// The download scope active when the book started. When the book is
    /// downloaded, by then or during playback, its local resume point and
    /// offline queue are written there, and only while that scope is still
    /// loaded.
    private var progressScopeOwner: DownloadManager.ProgressOwner?
    /// The request identity the book started under. Whole-book progress
    /// uploads under it and nothing else: after a profile switch the old
    /// profile's book is refused instead of writing into the new profile.
    private var playbackAuth: CapturedOrdinaryRequestAuth?
    /// The `(server, account, profile)` scope resolved when the book started,
    /// kept so local file lookups stay bound to the starting scope even when
    /// `playbackAuth` is nil.
    private var playbackDownloadScope: AccountScope?
    /// Downloaded files that failed to open in this session; their parts
    /// stream instead of failing again on every seek.
    private var unopenableLocalFileIds: Set<Int> = []
    /// When each book's latest recorded position was sampled. An upload that
    /// answers late must not record its older position over a newer one;
    /// kept across sessions, since a close's save can race the last tick's.
    private var latestRecordedSample: [String: Date] = [:]
    /// Latest sample time dispatched for whole-book `/sync/progress` upload
    /// per content ID, paired with a serialized task chain so a periodic sync
    /// can never land after `close()` or a subsequent Mark as Finished.
    private var latestDispatchedSample: [String: Date] = [:]
    private var inFlightPositionSaves: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingCloseTask: Task<Void, Never>?
    @ObservationIgnored private var closeTaskSequence = 0
    /// The last save of each book that is closing.
    private static var finalSaves: [String: Task<Void, Never>] = [:]
    /// Stops the sessions of parts that can no longer play. The next start
    /// waits for it, so dead sessions do not count against the account's
    /// stream limit.
    @ObservationIgnored private var sessionRetirement: Task<Void, Never>?
    /// How long a start waits for older sessions to stop. A server that
    /// doesn't answer must not hold the book back.
    private static let sessionStopWait: Duration = .seconds(3)
    /// The book has not loaded its first part, so its position is only where
    /// it was asked to start. Saving it would let Start Over erase the
    /// listener's place before anything has played.
    @ObservationIgnored private var isAwaitingFirstPart = false
    private(set) var isLoading = false
    private(set) var error: ErrorState?

    /// Retain the interrupted position and identity even if a refused first
    /// load tears down the session. A later failure gets a distinct offer.
    final class DirectStop {
        let contentId: String
        let position: Double
        let scope: AccountScope
        let owner: CredentialOwnerSnapshot
        var shouldPlay: Bool
        var interruption: AudiobookInterruption.Sample?

        init?(context: AudiobookPlaybackContext?, position: Double, auth: CapturedOrdinaryRequestAuth?, shouldPlay: Bool) {
            guard let context, let auth, auth.credentialOwner != .temporary,
                  let localAccountId = auth.account.localAccountId else { return nil }
            contentId = context.contentId
            self.position = position
            scope = AccountScope(serverId: auth.account.serverId, localAccountId: localAccountId, profileId: auth.profileId)
            owner = CredentialOwnerSnapshot(credentialGenerationID: auth.account.credentialGenerationID, profileId: auth.profileId)
            self.shouldPlay = shouldPlay
        }
    }

    private(set) var directStop: DirectStop?
    @ObservationIgnored var onDirectStop: ((_ playPressed: Bool) -> Void)?

    func canRecover(_ stop: DirectStop) -> Bool {
        directStop === stop && isPlaybackScopeStillCurrent(lookupScope: stop.scope, expectedOwner: stop.owner)
    }
    /// The playhead, updated on every ~10 Hz clock tick. Read it only in
    /// small views that render the time, such as the scrubber.
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    /// Typed Aether state remains the transport source of truth. The UI's
    /// play/pause affordances derive from this value instead of optimistic
    /// booleans written by button handlers.
    private(set) var engineState: PlaybackState = .idle
    /// The chapter the playhead is currently inside, if any. Written only when
    /// the playhead crosses into another chapter, so readers do not re-render
    /// on every engine time tick.
    private(set) var currentChapterIndex: Int?
    /// Cover-derived colors for the player backdrop and control tint.
    /// Stays on `.fallback` until sampling resolves so the UI never
    /// blocks on image work.
    private(set) var palette: AudioCoverPalette = .fallback
    /// The caller's preview of the book being started, shown until the
    /// session's own context arrives. Nil once `start` finishes.
    private(set) var loadingPreview: AudioPlaybackPreview?

    static let availableRates: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    var playbackRate: Double = 1.0
    let sleepTimer = SleepTimer()
    /// Chapter targeted by `.endOfChapter` sleep mode; re-anchored on explicit
    /// user seeks and cleared once the chapter ends or the timer is cancelled.
    @ObservationIgnored private var sleepEndOfChapterID: String?

    var hasActiveSession: Bool { context != nil }
    /// A final save or server stop is still pending, including after Direct only.
    var hasPendingClose: Bool { pendingCloseTask != nil }
    /// Counts each book's closes whose final position save has finished. A
    /// page showing a book's progress reloads when its count changes, so it
    /// never offers to resume from where the book was before this listen.
    private(set) var completedCloses: [String: Int] = [:]
    /// The request identity that owns the active playback session, if any.
    var activePlaybackAuth: CapturedOrdinaryRequestAuth? { playbackAuth }
    /// The download scope bound to the active playback session, if any.
    var activeDownloadScope: AccountScope? { playbackDownloadScope }
    /// Synchronous snapshot of an active temporary handoff owner on `api`.
    var temporaryOwnerSnapshot: CredentialOwnerSnapshot? { api.temporaryOwnerSnapshot }
    /// Whether this player uses the process-wide `SiloAPI.shared` / `TokenStore.shared`.
    var usesSharedAPI: Bool { api === SiloAPI.shared }
    /// Monotonic token incremented on every `start` or `close`, so callers
    /// (such as CarPlay menus) can verify the same session is still active.
    var activeSessionGeneration: Int { startGeneration }
    var isPlaying: Bool {
        switch engineState {
        case .playing, .seeking:
            true
        case .idle, .loading, .paused, .ended, .error:
            false
        }
    }
    var title: String { context?.title ?? loadingPreview?.title ?? "" }
    var subtitle: String? { context?.subtitle ?? loadingPreview?.subtitle }
    var posterUrl: String? { context?.posterUrl ?? loadingPreview?.posterUrl }
    /// Sorted by start time; `AudiobookPlaybackContext` sorts them once.
    var chapters: [AudioPlaybackChapter] { context?.chapters ?? [] }

    var currentChapter: AudioPlaybackChapter? {
        guard let currentChapterIndex, chapters.indices.contains(currentChapterIndex) else { return nil }
        return chapters[currentChapterIndex]
    }

    /// Completion fraction (`0...1`) inside the active chapter, if any.
    var currentChapterProgress: Double? {
        AudioPlaybackTimeline.chapterProgress(at: currentTime, in: chapters, totalDuration: duration)
    }

    /// Raw audio seconds left in the active chapter.
    var currentChapterRemainingSeconds: Double? {
        AudioPlaybackTimeline.chapterRemaining(at: currentTime, in: chapters, totalDuration: duration)
    }

    /// Wall-clock seconds left in the active chapter adjusted for `playbackRate`.
    var effectiveChapterRemainingSeconds: Double? {
        currentChapterRemainingSeconds.map {
            AudioPlaybackTimeline.speedAdjustedDuration($0, rate: playbackRate)
        }
    }

    /// Wall-clock seconds left in the entire book adjusted for `playbackRate`.
    var effectiveBookRemainingSeconds: Double {
        AudioPlaybackTimeline.speedAdjustedDuration(max(0, duration - currentTime), rate: playbackRate)
    }

    /// True when the active book has chapters and the playhead is inside one.
    var canSleepEndOfChapter: Bool {
        currentChapter != nil
    }

    /// The intervals the audiobook controls use right now.
    var skipIntervals: SeekIntervalPair {
        seekIntervalPreferences.pair(for: .audiobook)
    }

    init(api: SiloAPI = .shared) {
        self.api = api
        engine.onEvent = { [weak self] event in
            self?.handleEngineEvent(event)
        }
        sleepTimer.configure { [weak self] in
            self?.pause()
        }
        directOnlyObserverToken = NotificationCenter.default.addObserver(
            forName: DirectConnections.directOnlyChosen,
            object: DirectConnections.shared,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopStreamForDirectOnly() }
        }
    }

    deinit {
        if let directOnlyObserverToken {
            NotificationCenter.default.removeObserver(directOnlyObserverToken)
        }
    }

    /// Starts `contentId` and returns once it plays, fails, or a newer start
    /// or a close takes the player over.
    @discardableResult
    func start(
        contentId: String,
        restart: Bool = false,
        startPosition: Double? = nil,
        libraryId: Int? = nil,
        preview: AudioPlaybackPreview? = nil,
        expectedScope: AccountScope? = nil,
        expectedOwner: CredentialOwnerSnapshot? = nil,
        recovering stop: DirectStop? = nil,
        retrying stopped: AudiobookInterruption.Sample? = nil
    ) async -> AudioStartOutcome {
        // A start cancelled before it ran, or already belonging to an outgoing
        // account/profile scope or ended temporary handoff, must not interrupt
        // or mutate the player.
        guard !Task.isCancelled else { return .superseded }
        if let expectedScope, AccountScope.current != expectedScope {
            return .superseded
        }
        if let expectedOwner, api.ownerSnapshot != expectedOwner {
            return .superseded
        }
        if let stop, !canRecover(stop) { return .superseded }
        startGeneration += 1
        let generation = startGeneration
        isLoading = true
        loadingPreview = preview?.contentId == contentId ? preview : nil
        error = nil
        directStop = nil
        pendingSeekTarget = nil
        deferredTrackEndEpoch = nil
        defer {
            if generation == startGeneration {
                isLoading = false
                loadingPreview = nil
            }
        }
        Task { await seekIntervalPreferences.refresh() }
        var outcome = AudioStartOutcome.superseded
        var contextLoadGeneration: Int?
        var startOwnedLoadGeneration: Int?
        do {
            // No AVAudioSession setup here: AetherEngine declares the category
            // (.playback/.moviePlayback, multichannel, off-main) at init and activates it
            // on its audio paths. See the AetherEngine README, "Who owns the audio session".
            if context != nil {
                await closePlayback()
            } else {
                // A close that already cleared `context` (Back on tvOS) may
                // still be saving the last position. Wait for it so the
                // resume point read below is the one it saved.
                await pendingCloseTask?.value
                // Drop any preview cover left behind by an earlier superseded
                // start that had not yet installed `context`.
                nowPlaying.setArtworkURL(nil)
            }
            guard generation == startGeneration else { return .superseded }
            let downloads = DownloadManager.shared
            let auth = await api.captureOrdinaryRequestAuth()
            guard generation == startGeneration else { return .superseded }
            if let stop, auth.map(stop.owner.matches) != true {
                resetSessionState()
                return .superseded
            }
            if let expectedOwner {
                guard let auth,
                      auth.credentialOwner == .temporary,
                      expectedOwner.matches(auth),
                      api.ownerSnapshot == expectedOwner else {
                    resetSessionState()
                    return .superseded
                }
            }
            if let expectedScope {
                guard AccountScope.current == expectedScope else {
                    resetSessionState()
                    return .superseded
                }
                if let auth {
                    // A persistent account awaiting re-sign-in leaves
                    // `localAccountId` nil while its local scope stays active
                    // for offline downloads; temporary handoff credentials
                    // never match a local saved-account scope.
                    guard auth.credentialOwner != .temporary,
                          auth.account.serverId == expectedScope.serverId,
                          auth.account.localAccountId == nil || auth.account.localAccountId == expectedScope.localAccountId,
                          auth.profileId == expectedScope.profileId else {
                        resetSessionState()
                        return .superseded
                    }
                }
            }
            let resolvedOwner = expectedOwner ?? auth.map {
                CredentialOwnerSnapshot(
                    credentialGenerationID: $0.account.credentialGenerationID,
                    profileId: $0.profileId
                )
            }
            let lookupScope = expectedOwner == nil
                ? Self.downloadScope(expectedScope: expectedScope, auth: auth)
                : nil
            guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                resetSessionState()
                return .superseded
            }
            if let loadingPreview {
                loadPreviewPalette(posterUrl: loadingPreview.posterUrl, generation: generation)
                // Fetch the cover the caller already showed while the book's
                // details and stream load, so Now Playing has it when playback
                // starts. The book keeps it from then on.
                if let cover = await resolvedURL(loadingPreview.posterUrl) {
                    guard generation == startGeneration else { return .superseded }
                    guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                        resetSessionState()
                        return .superseded
                    }
                    nowPlaying.setArtworkURL(cover)
                }
            }
            let download = Self.playableDownload(contentId: contentId, in: downloads, scope: lookupScope)
            let progressOwner = lookupScope.flatMap { downloads.progressOwner(for: $0) }
            let context: AudiobookPlaybackContext
            var opensOffline = false
            let requiresOfflineOnly = auth == nil || auth.map(Self.isAwaitingSignIn) == true
            if let download, (!ConnectionMonitor.shared.isServerReachable || requiresOfflineOnly) {
                // No server or no signed-in credentials to ask: open the
                // download directly instead of waiting on a failing detail request.
                context = try await offlineContext(for: download, scope: lookupScope)
                opensOffline = true
            } else {
                guard let auth else {
                    resetSessionState()
                    return .superseded
                }
                do {
                    context = try await onlineContext(contentId: contentId, libraryId: libraryId,
                                                      hasDownload: download != nil, scope: lookupScope, auth: auth)
                } catch {
                    guard generation == startGeneration,
                          !Task.isCancelled, !Self.isCancellation(error) else { throw error }
                    guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                        resetSessionState()
                        return .superseded
                    }
                    guard let download else { throw error }
                    context = try await offlineContext(for: download, scope: lookupScope)
                    opensOffline = true
                }
            }
            guard generation == startGeneration else {
                // A newer start() superseded this request while the context
                // loaded; abandon it so the older, slower result cannot
                // overwrite the newer book's context.
                return .superseded
            }
            guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                resetSessionState()
                return .superseded
            }
            self.context = context
            isAwaitingFirstPart = true
            contextLoadGeneration = loadGeneration
            requestedPlayback = stop?.shouldPlay ?? true
            isOfflineSession = opensOffline
            progressScopeOwner = progressOwner
            playbackAuth = auth
            playbackDownloadScope = lookupScope
            duration = context.totalDurationSeconds
            lastAcknowledgedPosition = nil
            submittedPosition = nil
            confirmedPlace = nil
            let interruption = AudiobookInterruption(contentId: contentId, scope: lookupScope)
            let saved = interruption?.current
            var target = startPosition ?? (restart ? 0 : context.resumePositionSeconds)
            if let stopped {
                target = stopped.retryPosition(serverPosition: context.resumePositionSeconds, played: context.wasPlayed,
                                               duration: context.totalDurationSeconds)
            // Preserve explicit chapter choices, even a seek to zero.
            } else if let sample = stop?.interruption ?? saved, !restart, download == nil,
                      startPosition == nil || stop?.position == sample.position {
                target = sample.resumePosition(serverPosition: context.resumePositionSeconds, played: context.wasPlayed)
            }
            setPlayhead(clampGlobal(target))
            loadPalette(posterUrl: context.posterUrl)
            let artwork = await resolvedURL(context.posterUrl)
            guard generation == startGeneration else { return .superseded }
            guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                await abortStartedPlaybackWithoutSavingProgress()
                return .superseded
            }
            if let artwork {
                if opensOffline || artwork.isFileURL {
                    // Prefer a local download cover immediately so an unreachable
                    // remote preview fetch cannot hold up Now Playing artwork.
                    nowPlaying.setArtworkURL(artwork)
                } else {
                    // Only when the caller had no cover, or it failed to load: the
                    // details' cover is the same picture, and swapping it in would
                    // redraw Now Playing for nothing.
                    nowPlaying.setArtworkURLIfMissing(artwork)
                }
            }
            if loadGeneration == contextLoadGeneration {
                startOwnedLoadGeneration = loadGeneration + 1
                try await loadTrack(at: currentTime)
            }
            guard generation == startGeneration else { return .superseded }
            guard isPlaybackScopeStillCurrent(lookupScope: lookupScope, expectedOwner: resolvedOwner) else {
                await abortStartedPlaybackWithoutSavingProgress()
                return .superseded
            }
            guard !streamProgressFinalized else { return .superseded }
            if let saved, activeEngineEpoch != nil { interruption?.clear(saved) }
            outcome = .playing(sessionGeneration: generation)
            onStarted?(context, auth)
        } catch where error is CancellationError || Self.isCancellation(error) {
            // A newer start/seek/close owns the player now, or an identity
            // change cancelled the requests: reset only when this start still
            // owns both the session and the active track load, never wiping a
            // newer seek or chapter jump that superseded the initial load.
            let ownedByThisStart = (startOwnedLoadGeneration ?? contextLoadGeneration)
                .map { $0 == loadGeneration } ?? true
            if generation == startGeneration, ownedByThisStart {
                resetSessionState()
            }
        } catch {
            if generation == startGeneration {
                handlePlaybackError(error)
                if let stop, directStop == nil, self.error?.isTransient == true,
                   isPlaybackScopeStillCurrent(lookupScope: stop.scope, expectedOwner: stop.owner) {
                    // A failed details read after switching to Automatic must
                    // not consume the original recovery offer or pause intent.
                    directStop = stop
                }
                outcome = .failed(self.error ?? ErrorState(error))
                resetSessionState()
            }
        }
        return outcome
    }

    /// Called once a start reaches playback, with the book and the identity
    /// it started under. The playback store records it as that profile's
    /// last played book.
    @ObservationIgnored var onStarted: ((AudiobookPlaybackContext, CapturedOrdinaryRequestAuth?) -> Void)?

    func play() {
        guard context != nil else { return }
        if let directStop {
            // The engine has no source. Play can request a resume, but only
            // the explicitly labelled switch may change the setting.
            directStop.shouldPlay = true
            onDirectStop?(true)
            return
        }
        requestedPlayback = true
        // Resuming is media starting again: a running speed test stops.
        BandwidthProbeScheduler.shared.playbackStarting()
        engine.setRate(playbackRate, shouldResume: true)
        pushNowPlaying()
    }

    func pause() {
        guard context != nil else { return }
        directStop?.shouldPlay = false
        requestedPlayback = false
        engine.pause()
        pushNowPlaying()
        Task { await syncNow() }
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    /// The device was set to Direct only
    /// (``DirectConnections/directOnlyChosen``). A Direct-only device
    /// streams no audiobook, which a start is told with
    /// ``DirectOnlyUnavailable``, so a book that is streaming stops with the
    /// same error. Its position is saved and its session ended, and the book
    /// stays in the player, as after a part that failed to load. A part that
    /// plays from a download has no session and plays on. Internal for tests.
    func stopStreamForDirectOnly() {
        // A local replacement already owns the engine. The old stream's
        // authority remains only so loadLocalTrack can retire its session.
        guard loadingEngineEpoch == nil || loadingStream != nil else { return }
        guard let authority = loadingStream?.authority ?? activeAuthority,
              DirectConnections.shared.isDirectOnly(for: authority.owner) else { return }
        logger.info("Direct only chosen: the streamed audiobook stops")
        // Capture this book and its position before clearing the source.
        // Profile deactivation waits for this same chain in close().
        syncTask?.cancel()
        syncTask = nil
        let interruption = enqueuePlaybackClose(directInterruption: true)
        streamProgressFinalized = true
        playbackAuth = nil
        // A load in flight for the book is superseded with it.
        loadGeneration += 1
        pendingSeekTarget = nil
        deferredTrackEndEpoch = nil
        clearSeekFilter()
        resetEngineAfterLoadFailure(ifCurrent: loadGeneration)
        handlePlaybackError(DirectOnlyUnavailable(), streamOwner: authority.owner)
        directStop?.interruption = interruption
        requestedPlayback = false
        onDirectStop?(false)
    }

    func seek(to globalTime: Double) {
        guard context != nil else { return }
        guard !streamProgressFinalized else {
            onDirectStop?(false)
            return
        }
        let target = clampGlobal(globalTime)
        // While a part loads, and once its source has ended or failed, the
        // engine cannot say whether the listener wants the book to play.
        let isMidLoad = isLoading || loadingEngineEpoch != nil || pendingSeekTarget != nil
        if !isMidLoad, engineHasLiveSource {
            requestedPlayback = isPlaying
        }
        seekSequence += 1
        let sequence = seekSequence
        pendingSeekTarget = target
        if engineState == .ended, let activeEngineEpoch {
            deferredTrackEndEpoch = activeEngineEpoch
        }
        let book = startGeneration
        Task {
            guard book == startGeneration, !streamProgressFinalized else { return }
            do {
                try await loadTrack(at: target, isExplicitSeek: true)
                releasePendingSeek(sequence)
                await syncNow()
            } catch where Self.isCancellation(error) {
                // A newer seek keeps its own target. Anything else that
                // superseded this load (close, scope/owner change, or an
                // automatic part advance) abandoned the target, so later skips
                // must start from the playhead again.
                if seekSequence == sequence {
                    refreshEndOfChapterSleepRemaining(at: currentTime)
                }
                releasePendingSeek(sequence)
                if seekSequence == sequence {
                    await retryDeferredTrackEndIfNeeded()
                }
                return
            } catch {
                if seekSequence == sequence {
                    refreshEndOfChapterSleepRemaining(at: currentTime)
                }
                releasePendingSeek(sequence)
                handlePlaybackError(error)
                if seekSequence == sequence {
                    await retryDeferredTrackEndIfNeeded()
                }
            }
        }
    }

    private func releasePendingSeek(_ sequence: Int) {
        if seekSequence == sequence { pendingSeekTarget = nil }
    }

    /// Relative skip by signed seconds, measured from the latest requested
    /// target rather than a playhead that has not caught up yet.
    func skip(by seconds: Double) {
        guard context != nil else { return }
        seek(to: RelativeSeek.target(
            current: currentTime,
            pending: pendingSeekTarget,
            delta: seconds,
            duration: duration
        ))
    }

    func skipBackward() {
        skip(by: -Double(skipIntervals.backward))
    }

    func skipForward() {
        skip(by: Double(skipIntervals.forward))
    }

    func jumpToChapter(_ chapter: AudioPlaybackChapter) {
        seek(to: chapter.startSeconds)
    }

    /// Where the book is going: the target of a seek that is still loading,
    /// or the playhead. Controls measure from it, so a press made before the
    /// new part has loaded adds to the last one instead of undoing it.
    var requestedTime: Double { pendingSeekTarget ?? currentTime }

    func previousChapter() {
        if let chapter = chapters.last(where: { $0.startSeconds < requestedTime - 5 }) {
            jumpToChapter(chapter)
        } else {
            seek(to: 0)
        }
    }

    func nextChapter() {
        if let chapter = chapters.first(where: { $0.startSeconds > requestedTime + 1 }) {
            jumpToChapter(chapter)
        }
    }

    func setPlaybackRate(_ rate: Double) {
        playbackRate = min(max(rate, 0.5), 3.0)
        engine.setRate(playbackRate, shouldResume: isPlaying)
        refreshEndOfChapterSleepRemaining(at: currentTime)
        pushNowPlaying()
    }

    func startSleepTimer(minutes: Int) {
        sleepEndOfChapterID = nil
        sleepTimer.start(minutes: minutes)
    }

    func startSleepEndOfChapter() {
        guard let chapter = currentChapter else { return }
        sleepEndOfChapterID = chapter.id
        let remaining = Int(ceil(effectiveChapterRemainingSeconds ?? 0))
        sleepTimer.startEndOfChapter(remainingSeconds: remaining)
    }

    func cancelSleepTimer() {
        sleepEndOfChapterID = nil
        sleepTimer.cancel()
    }

    #if DEBUG
    func installPreviewSession(
        context: AudiobookPlaybackContext,
        currentTime: Double,
        isPlaying: Bool = true,
        playbackRate: Double = 1.0,
        palette: AudioCoverPalette = .fallback
    ) {
        self.context = context
        self.duration = context.totalDurationSeconds
        self.currentTime = min(max(0, currentTime), context.totalDurationSeconds)
        self.currentChapterIndex = AudioPlaybackTimeline.chapterIndex(at: self.currentTime, in: context.chapters)
        self.engineState = isPlaying ? .playing : .paused
        self.requestedPlayback = isPlaying
        self.playbackRate = playbackRate
        self.palette = palette
        self.isLoading = false
        self.error = nil
    }

    /// Exercises the exact playhead/sleep-timer commit transition that
    /// `loadTrack` performs once a seek or automatic advance commits.
    func commitPlayheadForTesting(at globalTime: Double, isExplicitSeek: Bool) {
        let clampedTarget = clampGlobal(globalTime)
        applyCommittedPlayhead(clampedTarget, isExplicitSeek: isExplicitSeek)
        pendingSeekTarget = nil
    }

    var sleepEndOfChapterTargetIDForTesting: String? { sleepEndOfChapterID }

    /// The installed book streaming its first part in `session`, started
    /// under `authority`.
    func installStreamedSessionForTesting(_ session: PlaybackSessionResponse, authority: PlaybackV2SessionAuthority) {
        activeSession = session
        activeAuthority = authority
        activeTrackIndex = context?.tracks.first?.index
    }

    var streamedSessionIDForTesting: String? { activeSession?.sessionId }

    /// Exercise the real load and cleanup ordering without a server or audio device.
    struct StreamFixture {
        let session: PlaybackSessionResponse
        let authority: PlaybackV2SessionAuthority
        var prepare: () -> Void = {}
        var load: () async throws -> Void = {}
        var seek: (() async -> Void)?
        var stop: (String) async -> Void = { _ in }
        var savePosition: ((Double) async -> Void)?
        var uploadSucceeded = true
        var loadLocal: (() -> Void)?
    }
    @ObservationIgnored var streamFixture: StreamFixture?
    var hasEngineSourceForTesting: Bool { engine.activeLoadEpoch != nil }
    var hasSyncLoopForTesting: Bool { syncTask != nil }
    /// An event of the source that is playing, as the engine reports it.
    func reportEngineEventForTesting(_ event: AetherAudioPlaybackController.Event) {
        guard let activeEngineEpoch else { return }
        handleEngineEvent(.init(epoch: activeEngineEpoch, event: event))
    }
    func syncNowForTesting() async { await syncNow() }

    func loadStreamForTesting() async throws {
        precondition(streamFixture != nil)
        try await loadTrack(at: currentTime)
    }
    #endif

    private func applyCommittedPlayhead(_ clampedTarget: Double, isExplicitSeek: Bool) {
        setPlayhead(clampedTarget)
        if isExplicitSeek, sleepTimer.isEndOfChapter {
            reanchorEndOfChapterSleep(at: clampedTarget)
        }
    }

    private func reanchorEndOfChapterSleep(at globalTime: Double) {
        guard let chapter = AudioPlaybackTimeline.chapter(at: globalTime, in: chapters) else {
            cancelSleepTimer()
            return
        }
        sleepEndOfChapterID = chapter.id
        refreshEndOfChapterSleepRemaining(at: globalTime)
    }

    private func refreshEndOfChapterSleepRemaining(at globalTime: Double) {
        guard sleepTimer.isEndOfChapter,
              let targetID = sleepEndOfChapterID,
              let targetIndex = chapters.firstIndex(where: { $0.id == targetID }) else { return }
        let chapterEnd = AudioPlaybackTimeline.chapterEnd(at: targetIndex, in: chapters, totalDuration: duration)
        let remaining = AudioPlaybackTimeline.speedAdjustedDuration(max(0, chapterEnd - globalTime), rate: playbackRate)
        sleepTimer.updateEndOfChapterRemaining(Int(ceil(remaining)))
    }

    private func evaluateEndOfChapterSleepBoundary() {
        // Suppress boundary evaluation while an asynchronous seek is still in
        // flight so old-chapter engine ticks cannot fire the timer after
        // `seek(to:)` re-anchored `sleepEndOfChapterID` to the destination.
        guard pendingSeekTarget == nil,
              sleepTimer.isEndOfChapter,
              let targetID = sleepEndOfChapterID else { return }
        switch AudioEndOfChapterSleepPolicy.evaluate(
            currentTime: currentTime,
            currentChapterID: currentChapter?.id,
            targetChapterID: targetID,
            chapters: chapters,
            totalDuration: duration,
            playbackRate: playbackRate
        ) {
        case .fire:
            sleepEndOfChapterID = nil
            sleepTimer.triggerEndOfChapter()
        case .remaining(let seconds):
            sleepTimer.updateEndOfChapterRemaining(seconds)
        case .cancel:
            cancelSleepTimer()
        }
    }

    /// Waits until a stopped book has saved its last position. A save that
    /// landed after Finished would bring the old position back.
    static func waitForFinalSave(contentId: String) async {
        await finalSaves[contentId]?.value
    }

    func close() async {
        startGeneration += 1
        directStop = nil
        isLoading = false
        loadingPreview = nil
        await closePlayback()
    }

    private func closePlayback() async {
        enqueuePlaybackClose()
        resetSessionState()
        await pendingCloseTask?.value
    }

    @discardableResult
    private func enqueuePlaybackClose(directInterruption: Bool = false) -> AudiobookInterruption.Sample? {
        let closedContext = streamProgressFinalized ? nil : context
        let closedSession = activeSession
        let closedAuthority = activeAuthority
        let candidate = loadingStream
        guard closedContext != nil || closedSession != nil || candidate != nil else { return nil }
        candidate?.stopQueued = true
        let position = currentTime
        let total = duration
        let scopeOwner = currentProgressScopeOwner()
        let auth = playbackAuth
        let sampledAt = Date()
        // A success can mean the server kept a newer position or ignored
        // a short start. Retire the hint only after a new load succeeds.
        let interruption = directInterruption && closedContext != nil ? stoppedSample(at: sampledAt) : nil
        if let interruption, let closedContext, let auth, let profile = auth.profileId,
           api.ownerSnapshot.matches(auth), let scope = playbackDownloadScope, scope == AccountScope.current,
           AccountLocalData.permitsWrite(APIv2Client.requestIdentity(auth, profile: profile)),
           Self.playableDownload(contentId: closedContext.contentId, in: .shared, scope: scope) == nil {
            AudiobookInterruption(contentId: closedContext.contentId, scope: scope)?.save(interruption)
        }
        let priorClose = pendingCloseTask
        let retirement = sessionRetirement
        closeTaskSequence += 1
        let sequence = closeTaskSequence
        let finalSave = isAwaitingFirstPart ? nil : closedContext.map { closedContext in
            Task { @MainActor [weak self] in
                await priorClose?.value
                guard let self else { return }
                await self.saveBookPosition(
                    contentId: closedContext.contentId,
                    position: position,
                    duration: total,
                    sampledAt: sampledAt,
                    scopeOwner: scopeOwner,
                    auth: auth,
                    directInterruption: directInterruption,
                    label: "final audiobook sync" // i18n-ignore: log label
                )
                self.completedCloses[closedContext.contentId, default: 0] += 1
            }
        }
        if let closedContext, let finalSave { Self.finalSaves[closedContext.contentId] = finalSave }
        let closeTask = Task { @MainActor [weak self] in
            await priorClose?.value
            await finalSave?.value
            if let closedContext, Self.finalSaves[closedContext.contentId] == finalSave {
                Self.finalSaves[closedContext.contentId] = nil
            }
            guard let self else { return }
            var stops = [retirement].compactMap { $0 }
            if let closedSession, let closedAuthority {
                stops.append(Task {
                    await self.stopPlaybackSession(closedSession, authority: closedAuthority, reason: "audio player closed")
                })
            }
            if let candidate, candidate.session.sessionId != closedSession?.sessionId {
                stops.append(Task {
                    await self.stopPlaybackSession(candidate.session, authority: candidate.authority, reason: "audio load closed")
                })
            }
            await TrackSelectionPersistence.waitForAll(stops, timeout: Self.sessionStopWait)
            if self.closeTaskSequence == sequence {
                self.pendingCloseTask = nil
            }
        }
        pendingCloseTask = closeTask
        return interruption
    }

    /// Where the book stopped, with the positions the server may still hold
    /// from before. A different one on the server is newer and wins.
    func stoppedSample(at sampledAt: Date = Date()) -> AudiobookInterruption.Sample? {
        context.map { book in
            let previous: [Double?] = [book.resumePositionSeconds, lastAcknowledgedPosition, submittedPosition]
            return AudiobookInterruption.Sample(
                position: currentTime, previousPositions: previous.compactMap { $0 },
                wasPlayed: book.wasPlayed, sampledAt: sampledAt)
        }
    }

    /// Retires any server session opened by an aborted `start()` without
    /// writing `currentTime` (such as `0` on a superseded restart) into the
    /// outgoing profile's saved progress.
    private func abortStartedPlaybackWithoutSavingProgress() async {
        let session = activeSession
        let authority = activeAuthority
        resetSessionState()
        if let session, let authority {
            await stopPlaybackSession(session, authority: authority, reason: "audio start superseded by scope change")
        }
    }

    /// Stops the engine and returns every piece of session state to idle.
    /// Uploads no progress and stops no server session; `closePlayback`
    /// does both with the values it captured beforehand.
    private func resetSessionState() {
        syncTask?.cancel()
        syncTask = nil
        streamProgressFinalized = false
        clearSeekFilter()
        loadGeneration += 1
        requestedPlayback = false
        pendingSeekTarget = nil
        deferredTrackEndEpoch = nil
        loadingStream = nil
        loadingEngineEpoch = nil
        activeEngineEpoch = nil
        engine.stop()
        nowPlaying.detach()
        sleepEndOfChapterID = nil
        sleepTimer.cancel()
        context = nil
        isAwaitingFirstPart = false
        isOfflineSession = false
        progressScopeOwner = nil
        playbackAuth = nil
        playbackDownloadScope = nil
        unopenableLocalFileIds = []
        activeSession = nil
        activeAuthority = nil
        activeTrackIndex = nil
        activeTimeline = nil
        engineState = .idle
        currentTime = 0
        currentChapterIndex = nil
        duration = 0
        palette = .fallback
    }

    private func loadTrack(at globalTime: Double, isExplicitSeek: Bool = false) async throws {
        guard let context,
              let index = AudioPlaybackTimeline.trackIndex(at: globalTime, tracks: context.tracks),
              let track = context.tracks.first(where: { $0.index == index }) else {
            throw APIError.unsupportedMedia(AppLanguage.string(.audiobookErrorNoPlayableTrack))
        }
        loadGeneration += 1
        let generation = loadGeneration
        let localTime = AudioPlaybackTimeline.localTime(for: globalTime, in: track)
        if loadingStream != nil || (activeTrackIndex == index && !engineHasLiveSource) {
            retireDeadSessions()
        }
        var resolvedGlobalTime = globalTime
        var didLoadNewTrack = false

        var requiresNewSession = true
        // A downloaded part has no server session; its timeline and engine
        // epoch are enough to seek inside it.
        if activeTrackIndex == index,
           let activeTimeline,
           let activeEngineEpoch,
           canSeekInEngine(activeEngineEpoch) {
            switch activeTimeline.seekDisposition(forSourceTime: localTime) {
            case .local(let playerSeconds):
                try await seekSource(activeEngineEpoch, to: playerSeconds, generation: generation)
                try requireCurrentLoad(generation)
                // A source that failed or ended meanwhile never got there:
                // keep the old position and the error it reported.
                guard engineHasLiveSource else { throw CancellationError() }
                requiresNewSession = false
            case .replan:
                break
            }
        }

        if requiresNewSession, let localURL = localFileURL(for: track) {
            do {
                try await loadLocalTrack(track, url: localURL, localTime: localTime, generation: generation)
                resolvedGlobalTime = AudioPlaybackTimeline.globalTime(for: localTime, in: track)
                didLoadNewTrack = true
                requiresNewSession = false
            } catch {
                // Superseded, or nothing else to play: report it. Online, a
                // copy that won't open is streamed instead.
                guard !isOfflineSession, !Self.isCancellation(error), generation == loadGeneration else { throw error }
                unopenableLocalFileIds.insert(track.fileId)
                logger.warning(
                    "downloaded audiobook part failed to open; streaming it: \(MediaLogRedactor.sanitize(error), privacy: .public)"
                )
            }
        } else if requiresNewSession, isOfflineSession {
            if let scope = playbackDownloadScope, AccountScope.current != scope {
                throw CancellationError()
            }
            // Opened without the server, and the file is gone (deleted or
            // replaced since): there is nothing to stream from.
            throw OfflinePlaybackError.mediaFileMissing
        }

        if requiresNewSession {
            await sessionRetirement?.value
            try requireCurrentLoad(generation)
            // Keep the committed session/epoch installed while the next part
            // is negotiated. A start failure occurs before Aether is touched,
            // so the current part can remain the active truth instead of being
            // retired speculatively.
            let priorSession = activeSession
            let priorAuthority = activeAuthority
            let started: StartedAudioSession
            do {
                started = try await startSession(for: track, localTime: localTime)
            } catch {
                // A Direct stop or another book may have taken over while
                // the request was in flight. Keep its recovery state intact.
                try requireCurrentLoad(generation)
                throw error
            }
            let candidate = LoadingStream(session: started.session, authority: started.authority)
            var candidateEngineEpoch: AetherAudioPlaybackController.LoadEpoch?
            do {
                try requireCurrentLoad(generation)
                try requireStreamable(candidate)
                guard let streamRequest = await makeStreamRequest(
                    session: started.session,
                    additionalHeaders: started.streamHeaders
                ) else {
                    throw APIError.unsupportedMedia(AppLanguage.string(.audiobookErrorNoPlayableTrack))
                }
                try requireCurrentLoad(generation)
                // Request preparation suspends. Check the owner again at
                // the handoff, then expose this load to the stop observer.
                let engineEpoch = try beginStreamLoad(candidate)
                candidateEngineEpoch = engineEpoch
                defer { if loadingStream === candidate { loadingStream = nil } }
                try await loadStreamSource(engineEpoch, request: streamRequest, start: started.timeline.aetherStartPosition)
                try requireCurrentLoad(generation)
                guard loadingEngineEpoch == engineEpoch,
                      engine.activeLoadEpoch == engineEpoch else {
                    throw CancellationError()
                }
                try requireStreamable(candidate)

                // Promote the candidate only after Aether has accepted the
                // source. A failed or superseded load therefore cannot leave
                // a ghost server session installed as the active track.
                loadingEngineEpoch = nil
                activeEngineEpoch = engineEpoch
                activeSession = started.session
                activeAuthority = started.authority
                activeTrackIndex = started.track.index
                activeTimeline = started.timeline
                resolvedGlobalTime =
                    started.track.startOffsetSeconds
                        + started.timeline.sourcePosition(
                            forPlayerTime: started.session.position
                        )
                didLoadNewTrack = true
                if let priorSession, let priorAuthority,
                   priorSession.sessionId != started.session.sessionId {
                    Task { [weak self] in
                        await self?.stopPlaybackSession(
                            priorSession,
                            authority: priorAuthority,
                            reason: "successor audio track committed"
                        )
                    }
                }
            } catch {
                // A setting change or close already stopped this epoch and
                // queued retirement of both sessions under the outgoing owner.
                if candidate.stopQueued { throw CancellationError() }
                if let candidateEngineEpoch,
                   engine.activeLoadEpoch == candidateEngineEpoch {
                    engine.stop()
                }
                if loadingEngineEpoch == candidateEngineEpoch {
                    loadingEngineEpoch = nil
                }
                await stopPlaybackSession(
                    started.session,
                    authority: started.authority,
                    reason: "candidate audio load did not become active"
                )
                // `AetherEngine.load` replaces the prior media before it probes
                // the candidate, so once `beginLoad()` has run the old engine
                // epoch can no longer resume and its session must be retired.
                // Before that point the prior Aether load is untouched: if a
                // newer seek superseded this one it is still playing against
                // `priorSession`, so leave that session alive and let the newer
                // load own it. Only when this load is still the current one —
                // and therefore tears the player down below — does the prior
                // session have to be released here.
                let candidateReplacedEngineMedia = candidateEngineEpoch != nil
                let failureTearsDownPlayer = generation == loadGeneration
                if let priorSession, let priorAuthority,
                   priorSession.sessionId != started.session.sessionId,
                   candidateReplacedEngineMedia || failureTearsDownPlayer {
                    await stopPlaybackSession(
                        priorSession,
                        authority: priorAuthority,
                        reason: candidateReplacedEngineMedia
                            ? "audio successor load failed after replacing prior media"
                            : "audio successor load failed before touching prior media"
                    )
                }
                // Either stop above can suspend while a newer seek takes over.
                // The outer start handler would otherwise clear the new book.
                resetEngineAfterLoadFailure(ifCurrent: generation)
                guard generation == loadGeneration else { throw CancellationError() }
                throw error
            }
        }

        try requireCurrentLoad(generation)
        deferredTrackEndEpoch = nil
        let previousGlobalTime = currentTime
        let clampedTarget = clampGlobal(resolvedGlobalTime)
        applyCommittedPlayhead(clampedTarget, isExplicitSeek: isExplicitSeek)
        if abs(clampedTarget - previousGlobalTime) > AudioPlayheadTickFilter.backwardJitterTolerance {
            armSeekFilter(origin: previousGlobalTime, target: clampedTarget)
        } else {
            clearSeekFilter()
        }
        isAwaitingFirstPart = false
        // Whichever load gets the book playing starts its periodic saves: a
        // chapter picked during the start takes over from it.
        if syncTask == nil { startSyncLoop() }
        directStop = nil
        // The book plays at the new position, so a failure from before this
        // load no longer describes it.
        error = nil
        if didLoadNewTrack {
            attachNowPlaying()
        }
        if requestedPlayback {
            engine.setRate(playbackRate, shouldResume: true)
        }
        pushNowPlaying()
    }

    /// The engine ignores a seek once its source has ended or failed; playing
    /// on from there takes a new load.
    private var engineHasLiveSource: Bool {
        if let failedEngineEpoch, failedEngineEpoch == activeEngineEpoch { return false }
        return switch engineState {
        case .idle, .ended, .error: false
        case .loading, .playing, .paused, .seeking: true
        }
    }

    /// Whether a seek can stay in the part loaded as `epoch`. Another part
    /// takes the engine over as soon as it starts to load.
    private func canSeekInEngine(_ epoch: AetherAudioPlaybackController.LoadEpoch) -> Bool {
        engineHasLiveSource && engine.activeLoadEpoch == epoch
    }

    /// Clears the engine and stops the sessions behind it, when a newer load
    /// arrives and neither can play: a stream that is still loading has
    /// already replaced the part before it, and an ended or failed part only
    /// plays again from a new load.
    private func retireDeadSessions() {
        loadingStream?.stopQueued = true
        var dead: [(sessionId: String, authority: PlaybackV2SessionAuthority)] = []
        if let loadingStream { dead.append((loadingStream.session.sessionId, loadingStream.authority)) }
        if let activeSession, let activeAuthority { dead.append((activeSession.sessionId, activeAuthority)) }
        let streamAuthority = loadingStream?.authority ?? activeAuthority
        clearLoadedParts()
        // The book still streams under this owner, which is how a change to
        // Direct only finds it before the next part has loaded.
        activeAuthority = streamAuthority
        let stops = dead.map { session in
            Task { await stopPlaybackSession(session.sessionId, authority: session.authority, reason: "audio part can no longer play") }
        }
        let retiring = stops + [sessionRetirement].compactMap { $0 }
        sessionRetirement = Task { await TrackSelectionPersistence.waitForAll(retiring, timeout: Self.sessionStopWait) }
    }

    private func requireStreamable(_ candidate: LoadingStream) throws {
        guard !DirectConnections.shared.isDirectOnly(for: candidate.authority.owner) else {
            throw DirectOnlyUnavailable()
        }
    }

    private func beginStreamLoad(_ candidate: LoadingStream) throws -> AetherAudioPlaybackController.LoadEpoch {
        try requireStreamable(candidate)
        let epoch = engine.beginLoad()
        loadingStream = candidate
        loadingEngineEpoch = epoch
        return epoch
    }

    private func loadStreamSource(
        _ epoch: AetherAudioPlaybackController.LoadEpoch, request: StreamRequest, start: Double
    ) async throws {
        #if DEBUG
        if let streamFixture {
            try await streamFixture.load()
            return
        }
        #endif
        try await engine.finishLoad(epoch, url: request.url, headers: request.headers, startSeconds: start)
    }

    private func seekSource(
        _ epoch: AetherAudioPlaybackController.LoadEpoch, to seconds: Double, generation: Int
    ) async throws {
        seekInEngine = (epoch, generation)
        defer { if seekInEngine?.generation == generation { seekInEngine = nil } }
        #if DEBUG
        if let seek = streamFixture?.seek {
            await seek()
            return
        }
        #endif
        try await engine.seek(to: seconds, epoch: epoch)
    }

    private func resetEngineAfterLoadFailure(ifCurrent generation: Int) {
        guard generation == loadGeneration else { return }
        clearLoadedParts()
        nowPlaying.detach()
    }

    /// Stops the engine and forgets the part it held and the one it was
    /// loading. The caller stops their server sessions.
    private func clearLoadedParts() {
        loadingStream = nil
        loadingEngineEpoch = nil
        activeEngineEpoch = nil
        engine.stop()
        engineState = .idle
        activeSession = nil
        activeAuthority = nil
        activeTrackIndex = nil
        activeTimeline = nil
    }

    private func startSession(
        for track: AudioPlaybackTrack,
        localTime: Double
    ) async throws -> StartedAudioSession {
        #if DEBUG
        if let streamFixture {
            var session = streamFixture.session
            session.position = localTime
            return StartedAudioSession(
                session: session, authority: streamFixture.authority, track: track,
                streamHeaders: [:], timeline: PlaybackTimelineMapper(directStartSeconds: localTime)
            )
        }
        #endif
        // Bind stream sessions to the owner captured when this book started
        // (never silently recapturing a replacement profile's credentials after
        // an async suspension) and confirm that owner is still current.
        guard let owner = playbackAuth,
              let profileId = owner.profileId,
              !profileId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PlaybackV3TerminalFailure(
                reason: "profile_required",
                message: "Select a profile before starting playback.", // i18n-ignore: English data (D44)
                retryable: false,
                displayMessage: AppLanguage.string(.playerErrorSelectProfile)
            )
        }
        guard await api.isCurrentOwner(owner) else {
            throw HTTPError.authorityChanged
        }

        // A running bandwidth probe stops so it cannot slow the start.
        BandwidthProbeScheduler.shared.playbackStarting()
        let snapshot = ApplePlaybackV3Capabilities.audiobookSnapshot()
        // A start refused because the server's playback installation changed
        // runs once more with the refreshed capability and a new attempt id.
        let (playbackAttemptId, authority, response) = try await PlaybackV3CapabilityGate.shared.withInstallationRefresh { capability in
            let authority = PlaybackV2SessionAuthority(owner: owner, installationID: capability.installationID)
            let playbackAttemptId = "apple-audio:\(UUID().uuidString.lowercased())"
            // Audiobook resume is a whole-item timeline stitched across files.
            // The server keeps session-local progress for liveness, while the
            // client owns durable resume/history through /sync/progress, so the
            // start sends progress_persistence "client".
            let request = PlaybackV3StartRequest(
                protocolVersion: PlaybackProtocolV3.version,
                clientFeatures: ApplePlaybackV3Capabilities.audiobookFeatures,
                fileId: track.fileId,
                profileId: profileId,
                playbackAttemptId: playbackAttemptId,
                qualityPreference: ApplePlaybackQuality.autoId,
                subtitleFidelityPreference: "preserve",
                progressPersistence: "client",
                startPosition: localTime.isFinite ? max(0, localTime) : 0,
                audioTrackId: nil,
                audioTrackIndex: nil,
                subtitleTrackId: nil,
                subtitleTrackIndex: nil,
                metered: false,
                bandwidthEstimateKbps: nil,
                bandwidthCapKbps: nil,
                clientCapabilities: snapshot.capabilities,
                clientPlaybackContext: snapshot.context
            )
            // Audiobooks play on the regular path from the saved address,
            // never over the direct path or the Local route, so a
            // Direct-only device does not play them.
            guard await !DirectConnections.shared.isDirectOnly(for: authority.owner) else {
                throw DirectOnlyUnavailable()
            }
            // One identical resend after a transport failure: the server
            // replays the attempt instead of starting it twice.
            let prepared = try await authority.prepareStart(request, transport: .fixed(.regular))
            // Another book or a close can cancel this start after the server
            // has opened its session; the shield then stops that session.
            let started = try await PlaybackCancellationShield.run {
                try await authority.send(prepared)
            } reclaim: { [self] abandoned in
                guard let sessionId = PlaybackSessionBridge.allocatedSessionId(in: abandoned.decision) else { return }
                await stopPlaybackSession(sessionId, authority: authority, reason: "audio start cancelled")
            }
            return (playbackAttemptId, authority, started.decision)
        }

        switch response.validatedForApple() {
        case .terminal(let terminal):
            Task {
                await PlaybackSessionBridge.reportTerminalStart(
                    playbackAttemptId: playbackAttemptId,
                    snapshot: snapshot,
                    terminal: terminal,
                    authority: authority
                )
            }
            throw PlaybackV3TerminalFailure(
                reason: terminal.reason,
                message: terminal.message,
                retryable: terminal.retryable
            )
        case .incompatible(let allocatedSessionId):
            if let allocatedSessionId {
                await stopPlaybackSession(allocatedSessionId, authority: authority, reason: "incompatible audio plan")
            }
            throw PlaybackV3TerminalFailure(
                reason: "invalid_playback_plan",
                message: "The server returned an incompatible protocol V3 playback plan.", // i18n-ignore: English data (D44)
                retryable: false,
                displayMessage: AppLanguage.string(.playerErrorIncompatiblePlan)
            )
        case .playable(let plan, let sessionId):
            guard response.serverFeatures.contains(
                PlaybackProtocolV3.headerAuthenticatedMediaFeature
            ) else {
                await stopPlaybackSession(sessionId, authority: authority, reason: "unauthenticated audio transport")
                throw PlaybackV3TerminalFailure(
                    reason: "server_upgrade_required",
                    message: "This server did not honor authenticated media transport for the playback plan.", // i18n-ignore: English data (D44)
                    retryable: false,
                    displayMessage: AppLanguage.string(.playerErrorUnauthenticatedTransport)
                )
            }
            let timeline: PlaybackTimelineMapper
            do {
                try ApplePlaybackV3PlanAdapter.validate(plan)
                timeline = try PlaybackTimelineMapper(validating: plan.timeline)
            } catch {
                await stopPlaybackSession(sessionId, authority: authority, reason: "invalid audio plan")
                throw error
            }
            guard let effectiveTrack = context?.tracks.first(where: {
                $0.fileId == plan.effectiveMediaFileId
            }), let effectiveVersion = effectiveTrack.version else {
                await stopPlaybackSession(sessionId, authority: authority, reason: "unavailable audiobook part")
                throw PlaybackV3TerminalFailure(
                    reason: "effective_file_unavailable",
                    message: "The server selected an unavailable audiobook part.", // i18n-ignore: English data (D44)
                    retryable: false,
                    displayMessage: AppLanguage.string(.audiobookErrorUnavailablePart)
                )
            }
            let session = ApplePlaybackV3PlanAdapter.playbackSession(
                plan: plan,
                sessionId: sessionId,
                selectedVersion: effectiveVersion,
                serverFeatures: response.serverFeatures
            )
            return StartedAudioSession(
                session: session,
                authority: authority,
                track: effectiveTrack,
                streamHeaders: plan.stream.headers,
                timeline: timeline
            )
        }
    }

    /// Tints the player from the preview cover while the session loads, so
    /// the background does not jump from the fallback once playback starts.
    private func loadPreviewPalette(posterUrl: String?, generation: Int) {
        Task { [weak self] in
            guard let sampled = await AudioCoverPaletteSampler.palette(for: posterUrl) else { return }
            guard let self, generation == self.startGeneration, self.context == nil else { return }
            self.palette = sampled
        }
    }

    private func loadPalette(posterUrl: String?) {
        let contentId = context?.contentId
        Task { [weak self] in
            guard let sampled = await AudioCoverPaletteSampler.palette(for: posterUrl) else { return }
            guard let self, self.context?.contentId == contentId else { return }
            self.palette = sampled
        }
    }

    private func requireCurrentLoad(_ generation: Int) throws {
        guard !Task.isCancelled, generation == loadGeneration, context != nil else {
            throw CancellationError()
        }
    }

    private func stopPlaybackSession(
        _ session: PlaybackSessionResponse,
        authority: PlaybackV2SessionAuthority,
        reason: String
    ) async {
        await stopPlaybackSession(session.sessionId, authority: authority, reason: reason)
    }

    private func stopPlaybackSession(
        _ sessionId: String,
        authority: PlaybackV2SessionAuthority,
        reason: String
    ) async {
        progressSequence.forget(sessionId)
        // In a task of its own: the start that opened the session may be the
        // one being cancelled, and a cancelled task sends nothing.
        await Task {
            #if DEBUG
            if let streamFixture {
                await streamFixture.stop(sessionId)
                return
            }
            #endif
            do {
                try await authority.stop(sessionId, finalSample: nil)
            } catch {
                logger.warning(
                    "stopPlayback failed for \(sessionId, privacy: .public) (\(reason, privacy: .public)): \(MediaLogRedactor.sanitize(error), privacy: .public)"
                )
            }
        }.value
    }

    private func handleEngineEvent(_ scopedEvent: AetherAudioPlaybackController.ScopedEvent) {
        let isLoadingEpoch = scopedEvent.epoch == loadingEngineEpoch
        let isActiveEpoch = scopedEvent.epoch == activeEngineEpoch
        guard isLoadingEpoch || isActiveEpoch else { return }
        switch scopedEvent.event {
        case .state(let state):
            let reachedEnd = isActiveEpoch && state == .ended && engineState != .ended
            engineState = state
            if reachedEnd {
                if pendingSeekTarget != nil {
                    deferredTrackEndEpoch = activeEngineEpoch
                } else {
                    let generation = loadGeneration
                    Task { [weak self] in
                        await self?.advanceAfterTrackEnd(expectedGeneration: generation)
                    }
                }
            }
            pushNowPlaying()
        case .time(let localTime):
            // A seek whose source failed still ends by reporting its target.
            if isActiveEpoch, scopedEvent.epoch != failedEngineEpoch, scopedEvent.epoch != seekInEngine?.epoch {
                handleEngineTime(localTime)
            }
        case .failure(let failure):
            if isActiveEpoch, let failure {
                failedEngineEpoch = scopedEvent.epoch
                handlePlaybackFailure(failure)
            }
        }
    }

    private func handlePlaybackFailure(_ failure: PlaybackErrorInfo) {
        let domain = failure.underlyingDomain ?? "AetherEngine.\(failure.kind.rawValue)"
        let error = NSError(
            domain: domain,
            code: failure.underlyingCode ?? 1,
            userInfo: [NSLocalizedDescriptionKey: failure.message]
        )
        handlePlaybackError(error)
    }

    private func handlePlaybackError(_ error: Error, streamOwner: CapturedOrdinaryRequestAuth? = nil) {
        directStop = error is DirectOnlyUnavailable
            ? DirectStop(context: context, position: currentTime, auth: streamOwner ?? playbackAuth, shouldPlay: requestedPlayback)
            : nil
        self.error = ErrorState(error)
        pushNowPlaying()
    }

    private func handleEngineTime(_ localTime: Double) {
        guard let context,
              let activeTrackIndex,
              let activeTimeline,
              let track = context.tracks.first(where: { $0.index == activeTrackIndex }) else { return }
        let candidate = clampGlobal(
            AudioPlaybackTimeline.globalTime(
                for: activeTimeline.sourcePosition(forPlayerTime: localTime),
                in: track
            )
        )
        switch AudioPlayheadTickFilter.evaluate(
            candidate: candidate,
            currentTime: currentTime,
            seekWindow: seekFilterWindow
        ) {
        case .ignore:
            return
        case .accept(let clearsSeekWindow):
            if clearsSeekWindow {
                clearSeekFilter()
            }
        }
        setPlayhead(candidate)
        evaluateEndOfChapterSleepBoundary()
        // A tick only advances the playhead, which the system extrapolates
        // from the published rate, so the coordinator republishes it at most
        // every couple of seconds. Transport changes still publish at once.
        nowPlaying.updatePlayhead(position: currentTime)
    }

    private func armSeekFilter(origin: Double, target: Double) {
        seekFilterTimeoutTask?.cancel()
        let window = AudioPlayheadTickFilter.SeekWindow(origin: origin, target: target)
        seekFilterWindow = window
        seekFilterTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.seekFilterTimeout)
            guard !Task.isCancelled, let self, self.seekFilterWindow == window else { return }
            self.clearSeekFilter()
        }
    }

    private func clearSeekFilter() {
        seekFilterWindow = nil
        seekFilterTimeoutTask?.cancel()
        seekFilterTimeoutTask = nil
    }

    /// Moves the playhead, replacing `currentChapter` only when the playhead
    /// lands in a different chapter.
    private func setPlayhead(_ globalTime: Double) {
        currentTime = globalTime
        let index = AudioPlaybackTimeline.chapterIndex(at: globalTime, in: chapters)
        if index != currentChapterIndex {
            currentChapterIndex = index
            // Now Playing names the chapter; republish when it changes.
            if context != nil { pushNowPlaying() }
        }
    }

    static func shouldRetryDeferredTrackEnd<Epoch: Equatable>(
        pendingSeekTarget: Double?,
        deferredTrackEndEpoch: Epoch?,
        activeEngineEpoch: Epoch?,
        isEnded: Bool
    ) -> Bool {
        guard pendingSeekTarget == nil,
              let deferredTrackEndEpoch,
              let activeEngineEpoch,
              deferredTrackEndEpoch == activeEngineEpoch else {
            return false
        }
        return isEnded
    }

    private func retryDeferredTrackEndIfNeeded() async {
        guard Self.shouldRetryDeferredTrackEnd(
            pendingSeekTarget: pendingSeekTarget,
            deferredTrackEndEpoch: deferredTrackEndEpoch,
            activeEngineEpoch: activeEngineEpoch,
            isEnded: engineState == .ended
        ) else {
            if deferredTrackEndEpoch != nil, deferredTrackEndEpoch != activeEngineEpoch {
                deferredTrackEndEpoch = nil
            }
            return
        }
        deferredTrackEndEpoch = nil
        await advanceAfterTrackEnd(expectedGeneration: loadGeneration)
    }

    private func advanceAfterTrackEnd(expectedGeneration: Int) async {
        // Yield to an in-flight explicit seek so EOF on the departing track
        // cannot cancel the user's seek or fire End-of-Chapter against it.
        // Record the ended epoch so a failed/canceled seek retries EOF if the
        // ended track is still installed.
        guard expectedGeneration == loadGeneration else { return }
        if pendingSeekTarget != nil {
            if let activeEngineEpoch {
                deferredTrackEndEpoch = activeEngineEpoch
            }
            return
        }
        deferredTrackEndEpoch = nil
        guard let context,
              let activeTrackIndex,
              let current = context.tracks.first(where: { $0.index == activeTrackIndex }) else { return }
        let nextStart = current.startOffsetSeconds + current.durationSeconds + 0.01
        var didTriggerEndOfChapterSleep = false
        if sleepTimer.isEndOfChapter, let targetID = sleepEndOfChapterID {
            let nextChapterID = AudioPlaybackTimeline.chapter(at: clampGlobal(nextStart), in: chapters)?.id
            if case .fire = AudioEndOfChapterSleepPolicy.evaluate(
                currentTime: clampGlobal(nextStart),
                currentChapterID: nextChapterID,
                targetChapterID: targetID,
                chapters: chapters,
                totalDuration: duration,
                playbackRate: playbackRate
            ) {
                sleepEndOfChapterID = nil
                // Triggers `pause()` (`requestedPlayback = false`), so loading
                // the successor track below leaves it paused and immediately
                // resumable at the next chapter when the listener presses Play.
                sleepTimer.triggerEndOfChapter()
                didTriggerEndOfChapterSleep = true
            }
        }
        if AudioPlaybackTimeline.trackIndex(at: nextStart, tracks: context.tracks) != activeTrackIndex,
           nextStart < duration {
            do {
                try await loadTrack(at: nextStart)
                self.error = nil
                if didTriggerEndOfChapterSleep {
                    await syncNow()
                }
            } catch is CancellationError {
                return
            } catch {
                handlePlaybackError(error)
            }
        } else {
            if sleepTimer.isEndOfChapter {
                cancelSleepTimer()
            }
            setPlayhead(duration)
            pushNowPlaying()
            await syncNow()
        }
    }

    private func startSyncLoop() {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { return }
                await self?.syncNow()
            }
        }
    }

    /// Two progress sinks, mirroring the web player: the playback session
    /// gets the file-local position (admin activity + session keepalive;
    /// never persisted because the session started with
    /// `disable_progress_persistence`), and `/sync/progress` gets the
    /// whole-book position that powers resume and Continue Listening.
    private func syncNow() async {
        guard let context, !streamProgressFinalized, !isAwaitingFirstPart else { return }
        // The whole-book sample is taken before any await, so a newer start
        // while the session sample is on the wire can't mix into it.
        let generation = startGeneration
        let contentId = context.contentId
        let position = currentTime
        let total = duration
        let sampledAt = Date()
        let scopeOwner = currentProgressScopeOwner()
        let auth = playbackAuth
        if let session = activeSession,
           let authority = activeAuthority,
           let activeTrackIndex,
           let track = context.tracks.first(where: { $0.index == activeTrackIndex }) {
            do {
                let sample = try PlaybackSequencedSample(
                    sequence: progressSequence.next(for: session.sessionId),
                    position: AudioPlaybackTimeline.localTime(for: currentTime, in: track),
                    isPaused: !isPlaying
                )
                _ = try await SiloAPI.shared.apiV2Client.updatePlaybackProgress(
                    sessionID: session.sessionId,
                    sample: sample,
                    installationID: authority.installationID,
                    auth: authority.owner
                )
            } catch {
                logger.warning(
                    "playback progress failed for session \(session.sessionId, privacy: .public): \(MediaLogRedactor.sanitize(error), privacy: .public)"
                )
            }
        }
        guard generation == startGeneration, !streamProgressFinalized, !Task.isCancelled else { return }
        submittedPosition = position
        await saveBookPosition(
            contentId: contentId,
            position: position,
            duration: total,
            sampledAt: sampledAt,
            scopeOwner: scopeOwner,
            auth: auth,
            label: "audiobook progress sync" // i18n-ignore: log label
        )
    }

    /// Uploads the whole-book position through `POST /api/v2/sync/progress`,
    /// the only durable resume point for an audiobook. Each call is a new
    /// write of the current position: a failed or unanswered upload is never
    /// re-sent, and the next periodic sync or close carries a fresh value.
    @discardableResult
    private func uploadBookPosition(contentId: String, position: Double, duration: Double,
                                    auth: CapturedOrdinaryRequestAuth?, eventTime: Date?, label: String) async -> Bool {
        #if DEBUG
        if let fixture = streamFixture, let save = fixture.savePosition {
            await save(position)
            return fixture.uploadSucceeded
        }
        #endif
        guard let auth, let item = SyncProgressItem(
            mediaItemId: contentId,
            position: position,
            duration: duration,
            forceOverwrite: eventTime == nil,
            updatedAt: eventTime
        ) else { return false }
        let outcome = await SiloAPI.shared.apiV2Client.syncProgress([item], auth: auth)
        if let failure = outcome.failureSummary {
            logger.warning(
                "\(label, privacy: .public) failed for \(contentId, privacy: .public) at \(position, privacy: .public): \(failure, privacy: .public)"
            )
            return false
        }
        return true
    }

    private func attachNowPlaying() {
        let handlers = AudioNowPlayingCoordinator.Handlers(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            isPaused: { [weak self] in !(self?.isPlaying ?? false) },
            seek: { [weak self] target in self?.seek(to: target) },
            skip: { [weak self] delta in self?.skip(by: delta) },
            setRate: { [weak self] rate in self?.setPlaybackRate(rate) }
        )
        if !isObservingSeekIntervals {
            isObservingSeekIntervals = true
            seekIntervalPreferences.observe(self) { [weak self] in
                self?.syncNowPlayingSkipIntervals()
            }
        }
        syncNowPlayingSkipIntervals()
        #if os(iOS) || os(tvOS)
        nowPlaying.attach(session: engine.audioNowPlayingSession, handlers: handlers)
        #else
        nowPlaying.attach(handlers: handlers)
        #endif
        pushNowPlaying()
    }

    private func syncNowPlayingSkipIntervals() {
        let pair = skipIntervals
        nowPlaying.setPreferredSkipIntervals(
            backward: Double(pair.backward),
            forward: Double(pair.forward)
        )
    }

    private func pushNowPlaying() {
        guard let context else { return }
        nowPlaying.update(
            title: context.title,
            artist: context.subtitle,
            // The chapter playing, as the phone's player shows it under the
            // author; "Audiobook" for a book without chapters.
            albumTitle: currentChapter?.displayTitle(locale: AppLanguage.formattingLocale)
                ?? AppLanguage.string(.audiobookPlayerLabel),
            duration: duration,
            position: currentTime,
            isPlaying: isPlaying,
            playbackRate: playbackRate,
            chapter: currentChapterIndex.map { (number: $0, count: chapters.count) }
        )
    }

    private func makeStreamRequest(
        session: PlaybackSessionResponse,
        additionalHeaders: [String: String]
    ) async -> StreamRequest? {
        #if DEBUG
        if let streamFixture {
            streamFixture.prepare()
            return StreamRequest(url: URL(fileURLWithPath: "/unused"), headers: [:], serverUrl: "",
                                 capturedAuth: streamFixture.authority.owner)
        }
        #endif
        let serverURL = await SiloAPI.shared.currentServerUrl()
        let accessToken = await SiloAPI.shared.currentAccessToken()
        return StreamRequest.resolve(
            rawURL: session.streamUrl,
            serverURL: serverURL,
            additionalHeaders: additionalHeaders,
            accessToken: accessToken,
            requiresHeaderAuthenticatedMedia: true
        )
    }

    private func resolvedURL(_ raw: String?) async -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        // A downloaded book's cover is a file on this device.
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") || raw.hasPrefix("file://") {
            return URL(string: raw)
        }
        let serverUrl = await SiloAPI.shared.currentServerUrl()
        guard !serverUrl.isEmpty else { return nil }
        let base = serverUrl.hasSuffix("/") ? String(serverUrl.dropLast()) : serverUrl
        let path = raw.hasPrefix("/") ? raw : "/\(raw)"
        return URL(string: base + path)
    }

    // MARK: - Downloaded books

    /// The session's download scope. A book started while the download store
    /// was still loading had none at start; it takes the scope once the store
    /// has loaded, and only a store of the profile playback started under.
    /// An explicit profile switch keeps the player going, so after one this
    /// stays nil (or no longer current) and nothing is recorded.
    private func currentProgressScopeOwner() -> DownloadManager.ProgressOwner? {
        if progressScopeOwner == nil,
           let scope = playbackDownloadScope,
           AccountScope.current == scope {
            progressScopeOwner = DownloadManager.shared.progressOwner(for: scope)
        }
        return progressScopeOwner
    }

    /// Saves the whole-book position sampled at `sampledAt`. A book that is
    /// downloaded now, in the still-loaded `scopeOwner` scope its playback
    /// started in, queues it while the server can't be reached (sent with
    /// that time, so the newest position wins), and when an upload gets no
    /// answer, so it isn't lost when the connection drops mid-book. Once the
    /// server is back, even a book opened offline uploads directly. A
    /// position older than the one already recorded is dropped.
    private func saveBookPosition(contentId: String, position: Double, duration: Double, sampledAt: Date,
                                  scopeOwner: DownloadManager.ProgressOwner?,
                                  auth: CapturedOrdinaryRequestAuth?, directInterruption: Bool = false, label: String) async {
        // Serialize whole-book writes per content ID so `closePlayback()` waits
        // for any in-flight periodic upload and no older sample can overwrite a
        // newer close save or a subsequent Mark as Finished mutation.
        let previous = inFlightPositionSaves[contentId]
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if let latest = self.latestDispatchedSample[contentId], latest > sampledAt { return }
            self.latestDispatchedSample[contentId] = sampledAt
            await self.performSaveBookPosition(
                contentId: contentId,
                position: position,
                duration: duration,
                sampledAt: sampledAt,
                scopeOwner: scopeOwner,
                auth: auth,
                directInterruption: directInterruption,
                label: label
            )
        }
        inFlightPositionSaves[contentId] = task
        await task.value
        if inFlightPositionSaves[contentId] == task {
            inFlightPositionSaves[contentId] = nil
        }
    }

    private func performSaveBookPosition(contentId: String, position: Double, duration: Double, sampledAt: Date,
                                         scopeOwner: DownloadManager.ProgressOwner?,
                                         auth: CapturedOrdinaryRequestAuth?, directInterruption: Bool, label: String) async {
        let completed = AudiobookProgress.isFinished(played: false, position: position, totalDuration: duration)
        let downloads = DownloadManager.shared
        // Decided at each save, so a download that finishes mid-book counts
        // from then on.
        var downloadOwner: DownloadManager.ProgressOwner?
        if let scopeOwner, downloads.isCurrent(scopeOwner),
           Self.playableDownload(contentId: contentId, in: downloads, scope: scopeOwner.accountScope) != nil {
            downloadOwner = scopeOwner
        }
        // Compared only with this device's own sample times, never with the
        // server's clock.
        func isLatest() -> Bool {
            if let latest = latestRecordedSample[contentId], latest > sampledAt { return false }
            latestRecordedSample[contentId] = sampledAt
            return true
        }
        func queue(_ owner: DownloadManager.ProgressOwner) {
            guard isLatest() else { return }
            downloads.recordOfflineProgress(mediaItemId: contentId, position: position, duration: duration,
                                            completed: completed, owner: owner, sampledAt: sampledAt,
                                            latchesCompleted: false)
        }
        func recordLocally(_ owner: DownloadManager.ProgressOwner) {
            guard isLatest() else { return }
            downloads.recordLocalProgress(mediaItemId: contentId, position: position, duration: duration,
                                          completed: completed, owner: owner, sampledAt: sampledAt,
                                          latchesCompleted: false)
            confirmedPlace?.isInDownload = true
        }
        // The server already has this place. While the book stands still,
        // sending it again could only replace a newer one from another device.
        let milliseconds = SyncProgressItem.milliseconds(position)
        if let confirmedPlace, confirmedPlace.milliseconds == milliseconds {
            // A download that finished since then doesn't have it yet.
            if let owner = downloadOwner, !confirmedPlace.isInDownload { recordLocally(owner) }
            return
        }
        confirmedPlace = nil
        let canUploadOnline = ConnectionMonitor.shared.isServerReachable
            && auth != nil
            && auth.map(Self.isAwaitingSignIn) != true
        if let owner = downloadOwner, !canUploadOnline {
            queue(owner)
            return
        }
        // Use the captured event time for a policy stop so a delayed final
        // write cannot force an older position over a newer one elsewhere.
        let uploaded = await uploadBookPosition(contentId: contentId, position: position, duration: duration,
                                                auth: auth, eventTime: directInterruption ? sampledAt : nil, label: label)
        if uploaded, !directInterruption {
            confirmedPlace = milliseconds.map { (milliseconds: $0, isInDownload: false) }
            if let auth, context?.contentId == contentId, playbackAuth?.sameCredentialIdentity(as: auth) == true {
                lastAcknowledgedPosition = position
            }
        }
        guard let owner = downloadOwner else { return }
        if uploaded { recordLocally(owner) } else { queue(owner) }
    }

    private static func isAwaitingSignIn(_ auth: CapturedOrdinaryRequestAuth) -> Bool {
        auth.credentialOwner != .temporary
            && auth.account.localAccountId == nil
            && (auth.accessToken?.isEmpty ?? true)
    }

    private func isPlaybackScopeStillCurrent(
        lookupScope: AccountScope?,
        expectedOwner: CredentialOwnerSnapshot?
    ) -> Bool {
        if let lookupScope {
            if AccountScope.current != lookupScope {
                return false
            }
            if expectedOwner == nil, api.temporaryOwnerSnapshot != nil {
                return false
            }
        }
        if let expectedOwner, api.ownerSnapshot != expectedOwner {
            return false
        }
        return true
    }

    static func downloadScope(
        expectedScope: AccountScope? = nil,
        auth: CapturedOrdinaryRequestAuth?
    ) -> AccountScope? {
        if let auth, auth.credentialOwner == .temporary { return nil }
        if let expectedScope {
            if let auth {
                guard auth.account.serverId == expectedScope.serverId,
                      auth.account.localAccountId == nil || auth.account.localAccountId == expectedScope.localAccountId,
                      auth.profileId == expectedScope.profileId else {
                    return nil
                }
            }
            return expectedScope
        }
        if let auth {
            if let localAccountId = auth.account.localAccountId {
                return AccountScope(
                    serverId: auth.account.serverId,
                    localAccountId: localAccountId,
                    profileId: auth.profileId
                )
            }
            // A persistent account awaiting re-sign-in leaves
            // `auth.account.localAccountId` nil while its selected local scope
            // remains active for offline downloads.
            if let current = AccountScope.current,
               current.serverId == auth.account.serverId,
               current.profileId == auth.profileId {
                return current
            }
            return nil
        }
        return AccountScope.current
    }

    /// The book's completed download, when its file can play: a single
    /// file, saved whole.
    private static func playableDownload(
        contentId: String,
        in downloads: DownloadManager,
        scope: AccountScope?
    ) -> DownloadRecord? {
        guard let record = downloads.record(forContentId: contentId, in: scope),
              record.isAudiobook, record.isPlayableOffline else { return nil }
        return record
    }

    /// The downloaded file for `track`, when the book's download holds that
    /// exact file and it is on disk.
    private func localFileURL(for track: AudioPlaybackTrack) -> URL? {
        #if DEBUG
        if streamFixture?.loadLocal != nil { return URL(fileURLWithPath: "/unused") }
        #endif
        guard let context, !unopenableLocalFileIds.contains(track.fileId),
              let scope = playbackDownloadScope,
              AccountScope.current == scope,
              let record = Self.playableDownload(
                contentId: context.contentId,
                in: DownloadManager.shared,
                scope: scope
              ),
              record.mediaFileId == String(track.fileId),
              let url = DownloadManager.shared.absoluteMediaURL(for: record),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// How long a start waits for listening done offline to reach the
    /// server before reading the server's resume point.
    private static let offlineProgressSyncWait: Duration = .seconds(3)

    /// The book from the server. Listening this device did offline is sent
    /// first, briefly, so the server can keep the newer of it and progress
    /// made elsewhere since; its resume point is then the reconciled one.
    /// When the server didn't apply it (refused, deferred, or not answered in
    /// time), the local resume point wins over the server's, which is older
    /// than this device's unsent listening.
    private func onlineContext(
        contentId: String,
        libraryId: Int?,
        hasDownload: Bool,
        scope: AccountScope?,
        auth: CapturedOrdinaryRequestAuth
    ) async throws -> AudiobookPlaybackContext {
        let downloads = DownloadManager.shared
        var localIsNewer = false
        if hasDownload, downloads.hasUnsentProgress(forMediaItemId: contentId) {
            let applied = await downloads.syncUnsentProgress(forMediaItemId: contentId,
                                                             waitingAtMost: Self.offlineProgressSyncWait)
            try Task.checkCancellation()
            localIsNewer = !applied
        }
        var detail = try await api.itemDetail(contentId: contentId, libraryId: libraryId, owner: auth)
        if localIsNewer, downloads.appliedProgressItemIds.contains(contentId) {
            // The send landed while the detail was on its way, which may have
            // read the server before it; read it again rather than let the
            // local position win over progress made elsewhere.
            detail = try await api.itemDetail(contentId: contentId, libraryId: libraryId, owner: auth)
            localIsNewer = false
        }
        guard let context = AudiobookPlaybackContext(detail: detail) else {
            throw APIError.unsupportedMedia(AppLanguage.string(.audiobookErrorNoPlayableTrack))
        }
        if let scope, AccountScope.current != scope {
            throw CancellationError()
        }
        if hasDownload { downloads.noteAudiobookAuthor(contentId: contentId, author: context.subtitle, in: scope) }
        if localIsNewer, let local = downloads.localProgress(forMediaItemId: contentId, in: scope) {
            return context.resuming(at: AudiobookProgress.playerStartPosition(local.position,
                                                                               totalDuration: context.totalDurationSeconds))
        }
        return context
    }

    /// The book from its download alone: the stored manifest describes the
    /// file, and the local resume point (kept newest-first with the
    /// server's) says where to pick up.
    private func offlineContext(for record: DownloadRecord, scope: AccountScope?) async throws -> AudiobookPlaybackContext {
        let downloads = DownloadManager.shared
        guard let scope, AccountScope.current == scope else {
            throw CancellationError()
        }
        guard let currentRecord = Self.playableDownload(contentId: record.contentId, in: downloads, scope: scope),
              currentRecord.id == record.id else {
            throw OfflinePlaybackError.downloadNotFound
        }
        let manifest = await downloads.loadManifest(for: currentRecord, in: scope)
        guard AccountScope.current == scope else {
            throw CancellationError()
        }
        guard let verifiedRecord = Self.playableDownload(contentId: record.contentId, in: downloads, scope: scope),
              verifiedRecord.id == currentRecord.id else {
            throw OfflinePlaybackError.downloadNotFound
        }
        guard let manifest,
              DownloadManager.holdsSameLocalFile(verifiedRecord, as: currentRecord),
              verifiedRecord.manifestFilename == currentRecord.manifestFilename else {
            throw OfflinePlaybackError.manifestUnavailable
        }
        let stored = downloads.localProgress(forMediaItemId: verifiedRecord.contentId, in: scope)?.position ?? 0
        guard let context = AudiobookPlaybackContext(
            download: verifiedRecord,
            manifest: manifest,
            posterUrl: downloads.posterImageURL(for: verifiedRecord, in: scope)?.absoluteString,
            resumePositionSeconds: 0
        ) else {
            throw APIError.unsupportedMedia(AppLanguage.string(.audiobookErrorNoPlayableTrack))
        }
        return context.resuming(at: AudiobookProgress.playerStartPosition(stored, totalDuration: context.totalDurationSeconds))
    }

    private func loadLocalSource(_ epoch: AetherAudioPlaybackController.LoadEpoch, url: URL, start: Double) async throws {
        #if DEBUG
        if let load = streamFixture?.loadLocal {
            load()
            return
        }
        #endif
        try await engine.finishLoad(epoch, url: url, headers: [:], startSeconds: start)
    }

    /// Loads a downloaded part from disk. There is no server session: the
    /// file's own timeline is the part's. Promotes it only once Aether has
    /// accepted the file, and retires the part's previous server session.
    private func loadLocalTrack(_ track: AudioPlaybackTrack, url: URL, localTime: Double, generation: Int) async throws {
        let priorSession = activeSession
        let priorAuthority = activeAuthority
        let timeline = PlaybackTimelineMapper(directStartSeconds: localTime)
        try requireCurrentLoad(generation)
        let engineEpoch = engine.beginLoad()
        loadingStream = nil
        loadingEngineEpoch = engineEpoch
        do {
            try await loadLocalSource(engineEpoch, url: url, start: timeline.aetherStartPosition)
            try requireCurrentLoad(generation)
            guard loadingEngineEpoch == engineEpoch, engine.activeLoadEpoch == engineEpoch else {
                throw CancellationError()
            }
        } catch {
            if engine.activeLoadEpoch == engineEpoch { engine.stop() }
            if loadingEngineEpoch == engineEpoch { loadingEngineEpoch = nil }
            // `beginLoad()` replaced the prior media, so its session can no
            // longer resume.
            if let priorSession, let priorAuthority {
                await stopPlaybackSession(priorSession, authority: priorAuthority,
                                          reason: "local audio load failed after replacing prior media")
            }
            resetEngineAfterLoadFailure(ifCurrent: generation)
            throw error
        }
        loadingEngineEpoch = nil
        activeEngineEpoch = engineEpoch
        activeSession = nil
        activeAuthority = nil
        activeTrackIndex = track.index
        activeTimeline = timeline
        if let priorSession, let priorAuthority {
            Task { [weak self] in
                await self?.stopPlaybackSession(priorSession, authority: priorAuthority,
                                                reason: "downloaded audio track committed")
            }
        }
    }

    /// A request cancelled because a newer start, seek or close took over.
    private static func isCancellation(_ error: Error) -> Bool {
        switch error {
        case is CancellationError, is APIv2OwnerChangedBeforeDispatch,
             HTTPError.requestIdentityChanged, HTTPError.authorityChanged:
            return true
        case let urlError as URLError where urlError.code == .cancelled:
            return true
        case HTTPError.network(let underlying as URLError, _) where underlying.code == .cancelled:
            return true
        default:
            return false
        }
    }

    private func clampGlobal(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(0, value), max(0, duration))
    }
}
