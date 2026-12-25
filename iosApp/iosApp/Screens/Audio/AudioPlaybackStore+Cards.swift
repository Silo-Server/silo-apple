import Foundation

extension AudioPlaybackStore {
    /// Play on a card, wherever the card is. `TitleIdentity` says what the
    /// title plays: a movie or episode goes to `video`, a book to this
    /// player as one of its audiobooks. When the card doesn't name the
    /// audiobook, the book is read first; if that fails, or it has none to
    /// play, `openPage` shows the book instead, which says why.
    func play(
        _ title: TitleIdentity,
        named name: String,
        posterUrl: String?,
        libraryId: Int?,
        openPage: @escaping @MainActor () -> Void,
        video: () -> Void
    ) {
        func start(_ editionId: String) {
            play(
                contentId: editionId,
                libraryId: libraryId,
                preview: AudioPlaybackPreview(
                    contentId: editionId, title: name, subtitle: nil, posterUrl: posterUrl
                )
            )
        }
        switch title.playback {
        case .video: video()
        case .audiobook(let editionId): start(editionId)
        case .audiobookOfBook(let bookId):
            let scope = AccountScope.current
            let request = beginEditionLookup()
            Task {
                let editionId = try? await BookPlayback.editionId(ofBook: bookId, libraryId: libraryId)
                // Another Play, or another profile, came first.
                guard isCurrentEditionLookup(request), AccountScope.current == scope else { return }
                if let editionId { start(editionId) } else { openPage() }
            }
        case .none: openPage()
        }
    }
}
