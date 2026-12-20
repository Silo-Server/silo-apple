import Foundation

/// What the primary play control does. While this book is the active session
/// it follows the live player instead of the (stale) detail payload: it
/// reopens the player when playing, resumes and reopens it when paused, and
/// restarts the book once the session has reached the end. Otherwise it
/// plays, resumes or restarts as the page's presentation says.
enum AudiobookPrimaryTapDecision: Equatable {
    case showFullPlayer
    case resumeAndShowFullPlayer
    case startPlayback(restart: Bool)

    static func resolve(
        contentId: String,
        activeContentId: String?,
        isActivePlaying: Bool,
        activeCurrentTime: Double,
        activeDuration: Double,
        fallbackAction: BookDetailPresentation.PrimaryAction
    ) -> Self {
        if activeContentId == contentId {
            if isActivePlaying {
                return .showFullPlayer
            }
            // The session reached the end. Playing from there would stop
            // at once, so restart the book like the finished state does.
            if AudiobookProgress.isFinished(played: false, position: activeCurrentTime, totalDuration: activeDuration) {
                return .startPlayback(restart: true)
            }
            return .resumeAndShowFullPlayer
        }
        // Audiobooks resume where the listener left off without the movie
        // page's resume prompt; Start Over lives in the More menu. The
        // player picks the resume point: the server's, or this device's
        // newer one for a downloaded book whose listening hasn't reached the
        // server yet. The page's copy can be stale.
        switch fallbackAction {
        case .resume, .play:
            return .startPlayback(restart: false)
        case .playAgain:
            return .startPlayback(restart: true)
        }
    }

    @MainActor
    static func resolve(
        contentId: String,
        player: AudioPlayerViewModel,
        fallbackAction: BookDetailPresentation.PrimaryAction
    ) -> Self {
        resolve(
            contentId: contentId,
            activeContentId: player.context?.contentId,
            isActivePlaying: player.isPlaying,
            activeCurrentTime: player.currentTime,
            activeDuration: player.duration,
            fallbackAction: fallbackAction
        )
    }

    @MainActor
    func perform(
        audioStore: AudioPlaybackStore,
        startPlayback: (_ restart: Bool, _ startPosition: Double?) -> Void
    ) {
        switch self {
        case .showFullPlayer:
            audioStore.showFullPlayer()
        case .resumeAndShowFullPlayer:
            audioStore.player.play()
            audioStore.showFullPlayer()
        case .startPlayback(let restart):
            startPlayback(restart, nil)
        }
    }
}
