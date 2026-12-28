import Foundation

extension AudioPlaybackStore {
    /// Play on a card, wherever the card is. `TitleIdentity` says what the
    /// title plays: a movie or episode goes to `video`, a book to this
    /// player as one of its audiobooks. A title with nothing to play opens
    /// its page instead, which says why.
    func play(
        _ title: TitleIdentity,
        named name: String,
        posterUrl: String?,
        libraryId: Int?,
        openPage: () -> Void,
        video: () -> Void
    ) {
        switch title.playback {
        case .video: video()
        case .audiobook(let editionId):
            play(
                contentId: editionId,
                libraryId: libraryId,
                preview: AudioPlaybackPreview(
                    contentId: editionId, title: name, subtitle: nil, posterUrl: posterUrl
                )
            )
        case .none: openPage()
        }
    }

    #if os(iOS)
    /// Play on a CarPlay row: its audiobook, never the book's own ID.
    func start(_ row: CarPlayBookRow, expectedScope: AccountScope?) async -> AudioStartOutcome {
        await start(
            contentId: row.editionId,
            libraryId: row.libraryId,
            preview: AudioPlaybackPreview(
                contentId: row.editionId, title: row.title, subtitle: nil, posterUrl: row.artworkURL?.absoluteString
            ),
            expectedScope: expectedScope
        )
    }
    #endif
}
