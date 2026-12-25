import Foundation

/// Which ID a request about a title names. A book has two kinds: its own, and
/// one for each edition. The server refuses to play, download or save progress
/// for a book, and keeps favorites, the watchlist, ratings and collections on
/// it. Every caller asks here instead of taking a card's `contentId`.
///
/// | Card | `contentId` | also carries |
/// | --- | --- | --- |
/// | A book | the book | `playContentId`, the edition to open |
/// | A Continue Listening card, an edition's own page | the edition | `workId`, its book |
/// | Everything else | the title | |
///
/// `TitlePlayback` is the only way from a card to a player.
struct TitleIdentity: Hashable {
    let type: String
    let contentId: String
    var workId: String? = nil
    var playContentId: String? = nil
    var book: BookCard? = nil

    /// The page a card opens: an edition opens its book.
    var pageId: String { workId ?? contentId }

    /// The edition that page opens with, when the card is one.
    var pageEditionId: String? { workId == nil ? nil : contentId }

    /// Favorites, watchlist, rating, Not Interested and collections.
    var personalId: String { workId ?? contentId }

    /// Finished, from a card. On a book the server marks the edition its Play
    /// button opens; a Continue Listening card marks the edition it shows.
    var finishedId: String { contentId }

    /// The download a card stands for: a book's is its audiobook's.
    var downloadId: String {
        if case .audiobook(let editionId) = playback { editionId } else { contentId }
    }

    var playback: TitlePlayback {
        if SiloMediaType.isBook(type) {
            guard book?.formats.contains(.audiobook) ?? true else { return .none }
            // The card can name an ebook, when that was used last. Only the
            // book's page says which audiobook to play then.
            guard book?.format == .audiobook, let playContentId, !playContentId.isEmpty,
                  playContentId != contentId else { return .audiobookOfBook(bookId: contentId) }
            return .audiobook(editionId: playContentId)
        }
        if SiloMediaType.isAudiobook(type) { return .audiobook(editionId: contentId) }
        return SiloMediaType.isVideo(type) ? .video(contentId: contentId) : .none
    }

    /// Whether the apps can open the title at all. None reads ebooks.
    var isOpenable: Bool {
        if SiloMediaType.isBook(type) { return playback != .none }
        return !SiloMediaType.isEbook(type)
    }
}

/// What Play does on a title, with the ID the player takes.
enum TitlePlayback: Hashable {
    /// A movie or episode, for the video player.
    case video(contentId: String)
    /// An edition, for the audiobook player.
    case audiobook(editionId: String)
    /// A book whose card doesn't name its audiobook. `BookPlayback` reads the
    /// book first; its ID never goes to a player.
    case audiobookOfBook(bookId: String)
    /// A series, a season, or a book the apps can't play.
    case none
}

extension SectionItem {
    var identity: TitleIdentity {
        TitleIdentity(type: type, contentId: contentId, workId: workId, playContentId: playContentId, book: book)
    }
}

extension BrowseItem {
    var identity: TitleIdentity {
        TitleIdentity(type: type, contentId: contentId, workId: workId, playContentId: playContentId, book: book)
    }
}

enum BookPlaybackError: Error {
    /// The book has no audiobook the profile can play.
    case noAudiobook
}

/// Finds the audiobook to play for a book whose card doesn't name it.
enum BookPlayback {
    static func editionId(
        ofBook bookId: String,
        libraryId: Int?,
        fetchDetail: (_ contentId: String, _ libraryId: Int?) async throws -> ItemDetail = {
            try await SiloAPI.shared.itemDetail(contentId: $0, libraryId: $1)
        }
    ) async throws -> String {
        let detail = try await fetchDetail(bookId, libraryId)
        guard let edition = detail.audiobookToPlay else { throw BookPlaybackError.noAudiobook }
        return edition
    }
}

extension ItemDetail {
    /// The audiobook edition that Play opens for this item: the one the
    /// server names among a book's playable ones, or the item itself when it
    /// is an edition. Nil when there is none, never the book's own ID.
    var audiobookToPlay: String? {
        if SiloMediaType.isBook(type) {
            guard let edition = book?.shownAudiobook(preferring: nil), !edition.files.isEmpty else { return nil }
            return edition.contentId
        }
        return SiloMediaType.isAudiobook(type) ? contentId : nil
    }
}
