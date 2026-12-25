#if os(iOS)
import Foundation

/// Only signed-in accounts can be opened from the car. Keep the current
/// identity first even when the car limits the number of visible rows.
struct CarPlayAccountRow {
    let account: ChangeAccountRow
    let serverName: String
    let title: String

    static func rows(servers: [ChangeAccountServer], profileId: String?) -> [Self] {
        var rows: [Self] = []
        for server in servers {
            for row in server.rows where !row.needsSignIn {
                let profile = row.isCurrent ? row.account.cachedProfiles.first { $0.id == profileId } : nil
                let title = profile.map { "\($0.name) · \(row.username)" } ?? row.username
                let item = Self(account: row, serverName: server.name, title: title)
                if row.isCurrent { rows.insert(item, at: 0) } else { rows.append(item) }
            }
        }
        return rows
    }
}

/// One book as a CarPlay list shows it. Built from Silo's models without
/// any CarPlay types, so the mapping can be tested on its own.
struct CarPlayBookRow: Equatable, Identifiable {
    /// The card's own ID: a book's, or an audiobook's in Continue Listening,
    /// Resume and Downloads.
    let contentId: String
    /// What plays. A book's own ID never goes to the player.
    let playback: TitlePlayback
    let title: String
    /// The author, or the time left in a book being listened to.
    let detail: String?
    /// How far through the book, from 0 to 1, when it has been started.
    let progress: Double?
    let artworkURL: URL?
    /// The library the book was listed in, passed on to playback.
    let libraryId: Int?

    var id: String { contentId }

    /// The audiobook the row plays, once known.
    var editionId: String? {
        if case .audiobook(let editionId) = playback { editionId } else { nil }
    }

    /// Whether `context` is this row's book.
    func isPlaying(_ context: AudiobookPlaybackContext?) -> Bool {
        guard let context else { return false }
        return context.contentId == editionId || context.workId == contentId
    }
}

/// One of the server's rows for a library (Continue Listening, Next in Your
/// Series, Recently Added, ...), shown on Home as a strip of covers.
struct CarPlayHomeShelf: Equatable {
    let sectionId: String
    let title: String
    /// The profile's books in progress.
    let isListening: Bool
    let books: [CarPlayBookRow]
}

/// A row of the A–Z list: one letter, or a run of letters when the car
/// allows fewer rows than there are letters.
struct CarPlayLetterGroup: Equatable {
    /// "A", or "A–C" for a run.
    let label: String
    let letters: [String]
    let count: Int
    /// Where the group's first title sits in a title-ordered list, when the
    /// server reported it.
    let position: Int?
}

/// Builds the rows of each CarPlay list from what the server and the
/// downloads store return.
enum CarPlayLibraryModel {
    /// Home: the library's server rows in the server's order, each a strip
    /// of up to `shelfLimit` audiobooks. Rows of collections and rows with no
    /// audiobooks are left out; a resumed book is left out of the others.
    static func homeShelves(
        sections: [ResolvedSection],
        libraryId: Int,
        resumedContentId: String?,
        shelfLimit: Int,
        locale: Locale
    ) -> [CarPlayHomeShelf] {
        sections.compactMap { section in
            guard !section.holdsCollections else { return nil }
            let books = unique(section.items
                .filter { item in
                    let playback = item.identity.playback
                    guard isListed(item.type, playback) else { return false }
                    return resumedContentId.map { playback != .audiobook(editionId: $0) } ?? true
                }
                .map { row($0, libraryId: libraryId, locale: locale) })
            guard !books.isEmpty else { return nil }
            return CarPlayHomeShelf(
                sectionId: section.id,
                title: section.displayTitle(in: locale),
                isListening: section.isContinueWatchingSection,
                books: Array(books.prefix(max(1, shelfLimit)))
            )
        }
    }

    /// The book started last, offered when the server lists nothing in
    /// progress: offline (when downloaded), or a book not yet far enough in
    /// for the server to count it as started.
    static func resume(
        _ lastPlayed: LastPlayedAudiobook?,
        listingInProgress: Bool,
        posterURL: URL? = nil
    ) -> CarPlayBookRow? {
        guard !listingInProgress, let lastPlayed else { return nil }
        return resumeRow(lastPlayed, posterURL: posterURL)
    }

    /// Whether the server's rows list any book in progress.
    static func listsInProgress(_ sections: [ResolvedSection]) -> Bool {
        sections.contains { $0.isContinueWatchingSection && $0.items.contains { SiloMediaType.isBookOrAudiobook($0.type) } }
    }

    /// A catalog page's books, in the order the server sorted them.
    static func libraryRows(_ items: [BrowseItem], libraryId: Int?, locale: Locale) -> [CarPlayBookRow] {
        unique(items.filter { isListed($0.type, $0.identity.playback) }.map { item in
            CarPlayBookRow(
                contentId: item.contentId,
                playback: item.identity.playback,
                title: item.title,
                detail: bookDetail(position: item.positionSeconds,
                                   duration: item.durationSeconds ?? item.book?.listening?.durationSeconds,
                                   runtime: item.runtime, locale: locale),
                progress: progress(position: item.positionSeconds, duration: item.durationSeconds),
                artworkURL: item.posterUrl.flatMap(URL.init(string:)),
                libraryId: libraryId
            )
        })
    }

    /// Downloaded audiobooks that can play from this device alone, as the
    /// downloads store orders them (newest first). A book started shows its
    /// progress and time left from the position kept on this device; one not
    /// started shows its author.
    static func downloadRows(
        _ records: [DownloadRecord],
        posterURL: (DownloadRecord) -> URL?,
        localProgress: (DownloadRecord) -> (position: Double, duration: Double)? = { _ in nil },
        locale: Locale
    ) -> [CarPlayBookRow] {
        unique(records.filter { $0.isAudiobook && $0.isPlayableOffline }.map { record in
            let saved = localProgress(record)
            let progress = progress(position: saved?.position, duration: saved?.duration)
            return CarPlayBookRow(
                contentId: record.contentId,
                playback: .audiobook(editionId: record.contentId),
                title: record.title ?? "",
                detail: progress == nil
                    ? record.subtitle
                    : HomeFeedMeta.remaining(position: saved?.position, duration: saved?.duration, locale: locale)
                        ?? record.subtitle,
                progress: progress,
                artworkURL: posterURL(record),
                libraryId: nil
            )
        })
    }

    /// The rows a list shows at `offset` when it holds `count` and the car
    /// allows `maximumItemCount`, keeping one row for "More". The next offset
    /// wraps to the first row after the last window.
    static func window(count: Int, offset: Int, maximumItemCount: Int) -> (range: Range<Int>, nextOffset: Int?) {
        guard count > max(1, maximumItemCount) else { return (0..<max(0, count), nil) }
        let size = pageSize(maximumItemCount: maximumItemCount, reservingMoreRow: true)
        let start = offset >= 0 && offset < count ? offset : 0
        let end = min(count, start + size)
        return (start..<end, end < count ? end : 0)
    }

    static func resumeRow(_ book: LastPlayedAudiobook, posterURL: URL? = nil) -> CarPlayBookRow {
        CarPlayBookRow(
            contentId: book.contentId,
            playback: .audiobook(editionId: book.contentId),
            title: book.title,
            detail: book.author,
            progress: nil,
            artworkURL: posterURL ?? book.posterUrl.flatMap(URL.init(string:)),
            libraryId: nil
        )
    }

    // MARK: - A–Z

    /// The letter a name files under: its first letter, A to Z, with accents
    /// and case folded away; "#" for a digit, a symbol or another script.
    static func letter(of name: String, locale: Locale) -> String {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            .uppercased()
        guard let first = folded.unicodeScalars.first, (65...90).contains(first.value) else { return "#" }
        return String(first)
    }

    /// `names` sorted as the phone sorts them and filed by letter, letters
    /// in A–Z order with "#" last.
    static func lettered(_ names: [String], locale: Locale) -> [(letter: String, names: [String])] {
        let sorted = Array(Set(names.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }))
            .sorted { $0.compare($1, options: [.caseInsensitive, .diacriticInsensitive, .numeric], locale: locale) == .orderedAscending }
        var groups: [String: [String]] = [:]
        for name in sorted { groups[letter(of: name, locale: locale), default: []].append(name) }
        return groups.keys.sorted(by: letterOrder).map { ($0, groups[$0] ?? []) }
    }

    /// One row per letter, or runs of letters ("A–C") when there are more
    /// letters than `maximumRows`, so every letter stays reachable.
    static func letterGroups(
        _ letters: [(letter: String, count: Int, position: Int?)],
        maximumRows: Int
    ) -> [CarPlayLetterGroup] {
        let present = letters.filter { $0.count > 0 }
        guard !present.isEmpty else { return [] }
        let size = Int((Double(present.count) / Double(max(1, maximumRows))).rounded(.up))
        return stride(from: 0, to: present.count, by: max(1, size)).map { start in
            let run = Array(present[start..<min(start + max(1, size), present.count)])
            let first = run[0].letter, last = run[run.count - 1].letter
            return CarPlayLetterGroup(
                label: first == last ? first : "\(first)–\(last)",
                letters: run.map(\.letter),
                count: run.reduce(0) { $0 + $1.count },
                position: run[0].position
            )
        }
    }

    /// Catalog position ranges belonging to `letters` inside `index`, in
    /// catalog order. Uses `index.runs` so collations that split a letter
    /// across non-contiguous runs never spill into neighboring letters; merges
    /// adjacent runs belonging to the same group, and falls back to
    /// `index.letters` when `runs` is empty.
    static func letterRanges(for letters: [String], in index: APIv2CatalogLetters) -> [Range<Int>] {
        let wanted = Set(letters)
        guard !wanted.isEmpty, index.total > 0 else { return [] }
        let raw: [Range<Int>]
        if !index.runs.isEmpty {
            raw = index.runs.indices.compactMap { i in
                let run = index.runs[i]
                guard wanted.contains(run.letter) else { return nil }
                let start = max(0, min(run.position, index.total))
                let nextPosition = i + 1 < index.runs.count ? index.runs[i + 1].position : index.total
                let end = max(start, min(nextPosition, index.total))
                return start < end ? start..<end : nil
            }
        } else {
            raw = index.letters.compactMap { entry in
                guard wanted.contains(entry.letter), entry.count > 0 else { return nil }
                let start = max(0, min(entry.position, index.total))
                let end = start + max(0, min(entry.count, index.total - start))
                return start < end ? start..<end : nil
            }
        }
        var merged: [Range<Int>] = []
        for range in raw.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, last.upperBound >= range.lowerBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Slices up to `limit` catalog positions starting at `offset` items into
    /// `ranges`, returning the concrete catalog sub-ranges to request and the
    /// total number of items across all `ranges`.
    static func letterRunSlices(ranges: [Range<Int>], offset: Int, limit: Int) -> (slices: [Range<Int>], totalCount: Int) {
        let total = ranges.reduce(0) { $0 + $1.count }
        guard offset >= 0, offset < total, limit > 0 else { return ([], total) }
        var skip = offset
        var remaining = limit
        var slices: [Range<Int>] = []
        for range in ranges {
            if skip >= range.count {
                skip -= range.count
                continue
            }
            let start = range.lowerBound + skip
            let take = min(remaining, range.upperBound - start)
            if take > 0 {
                slices.append(start..<(start + take))
                remaining -= take
            }
            skip = 0
            if remaining == 0 { break }
        }
        return (slices, total)
    }

    // MARK: - Paging

    /// How many book rows a list may hold: the car's limit, leaving room for
    /// a "More" row where a list pages.
    static func pageSize(maximumItemCount: Int, reservingMoreRow: Bool) -> Int {
        let limit = max(1, maximumItemCount)
        return reservingMoreRow ? max(1, limit - 1) : limit
    }

    static func progress(position: Double?, duration: Double?) -> Double? {
        guard let position, let duration, duration > 0, position > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    private static func bookDetail(position: Double?, duration: Double?, runtime: Int?, locale: Locale) -> String? {
        if let remaining = HomeFeedMeta.remaining(position: position, duration: duration, locale: locale) {
            return remaining
        }
        if let duration, duration >= 60, duration < Double(Int.max) {
            return MediaTextFormatting.runtime(minutes: Int(duration) / 60, locale: locale)
        }
        return MediaTextFormatting.runtime(minutes: runtime, locale: locale)
    }

    private static func row(_ item: SectionItem, libraryId: Int, locale: Locale) -> CarPlayBookRow {
        CarPlayBookRow(
            contentId: item.contentId,
            playback: item.identity.playback,
            title: item.title,
            detail: bookDetail(position: item.positionSeconds,
                               duration: item.durationSeconds ?? item.book?.listening?.durationSeconds,
                               runtime: item.runtime, locale: locale),
            progress: progress(position: item.positionSeconds, duration: item.durationSeconds),
            artworkURL: item.posterUrl.flatMap(URL.init(string:)),
            libraryId: libraryId
        )
    }

    /// Books with an audiobook, and audiobooks: all CarPlay plays.
    private static func isListed(_ type: String, _ playback: TitlePlayback) -> Bool {
        SiloMediaType.isBookOrAudiobook(type) && playback != .none
    }

    private static func letterOrder(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == "#" { return false }
        if rhs == "#" { return true }
        return lhs < rhs
    }

    private static func unique(_ rows: [CarPlayBookRow]) -> [CarPlayBookRow] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.contentId).inserted }
    }
}

/// The audiobook library CarPlay's Home and Library tabs show, chosen in
/// the Libraries tab and kept per account and profile (removed with the
/// account on sign-out).
@MainActor
enum CarPlayLibraryChoice {
    static let prefix = "silo.carplayLibrary"

    static func current(in libraries: [Library], for identity: HTTPRequestIdentity?,
                        defaults: SharedDefaults = .shared) -> Library? {
        if let key = key(identity), let saved = defaults.string(forKey: key),
           let library = libraries.first(where: { String($0.id) == saved }) {
            return library
        }
        return libraries.first
    }

    static func choose(_ library: Library, for identity: HTTPRequestIdentity?, defaults: SharedDefaults = .shared) {
        guard let key = key(identity) else { return }
        defaults.set(String(library.id), forKey: key)
    }

    static func key(_ identity: HTTPRequestIdentity?) -> String? {
        guard let identity, let account = identity.localAccountId, !account.isEmpty, !identity.profileId.isEmpty else {
            return nil
        }
        return identity.accountScopedKey(prefix)
    }
}
#endif
