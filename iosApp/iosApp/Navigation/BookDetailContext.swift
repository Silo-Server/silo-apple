import Foundation

/// The book that an edition's own address leads to, with that edition
/// selected. Links, notifications and downloads can still name an audiobook
/// or ebook by itself.
struct BookDetailContext: Hashable {
    let bookContentId: String
    let editionContentId: String

    init(bookContentId: String, editionContentId: String) {
        self.bookContentId = bookContentId
        self.editionContentId = editionContentId
    }

    init?(detail: ItemDetail) {
        guard SiloMediaType.isAudiobook(detail.type) || SiloMediaType.isEbook(detail.type),
              let book = detail.workId, !book.isEmpty, book != detail.contentId else { return nil }
        bookContentId = book
        editionContentId = detail.contentId
    }
}
