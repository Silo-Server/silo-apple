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

    /// The book in an answer's `work_id`. A server without books sends a
    /// `work_title` with it: there it links editions and is no item, so
    /// nothing may open it or put it in a list.
    static func bookId(workId: String?, workTitle: String?) -> String? {
        workTitle == nil ? workId : nil
    }

    /// The page a card opens: an edition opens its book.
    var pageId: String { workId ?? contentId }

    /// The edition that page opens with, when the card is one.
    var pageEditionId: String? { workId == nil ? nil : contentId }

    /// Favorites, watchlist, rating, Not Interested and collections.
    var personalId: String { workId ?? contentId }

    /// What a card's Finished stands for: on a book the recording the app
    /// would play. Nil without one, and the card then offers no Finished.
    var finishedId: String? {
        guard SiloMediaType.isBook(type) else { return contentId }
        guard case .audiobook(let editionId) = playback else { return nil }
        return editionId
    }

    /// What a card in `libraryId` names when it is marked finished or not.
    ///
    /// A book is marked by its recording, because the server would choose the
    /// edition its Play button opens, which can be an ebook. Its card shows
    /// Finished when any edition is, so taking that away names the book and
    /// clears them all.
    func finishedTarget(_ finished: Bool, in libraryId: Int? = nil) -> FinishedTarget? {
        guard let finishedId else { return nil }
        guard !finished, SiloMediaType.isBook(type) else { return FinishedTarget(contentId: finishedId) }
        return FinishedTarget(contentId: contentId, bookLibraryId: libraryId)
    }

    /// Also invalidate the book page when a recording changes.
    var finishedBookId: String? { SiloMediaType.isBook(type) ? contentId : workId }

    /// The download a card stands for: a book's is its audiobook's.
    var downloadId: String {
        if case .audiobook(let editionId) = playback { editionId } else { contentId }
    }

    var playback: TitlePlayback {
        if SiloMediaType.isBook(type) {
            // The card opens an ebook, when that was used last, and names the
            // audiobook beside it.
            let editionId = book?.format == .audiobook ? playContentId : book?.audiobook?.contentId
            guard let editionId, !editionId.isEmpty, editionId != contentId else { return .none }
            return .audiobook(editionId: editionId)
        }
        if SiloMediaType.isAudiobook(type) { return .audiobook(editionId: contentId) }
        return SiloMediaType.isVideo(type) ? .video(contentId: contentId) : .none
    }

    /// Whether the apps can open the title at all. None reads ebooks. The page
    /// of a book whose audiobook has no file says so.
    var isOpenable: Bool {
        if SiloMediaType.isBook(type) { return book?.formats.contains(.audiobook) ?? true }
        return !SiloMediaType.isEbook(type)
    }
}

/// The item a Finished mark goes to.
struct FinishedTarget: Hashable {
    let contentId: String
    /// The library a book's card is in. Only with a book's own ID: a server
    /// without books refuses the parameter.
    var bookLibraryId: Int? = nil
}

/// What Play does on a title, with the ID the player takes.
enum TitlePlayback: Hashable {
    /// A movie or episode, for the video player.
    case video(contentId: String)
    /// An edition, for the audiobook player.
    case audiobook(editionId: String)
    /// A series, a season, or a book whose card names no audiobook to play.
    /// Such a title opens its page.
    case none
}

extension SectionItem {
    var identity: TitleIdentity {
        TitleIdentity(type: type, contentId: contentId,
                      workId: TitleIdentity.bookId(workId: workId, workTitle: workTitle),
                      playContentId: playContentId, book: book)
    }
}

extension BrowseItem {
    var identity: TitleIdentity {
        TitleIdentity(type: type, contentId: contentId,
                      workId: TitleIdentity.bookId(workId: workId, workTitle: workTitle),
                      playContentId: playContentId, book: book)
    }
}

/// What a Play link opens. It names an item without its type, which only the
/// server or a download can tell.
enum PlayLinkTarget: Equatable {
    /// Goes to the audiobook player.
    case audiobook(editionId: String)
    /// A book without an audiobook to play.
    case page
    /// Goes to the video player.
    case video
    /// The server didn't say what it is, and nothing is downloaded for it.
    case failure(ErrorState)

    /// `download` is what this device can play for the link
    /// (`DownloadManager.record(forPlayLink:)`).
    init(detail: Result<ItemDetail, Error>, download: DownloadRecord?) {
        switch detail {
        case .success(let detail) where detail.isBookPage:
            self = detail.audiobookToPlay.map { .audiobook(editionId: $0) } ?? .page
        case .success:
            self = .video
        case .failure(let error):
            guard let download, download.isPlayableOffline else {
                self = .failure(ErrorState(error))
                return
            }
            self = download.isAudiobook ? .audiobook(editionId: download.contentId) : .video
        }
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
