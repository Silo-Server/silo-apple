import Foundation
#if os(iOS)
import UIKit
#endif

@Observable
@MainActor
final class AudioPlaybackStore {
    #if os(iOS)
    /// The app's one audiobook player on iPhone and iPad. The phone UI and
    /// CarPlay share it and it outlives both, so a book started in the car
    /// keeps playing when the phone app opens, and the reverse.
    static let shared = AudioPlaybackStore(tracksBackgroundAwayInterval: true)
    #endif

    let player: AudioPlayerViewModel
    /// Whether the phone UI shows the full player. CarPlay never sets it.
    var isShowingFullPlayer = false
    private var lastRequest: AudioPlaybackRequest?
    private var playbackTask: Task<AudioStartOutcome, Never>?
    private var playbackTaskSequence = 0
    private(set) var isSwitchingToAutomatic = false
    #if os(iOS)
    @ObservationIgnored private var wasPlayingForAwayTracking = false
    #endif

    init(player: AudioPlayerViewModel? = nil, tracksBackgroundAwayInterval: Bool = false) {
        self.player = player ?? AudioPlayerViewModel()
        self.player.onDirectStop = { [weak self] playPressed in
            guard let self, let stop = self.player.directStop else { return }
            self.showFullPlayer()
            // Play after the listener already chose Automatic in Settings
            // can resume immediately. Play alone never changes the setting.
            if playPressed, self.canRetryDirectStop(stop), DirectConnections.shared.connectionPath == .automatic {
                self.retryDirectStop(stop, switchToAutomatic: false)
            }
        }
        #if os(iOS)
        // CarPlay offers this book again when the server has nothing to list.
        self.player.onStarted = { context, auth in
            LastPlayedAudiobookStore.record(context, startedAs: auth)
        }
        if tracksBackgroundAwayInterval {
            observePlaybackForAwayInterval()
        }
        #else
        _ = tracksBackgroundAwayInterval
        #endif
    }

    /// `preview` is what the caller already knows about the book (title,
    /// author, cover). The full player shows it immediately while the
    /// session starts instead of opening on a blank loading screen.
    func play(
        contentId: String,
        restart: Bool = false,
        startPosition: Double? = nil,
        libraryId: Int? = nil,
        preview: AudioPlaybackPreview? = nil
    ) {
        let expectedOwner = player.temporaryOwnerSnapshot
        #if os(tvOS)
        if player.usesSharedAPI {
            let publishedGeneration = RemotePlaybackIdentityManager.shared.activeIdentity?.generationID
            guard publishedGeneration == expectedOwner?.credentialGenerationID else { return }
        }
        #endif
        let expectedScope: AccountScope? = expectedOwner == nil ? AccountScope.current : nil
        let request = AudioPlaybackRequest(
            contentId: contentId,
            restart: restart,
            startPosition: startPosition,
            libraryId: libraryId,
            preview: preview,
            expectedScope: expectedScope,
            expectedOwner: expectedOwner
        )
        lastRequest = request
        isShowingFullPlayer = true
        _ = startRequest(request)
    }

    /// Starts a book without presenting the phone's full player, and returns
    /// once it plays, fails, or a newer start or a close takes over.
    func start(
        contentId: String,
        restart: Bool = false,
        libraryId: Int? = nil,
        preview: AudioPlaybackPreview? = nil,
        expectedScope: AccountScope? = nil,
        expectedOwner: CredentialOwnerSnapshot? = nil
    ) async -> AudioStartOutcome {
        let request = AudioPlaybackRequest(
            contentId: contentId,
            restart: restart,
            startPosition: nil,
            libraryId: libraryId,
            preview: preview,
            expectedScope: expectedScope,
            expectedOwner: expectedOwner
        )
        lastRequest = request
        let task = startRequest(request)
        return await task.value
    }

    /// Restarts `contentId` from the beginning while preserving the active
    /// request's library scope, owner scope, and preview artwork when available.
    func restart(contentId: String) async -> AudioStartOutcome {
        let matching = lastRequest?.contentId == contentId ? lastRequest : nil
        let preview = matching?.preview ?? player.context.flatMap { context in
            context.contentId == contentId
                ? AudioPlaybackPreview(
                    contentId: context.contentId,
                    title: context.title,
                    subtitle: context.subtitle,
                    posterUrl: context.posterUrl
                )
                : nil
        }
        let ownerScope = matching?.expectedScope
            ?? player.activeDownloadScope
            ?? player.activePlaybackAuth.flatMap { auth -> AccountScope? in
                guard auth.credentialOwner != .temporary,
                      let localAccountId = auth.account.localAccountId else { return nil }
                return AccountScope(
                    serverId: auth.account.serverId,
                    localAccountId: localAccountId,
                    profileId: auth.profileId
                )
            }
        let ownerSnapshot = matching?.expectedOwner ?? (player.activePlaybackAuth?.credentialOwner == .temporary
            ? player.activePlaybackAuth.map {
                CredentialOwnerSnapshot(
                    credentialGenerationID: $0.account.credentialGenerationID,
                    profileId: $0.profileId
                )
            }
            : nil)
        return await start(
            contentId: contentId,
            restart: true,
            libraryId: matching?.libraryId,
            preview: preview,
            expectedScope: ownerScope,
            expectedOwner: ownerSnapshot
        )
    }

    /// True while playback is active, starting, queued to start, or finishing
    /// an asynchronous close teardown (`saveBookPosition` / `stopPlaybackSession`).
    var hasActiveOrPendingPlayback: Bool {
        playbackTask != nil || player.hasActiveSession || player.isLoading || player.hasPendingClose
    }

    /// Dismisses any presented phone full player and closes the active
    /// playback session. Cancels any queued start task first so it cannot
    /// begin playback after `close()`.
    func close() async {
        playbackTaskSequence += 1
        playbackTask?.cancel()
        playbackTask = nil
        isSwitchingToAutomatic = false
        dismissFullPlayer()
        await player.close()
    }

    /// Try Again. A book that stopped part way continues from there, even when
    /// it was begun with Start Over or from a chapter, unless the server has
    /// a newer place from another device by then. A book that never started
    /// repeats the original request.
    func retryLastRequest() {
        guard var request = lastRequest else { return }
        if player.context?.contentId == request.contentId {
            request.restart = false
            request.startPosition = nil
            request.stopped = player.stoppedSample()
            lastRequest = request
        }
        _ = startRequest(request)
    }

    /// Use the same test for displaying and accepting a recovery action.
    func canRetryDirectStop(_ stop: AudioPlayerViewModel.DirectStop) -> Bool {
        lastRequest?.contentId == stop.contentId && player.canRecover(stop)
    }

    /// Keep the original library, but resume from the interruption, even
    /// when the original command was Start Over or a chapter selection.
    @discardableResult
    func retryDirectStop(
        _ stop: AudioPlayerViewModel.DirectStop, switchToAutomatic: Bool
    ) -> Task<AudioStartOutcome, Never>? {
        guard playbackTask == nil, isShowingFullPlayer, player.directStop === stop else { return nil }
        guard canRetryDirectStop(stop), let previous = lastRequest else {
            dismissFullPlayer()
            return nil
        }
        let request = AudioPlaybackRequest(
            contentId: stop.contentId, restart: false, startPosition: stop.position,
            libraryId: previous.libraryId, preview: previous.preview,
            expectedScope: stop.scope, expectedOwner: nil
        )
        return startRequest(request, recovering: stop, switchToAutomatic: switchToAutomatic)
    }

    @discardableResult
    private func startRequest(
        _ request: AudioPlaybackRequest,
        recovering stop: AudioPlayerViewModel.DirectStop? = nil,
        switchToAutomatic: Bool = false
    ) -> Task<AudioStartOutcome, Never> {
        playbackTask?.cancel()
        playbackTaskSequence += 1
        let sequence = playbackTaskSequence
        isSwitchingToAutomatic = switchToAutomatic
        let task = Task { [weak self] () -> AudioStartOutcome in
            guard let self else { return .superseded }
            defer {
                if self.playbackTaskSequence == sequence {
                    self.playbackTask = nil
                    self.isSwitchingToAutomatic = false
                }
            }
            if let stop {
                // A close or a different start may overtake enrollment. An
                // outgoing book must never change another account's path.
                guard !Task.isCancelled, self.player.canRecover(stop) else { return .superseded }
                if switchToAutomatic {
                    await DirectConnections.shared.setConnectionPath(.automatic)
                }
                guard !Task.isCancelled, self.isShowingFullPlayer, self.player.canRecover(stop),
                      DirectConnections.shared.connectionPath == .automatic else { return .superseded }
                self.lastRequest = request
            }
            let outcome = await self.player.start(
                contentId: request.contentId,
                restart: request.restart,
                startPosition: request.startPosition,
                libraryId: request.libraryId,
                preview: request.preview,
                expectedScope: request.expectedScope,
                expectedOwner: request.expectedOwner,
                recovering: stop,
                retrying: request.stopped
            )
            if outcome == .superseded,
               self.playbackTaskSequence == sequence,
               !self.player.hasActiveSession {
                self.dismissFullPlayer()
            }
            return outcome
        }
        playbackTask = task
        return task
    }

    func showFullPlayer() {
        guard player.hasActiveSession else { return }
        isShowingFullPlayer = true
    }

    func dismissFullPlayer() {
        if isSwitchingToAutomatic, player.directStop != nil { playbackTask?.cancel() }
        isShowingFullPlayer = false
    }

    #if os(iOS)
    /// Keeps the profile's away-timeout clock accurate even when CarPlay
    /// launched the process without a phone window and disconnected while
    /// audio kept playing: once playback stops with neither CarPlay nor an
    /// active phone window open, the away interval begins.
    private func observePlaybackForAwayInterval() {
        let playing = withObservationTracking {
            player.isPlaying
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePlaybackForAwayInterval() }
        }
        let wasPlaying = wasPlayingForAwayTracking
        wasPlayingForAwayTracking = playing
        // Here and not in a view: CarPlay can start a book on a locked phone.
        if playing {
            LiveTVStore.shared.stream.stop()
            AirPlayPlayback.shared.stop()
        }
        guard AuthService.shared.profileId != nil else { return }
        if playing {
            ProfileLaunchPreferences.shared.holdAwayInterval()
        } else if wasPlaying, !SessionBootstrap.shared.isCarPlayAuthenticated,
                  !ProfileLaunchPreferences.isAppOnScreen {
            ProfileLaunchPreferences.shared.markBackgrounded(at: .now)
        }
    }
    #endif
}

/// How a request to start a book ended.
enum AudioStartOutcome: Equatable {
    /// Playback started under the player's `sessionGeneration`.
    case playing(sessionGeneration: Int)
    case failed(ErrorState)
    /// A newer start or a close took the player over first.
    case superseded
}

private struct AudioPlaybackRequest {
    let contentId: String
    var restart: Bool
    var startPosition: Double?
    let libraryId: Int?
    let preview: AudioPlaybackPreview?
    let expectedScope: AccountScope?
    let expectedOwner: CredentialOwnerSnapshot?
    /// Where the book stopped, when this repeats a request that had played.
    var stopped: AudiobookInterruption.Sample?
}

/// Book metadata a caller already has on screen, shown by the full player
/// while a new session loads.
struct AudioPlaybackPreview: Equatable {
    let contentId: String
    let title: String
    let subtitle: String?
    let posterUrl: String?
}
