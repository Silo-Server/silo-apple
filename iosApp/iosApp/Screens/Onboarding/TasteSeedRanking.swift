import Foundation

/// The favorites picker's card order, ported from the web picker
/// (`web/src/pages/tasteSeedRound.ts` in silo-server) so every client
/// offers the same titles for the same picks.
///
/// Browsing alternates titles that share a genre with the picks and
/// discoveries from other genres, and keeps anime to one card in ten until
/// the viewer picks some. "Refine" rounds then freeze twelve cards at a
/// time, each led by a genre the viewer picked that earlier rounds featured
/// least.
enum TasteSeedRanking {
    static let roundSize = 12
    static let maxRounds = 3
    static let discoveryInterval = 10

    /// One refinement round: the card IDs it shows, frozen when it opens so
    /// a pick never moves another card, and the genres it features.
    struct Round: Equatable {
        var ids: [String]
        var genres: [String]
    }

    static func isAnime(_ item: BrowseItem) -> Bool {
        let language = (item.originalLanguage ?? "").lowercased()
        let japanese = language == "ja" || language == "jpn"
        return item.genres?.contains { genre in
            let tag = genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return tag == "anime" || (japanese && tag == "animation")
        } ?? false
    }

    /// Sets aside excess anime before the ranking window is taken, so the
    /// same deferred cards can't fill the window and crowd out new ones.
    static func pool(_ candidates: [BrowseItem], picks: [BrowseItem], size: Int) -> [BrowseItem] {
        // Even after a pick, leave room for alternatives in the window.
        let limit = picks.contains(where: isAnime) ? size : max(1, size / discoveryInterval)
        var anime = 0
        return candidates.filter { item in
            guard isAnime(item) else { return true }
            anime += 1
            return anime <= limit
        }
    }

    static func browseBatch(_ candidates: [BrowseItem], picks: [BrowseItem], size: Int) -> [BrowseItem] {
        mix(candidates, picks: picks, size: size, previousRounds: nil).batch
    }

    static func round(_ candidates: [BrowseItem], picks: [BrowseItem], previous: [Round] = []) -> Round {
        let (batch, focus) = mix(candidates, picks: picks, size: roundSize, previousRounds: previous)
        return Round(ids: batch.map(\.contentId),
                     genres: focus.filter { genre in batch.contains { $0.genres?.contains(genre) == true } })
    }

    // MARK: Ranking

    private struct Ranked {
        let item: BrowseItem
        let score: Double
        let tie: Int
    }

    /// The picks' genres, each pick adding a unit vector, in first-seen order.
    private struct Weights {
        var order: [String] = []
        var values: [String: Double] = [:]

        mutating func add(_ genre: String, _ amount: Double) {
            if values[genre] == nil { order.append(genre) }
            values[genre, default: 0] += amount
        }

        func contains(_ genre: String) -> Bool { values[genre] != nil }
    }

    private static func uniqueGenres(_ item: BrowseItem) -> [String] {
        var seen = Set<String>()
        return (item.genres ?? []).filter { seen.insert($0).inserted }
    }

    private static func decade(_ year: Int?) -> Int? {
        guard let year, year != 0 else { return nil }
        return Int((Double(year) / 10).rounded(.down))
    }

    /// Sums cosine similarities: each pick and each candidate is normalized,
    /// however many genres it has. Ties prefer the picks' decades and types.
    private static func rankByTaste(_ candidates: [BrowseItem], picks: [BrowseItem]) -> (Weights, [Ranked]) {
        var weights = Weights()
        var eras = Set<Int>()
        var types = Set<String>()
        for item in picks {
            let tags = uniqueGenres(item)
            for genre in tags { weights.add(genre, 1 / Double(tags.count).squareRoot()) }
            if let era = decade(item.year) { eras.insert(era) }
            types.insert(item.type)
        }
        let likesAnime = picks.contains(where: isAnime)
        let scored = candidates
            .filter { $0.userState?.notInterested != true && (likesAnime || !isAnime($0)) }
            .map { item -> Ranked in
                let tags = uniqueGenres(item)
                let overlap = tags.reduce(0) { $0 + (weights.values[$1] ?? 0) }
                let score = overlap / Double(max(tags.count, 1)).squareRoot()
                let sameEra = item.year.map { year in year != 0 && eras.contains(decade(year) ?? -1) } ?? false
                return Ranked(item: item, score: score, tie: (sameEra ? 1 : 0) + (types.contains(item.type) ? 1 : 0))
            }
        // A stable sort, as the web's.
        let ranked = scored.enumerated().sorted { a, b in
            if a.element.score != b.element.score { return a.element.score > b.element.score }
            if a.element.tie != b.element.tie { return a.element.tie > b.element.tie }
            return a.offset < b.offset
        }.map(\.element)
        return (weights, ranked)
    }

    private static func group(_ item: BrowseItem?) -> String? {
        guard let item else { return nil }
        return isAnime(item) ? "Anime" : item.genres?.first
    }

    /// A different interest leads each round: genres that led no earlier
    /// round, then those shown least, then the picks' strongest.
    private static func roundGenres(_ weights: Weights, matches: [BrowseItem], previous: [Round]) -> [String] {
        let available = Set(matches.flatMap { $0.genres ?? [] })
        let leads = Set(previous.compactMap(\.genres.first))
        let appearances = previous.flatMap(\.genres)
        func count(_ genre: String) -> Int { appearances.filter { $0 == genre }.count }
        let candidates = weights.order.filter(available.contains)
        let sorted = candidates.enumerated().sorted { a, b in
            let leadA = leads.contains(a.element) ? 1 : 0, leadB = leads.contains(b.element) ? 1 : 0
            if leadA != leadB { return leadA < leadB }
            let countA = count(a.element), countB = count(b.element)
            if countA != countB { return countA < countB }
            let weightA = weights.values[a.element] ?? 0, weightB = weights.values[b.element] ?? 0
            if weightA != weightB { return weightA > weightB }
            return a.offset < b.offset
        }
        return Array(sorted.prefix(3).map(\.element))
    }

    /// Alternates matches with discovery, and prefers a different primary
    /// genre after two in a row, even when one genre leads both lists.
    private static func mix(_ candidates: [BrowseItem], picks: [BrowseItem], size: Int,
                            previousRounds: [Round]?) -> (batch: [BrowseItem], focus: [String]) {
        let isRound = previousRounds != nil
        let eligible = pool(candidates, picks: picks, size: size)
        let window = isRound ? eligible : Array(eligible.prefix(2 * size))
        let (weights, ranked) = rankByTaste(window, picks: picks)
        let picked = Set(picks.map(\.contentId))
        let matches = ranked
            .filter { ($0.score != 0 || $0.tie != 0) && !picked.contains($0.item.contentId) }
            .map(\.item)
        let focus = isRound ? roundGenres(weights, matches: matches, previous: previousRounds ?? []) : []
        let discovery = isRound
            ? window.filter { !($0.genres ?? []).contains(where: weights.contains) }
            : window
        var batch: [BrowseItem] = []
        var used = Set<String>()
        func unused(_ item: BrowseItem) -> Bool { !used.contains(item.contentId) }
        var lastAnime = -discoveryInterval
        let likesAnime = picks.contains(where: isAnime)

        for i in 0..<min(size, window.count) {
            let previous = group(batch.last)
            let beforePrevious = batch.count >= 2 ? group(batch[batch.count - 2]) : nil
            let repeated: String? = previous == beforePrevious && previous?.isEmpty == false ? previous : nil
            func spaced(_ item: BrowseItem) -> Bool {
                unused(item)
                    && (repeated == nil || group(item) != repeated)
                    && (likesAnime || i - lastAnime >= discoveryInterval || !isAnime(item))
            }
            let personalize: Bool
            if isRound || picks.count >= 3 { personalize = i % 3 != 2 }
            else if picks.count == 2 { personalize = i % 2 == 0 }
            else { personalize = i % 3 == 0 }
            let preferred = personalize ? matches : discovery
            // Each trio starts with a featured genre, then a strong match
            // across all picks, then a discovery from a different genre.
            var target: BrowseItem?
            if !focus.isEmpty, i % 3 == 0 {
                let genre = focus[(i / 3) % focus.count]
                target = matches.first { spaced($0) && $0.genres?.contains(genre) == true }
            } else if isRound, !personalize {
                target = discovery.first { item in
                    spaced(item) && !batch.contains { group($0) == group(item) }
                }
            }
            guard let item = target
                    ?? preferred.first(where: spaced)
                    ?? window.first(where: spaced)
                    ?? preferred.first(where: unused)
                    ?? window.first(where: unused) else { break }
            batch.append(item)
            used.insert(item.contentId)
            if isAnime(item) { lastAnime = i }
        }
        // Small and specialized libraries can still offer every title.
        if batch.count < size {
            for item in candidates where unused(item) {
                batch.append(item)
                used.insert(item.contentId)
                if batch.count == size { break }
            }
        }
        return (batch, focus)
    }
}
