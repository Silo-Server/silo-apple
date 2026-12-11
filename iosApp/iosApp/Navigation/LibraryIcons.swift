import Foundation

/// SF Symbols for library media types. Every surface that shows a library
/// or a library type (the Mac and iPad sidebars, the iPhone library menu,
/// the Apple TV library cascade, and empty states) reads them from here.
enum LibraryIcon {
    static let movies = "film.stack"
    static let series = "tv"
    static let music = "music.note"
    static let audiobooks = "book.closed"
    static let books = "books.vertical"
    static let mixed = "square.stack.3d.up"
    static let generic = "rectangle.stack"
}

extension Library {
    /// The server's library kind, trimmed and lowercased once, as
    /// `SiloMediaType` compares it.
    private var normalizedKind: String {
        type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isMusicLibrary: Bool { normalizedKind == "music" }

    var isBookLibrary: Bool {
        switch normalizedKind {
        case "book", "books", "ebook", "ebooks": return true
        default: return false
        }
    }

    /// The library's media-type symbol. Mixed libraries match both the
    /// movie and series types, so they are checked first.
    var navigationIcon: String {
        if isMixedLibrary { return LibraryIcon.mixed }
        if isAudiobookLibrary { return LibraryIcon.audiobooks }
        if isSeriesLibrary { return LibraryIcon.series }
        if isMovieLibrary { return LibraryIcon.movies }
        if isMusicLibrary { return LibraryIcon.music }
        if isBookLibrary { return LibraryIcon.books }
        return LibraryIcon.generic
    }

    /// The symbol for a selected sidebar row. Only the stacked symbols
    /// (mixed and unknown kinds) fill; media-type symbols keep their outline
    /// so a selected row reads the same as the rest of its group.
    var selectedNavigationIcon: String {
        switch navigationIcon {
        case LibraryIcon.mixed, LibraryIcon.generic: return navigationIcon + ".fill"
        default: return navigationIcon
        }
    }
}
