import Foundation

@Observable
@MainActor
final class AudioPlaybackStore {
    #if os(iOS)
    /// The app's one audiobook player on iPhone and iPad. The phone UI and
    /// CarPlay share it and it outlives both, so a book started in the car
    /// keeps playing when the phone app opens, and the reverse.
    static let shared = AudioPlaybackStore()
    #endif

    let player = AudioPlayerViewModel()
    /// Whether the phone UI shows the full player. CarPlay never sets it.
    var isShowingFullPlayer = false
    private var lastRequest: AudioPlaybackRequest?
    private var playbackTask: Task<AudioStartOutcome, Never>?

    init() {
        #if os(iOS)
        // CarPlay offers this book again when the server has nothing to list.
        player.onStarted = { context, auth in
            LastPlayedAudiobookStore.record(context, startedAs: auth)
        }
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
        lastRequest = AudioPlaybackRequest(
            contentId: contentId,
            restart: restart,
            startPosition: startPosition,
            libraryId: libraryId,
            preview: preview
        )
        isShowingFullPlayer = true
        startLastRequest()
    }

    /// Starts a book without presenting the phone's full player, and returns
    /// once it plays, fails, or a newer start or a close takes over.
    func start(
        contentId: String,
        restart: Bool = false,
        libraryId: Int? = nil,
        preview: AudioPlaybackPreview? = nil
    ) async -> AudioStartOutcome {
        lastRequest = AudioPlaybackRequest(
            contentId: contentId,
            restart: restart,
            startPosition: nil,
            libraryId: libraryId,
            preview: preview
        )
        guard let task = startLastRequest() else { return .superseded }
        return await task.value
    }

    func retryLastRequest() {
        startLastRequest()
    }

    @discardableResult
    private func startLastRequest() -> Task<AudioStartOutcome, Never>? {
        guard let lastRequest else { return nil }
        playbackTask?.cancel()
        let task = Task {
            await player.start(
                contentId: lastRequest.contentId,
                restart: lastRequest.restart,
                startPosition: lastRequest.startPosition,
                libraryId: lastRequest.libraryId,
                preview: lastRequest.preview
            )
        }
        playbackTask = task
        return task
    }

    func showFullPlayer() {
        guard player.hasActiveSession else { return }
        isShowingFullPlayer = true
    }

    func dismissFullPlayer() {
        isShowingFullPlayer = false
    }
}

/// How a request to start a book ended.
enum AudioStartOutcome: Equatable {
    case playing
    case failed(ErrorState)
    /// A newer start or a close took the player over first.
    case superseded
}

private struct AudioPlaybackRequest {
    let contentId: String
    let restart: Bool
    let startPosition: Double?
    let libraryId: Int?
    let preview: AudioPlaybackPreview?
}

/// Book metadata a caller already has on screen, shown by the full player
/// while a new session loads.
struct AudioPlaybackPreview: Equatable {
    let contentId: String
    let title: String
    let subtitle: String?
    let posterUrl: String?
}
