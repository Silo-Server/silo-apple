import Foundation

/// A navigation constraint, independent of optional user-selected filter facets.
/// The raw value is the `type` a list request sends with it.
enum LibraryMediaScope: String, Hashable {
    /// The Movies and Shows views of a mixed library.
    case movie, series
    /// The collections of a Books library, which can also hold ebooks and
    /// books of other libraries.
    case audiobook

    /// What a collection opened from `library` shows: its audiobooks in a
    /// Books library, else what the library's view is narrowed to.
    static func ofCollections(in library: Library, view: LibraryMediaScope?) -> LibraryMediaScope? {
        library.isAudiobookLibrary ? .audiobook : view
    }

    /// The library that cards of a scoped collection open in. A movie or
    /// show opens unscoped, as on the web. A book's page and player keep the
    /// library, so its recordings are the library's own.
    func cardLibraryId(_ libraryId: Int) -> Int? {
        self == .audiobook ? libraryId : nil
    }

    /// Match the same video types as saved lists, Home and direct playback.
    func contains(_ type: String) -> Bool {
        switch self {
        case .movie:
            return SiloMediaType.isMovieLibrary(type)
        case .series:
            return SiloMediaType.isSeries(type) || SiloMediaType.isEpisode(type)
        case .audiobook:
            return SiloMediaType.isAudiobook(type) || SiloMediaType.isBook(type)
        }
    }

    func section(_ original: ResolvedSection, items: [SectionItem]) -> ResolvedSection {
        ResolvedSection(id: original.id, sectionType: original.sectionType, title: original.title,
                        featured: original.featured, itemLimit: original.itemLimit, totalCount: nil,
                        isCustom: original.isCustom, customized: original.customized, items: items,
                        titleKey: original.titleKey, titleArgs: original.titleArgs,
                        collections: original.collections)
    }

    /// Overlap at most three shelves, preserving layout order and each shelf's cursor chain.
    func refillSections<Cursor>(
        _ originals: [ResolvedSection],
        loadPage: @escaping @Sendable (ResolvedSection, Cursor?) async throws -> LibraryScopedPage<Cursor>
    ) async throws -> [(section: ResolvedSection, incomplete: Bool)] {
        let refillAt: @Sendable (Int) async throws -> (Int, ResolvedSection, Bool) = { index in
            let result = try await refill(originals[index]) { cursor in
                try await loadPage(originals[index], cursor)
            }
            return (index, result.section, result.incomplete)
        }
        return try await withThrowingTaskGroup(of: (Int, ResolvedSection, Bool).self) { group in
            var nextIndex = min(3, originals.count)
            for index in 0..<nextIndex {
                group.addTask { try await refillAt(index) }
            }
            var results = originals.map { (section: $0, incomplete: false) }
            while let (index, section, incomplete) = try await group.next() {
                results[index] = (section, incomplete)
                try Task.checkCancellation()
                if nextIndex < originals.count {
                    let index = nextIndex
                    nextIndex += 1
                    group.addTask { try await refillAt(index) }
                }
            }
            return results
        }
    }

    /// Section queries reject type overlays. Preserve source order while filling a typed shelf.
    func refill<Cursor>(
        _ original: ResolvedSection,
        loadPage: (Cursor?) async throws -> LibraryScopedPage<Cursor>
    ) async throws -> (section: ResolvedSection, incomplete: Bool) {
        // A row of collections has no titles to narrow or page; it shows the
        // collections the server listed for this library.
        if original.holdsCollections { return (original, false) }
        let initial = original.items.filter { contains($0.type) }
        let target = min(100, original.itemLimit.flatMap { $0 > 0 ? $0 : nil } ?? max(20, original.items.count))
        func result(_ items: [SectionItem], incomplete: Bool = false) -> (ResolvedSection, Bool) {
            (section(original, items: Array(items.prefix(target))), incomplete)
        }
        // Only a full scoped slice skips the refill. The inline `total_count`
        // is not an exhaustion signal: bounded shelves such as Recently Added
        // report `len(items)` after their LIMIT, so 20 inline movies can hide
        // older series that the section source still pages.
        if initial.count >= target { return result(initial) }
        // A profile override (or a profile-added row) can change what the row
        // shows, but the section catalog source pages the admin definition.
        // Keep the row's own scoped items rather than publish another row's,
        // and flag them incomplete unless the inline window proves the server
        // ran out: fewer items than the shelf holds and no larger total.
        if original.customized == true || original.isCustom == true {
            let inlineIsExhaustive = original.items.count < target
                && (original.totalCount ?? 0) <= original.items.count
            return result(initial, incomplete: !inlineIsExhaustive)
        }
        let originals = Dictionary(original.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var visible: [SectionItem] = []
        var seen = Set<String>()
        var originalSnapshotIsValid = true
        var cursor: Cursor?
        for _ in 0..<8 {
            try Task.checkCancellation()
            let page: LibraryScopedPage<Cursor>
            do {
                page = try await loadPage(cursor)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                if case HTTPError.requestIdentityChanged = error { throw error }
                if case HTTPError.authorityChanged = error { throw error }
                // Inline fallback belongs to the original window, never a restarted one.
                if originalSnapshotIsValid {
                    for item in initial where seen.insert(item.id).inserted { visible.append(item) }
                }
                return result(visible, incomplete: true)
            }
            // A restarted cursor is a new ordering; don't combine its cards with the old window.
            if page.startsOver {
                visible.removeAll()
                seen.removeAll()
                originalSnapshotIsValid = false
            }
            for item in page.items where contains(item.type) && seen.insert(item.id).inserted {
                visible.append(originalSnapshotIsValid ? (originals[item.id] ?? item) : item)
            }
            // Only the server's missing continuation proves the shelf is
            // exhausted; an empty or fully filtered page with a cursor is not.
            if visible.count >= target || page.next == nil { return result(visible) }
            cursor = page.next
        }
        return result(visible, incomplete: true)
    }
}

struct LibraryScopedPage<Cursor> {
    var items: [SectionItem]
    var next: Cursor?
    var startsOver = false
}
