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

    /// Resolves the canonical SF Symbol from a raw server library `type` string
    /// (used both by `Library.navigationIcon` and views that only carry a
    /// `libraryType` string such as `TVLibraryGridView`).
    static func forMediaType(_ rawType: String) -> String {
        let kind = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if SiloMediaType.isMixedLibrary(kind) { return mixed }
        if SiloMediaType.isAudiobookLibrary(kind) { return audiobooks }
        if SiloMediaType.isSeries(kind) { return series }
        if SiloMediaType.isMovieLibrary(kind) { return movies }
        if kind == "music" { return music }
        switch kind {
        case "book", "books", "ebook", "ebooks": return books
        default: return generic
        }
    }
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
        LibraryIcon.forMediaType(type)
    }

    /// The filled symbol, for lists whose other icons are filled. Every kind
    /// but music has one.
    var filledNavigationIcon: String {
        isMusicLibrary ? navigationIcon : navigationIcon + ".fill"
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
