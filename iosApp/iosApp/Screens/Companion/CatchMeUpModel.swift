#if !os(macOS)
import Foundation
import Observation

/// The movie or episode Catch Me Up opens for.
struct CatchMeUpSubject: Equatable, Sendable {
    /// The episode's own ID, never the series', so the recap can't be for
    /// another episode than the one shown.
    let contentId: String
    /// The version the page would play. Nil lets the server take Play's.
    var fileId: Int?
    var season: Int?
    var episode: Int?
    /// "S01E04", or the air date for a series named by date. Nil for a movie.
    var code: String?
    /// The code as the page's Play button writes it: "S1·E4".
    var playCode: String?
    var title: String?
    /// One part of a movie split across files.
    var isPart = false
    /// False when the profile's position was saved on another edition: Play
    /// starts this one at 0, and a recap up to that point would tell more of
    /// it than the viewer has seen.
    var savedPositionApplies = true
    /// False while the page still loads the files of the episode it shows, so
    /// it doesn't know which one Play starts.
    var isFileSettled = true

    var isMovie: Bool { episode == nil }
}

extension FileVersion {
    /// One part of a movie or episode split across files.
    var isPart: Bool { (presentationPartTotal ?? 1) > 1 }
}

extension CatchMeUpSubject {
    init(movie detail: ItemDetail, version: FileVersion?) {
        self.init(
            contentId: detail.contentId, fileId: version?.fileId, title: detail.title,
            isPart: version?.isPart == true,
            savedPositionApplies: DetailVersionSelection.savedPositionIsInEdition(
                of: version, in: detail.versions ?? [], userData: detail.userData
            )
        )
    }

    /// `version` is one of `versions`, or nil for an episode whose files the
    /// page hasn't read.
    init(
        episode: EpisodeListItem, episodeLabels: String?, version: FileVersion?, versions: [FileVersion]
    ) {
        func code(_ style: EpisodeLabel.Style) -> String {
            EpisodeLabel.text(
                season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                style: style, labels: episodeLabels, airDate: episode.airDate
            )
        }
        // As the page's own Play button writes it.
        #if os(tvOS)
        let playStyle = EpisodeLabel.Style.colon
        #else
        let playStyle = EpisodeLabel.Style.dotted
        #endif
        self.init(
            contentId: episode.contentId, fileId: version?.fileId,
            season: episode.seasonNumber, episode: episode.episodeNumber,
            code: code(.paddedTag), playCode: code(playStyle), title: episode.title,
            savedPositionApplies: DetailVersionSelection.savedPositionIsInEdition(
                of: version, in: versions, userData: episode.userData
            )
        )
    }
}

/// One stop on the Catch Me Up timeline.
struct CatchMeUpStop: Identifiable, Equatable {
    enum Kind: Equatable {
        case lastSeason
        case episode
        /// Where the viewer stopped.
        case current
    }

    let id: String
    let kind: Kind
    var season: Int?
    var number: Int?
    var title: String?
    /// What the timeline says of the episode.
    var summary: [String] = []
    /// The longer read behind it. Empty when there is none.
    var sentences: [WatchRecapSentence] = []
    var translation: WatchRecapTranslation?

    /// `summary` in parts that each fit on an Apple TV screen, where a row
    /// taller than the screen can't be read to its end. A letter of Chinese,
    /// Japanese or Korean is as wide as two others.
    var summaryParts: [String] {
        func width(_ text: String) -> Int { text.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x1100 ? 2 : 1) } }
        var parts: [[String]] = []
        for sentence in summary {
            if let last = parts.last, last.count < 3, width((last + [sentence]).joined()) <= 700 {
                parts[parts.count - 1].append(sentence)
            } else {
                parts.append([sentence])
            }
        }
        return parts.map { $0.joined(separator: " ") }
    }
}

/// Catch Me Up for one title: the season's earlier episodes, oldest first,
/// then the title itself up to where the viewer stopped.
///
/// Creating it asks for nothing. `open()` does, once the viewer chose it.
@MainActor
@Observable
final class CatchMeUpModel: Identifiable {
    private(set) var subject: CatchMeUpSubject
    let recap: RecapModel
    /// The stop whose longer read is open.
    private(set) var openStopId: String?
    private(set) var episodes: [WatchEarlierEpisode] = []
    private(set) var hasEpisodes = false
    /// Opened episodes whose translation won't come.
    private(set) var untranslated: Set<String> = []
    @ObservationIgnored private var episodesOriginal = false
    /// The opened episode's text while the viewer is on one of its sentences.
    private var held: (id: String, sentences: [WatchRecapSentence])?
    /// The opened episode whose translation is being written.
    @ObservationIgnored private var awaited: String?
    /// How long the page may take to learn which file Play starts.
    @ObservationIgnored var fileWaitLimit: Duration = .seconds(10)
    @ObservationIgnored private var fileWait: Task<Void, Never>?
    @ObservationIgnored private var isAway = false
    @ObservationIgnored private let api: APIv2Client

    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }

    init(subject: CatchMeUpSubject, api: APIv2Client = SiloAPI.shared.apiV2Client) {
        self.subject = subject
        self.api = api
        recap = RecapModel(source: .titlePage(contentId: subject.contentId, fileId: subject.fileId), api: api)
        recap.afterRead = { [weak self] in try await self?.readEpisodes() }
        recap.onOtherFile = { [weak self] in self?.forgetEpisodes() }
        recap.onLost = { [weak self] _ in
            self?.episodes = []
            self?.held = nil
        }
    }

    func open() {
        isAway = false
        guard !subject.isFileSettled, recap.wanted.isEmpty else { return recap.want(wanted) }
        // The page still loads the file Play starts, so there is nothing to
        // read for. If it never learns it, what the server stored for its own
        // choice shows, and only Try again asks for more.
        fileWait?.cancel()
        fileWait = Task { [weak self, fileWaitLimit] in
            try? await Task.sleep(for: fileWaitLimit)
            guard !Task.isCancelled, let self else { return }
            recap.want(wanted, mayAsk: false)
        }
    }

    /// The app or the page left the screen: nothing asks while nobody looks.
    func suspend() {
        isAway = true
        fileWait?.cancel()
        recap.stop()
    }

    func resume() {
        guard isAway else { return }
        guard !recap.wanted.isEmpty else { return open() }
        isAway = false
        recap.want(wanted, mayAsk: false)
        recap.resume()
    }

    /// The page learned the file of an episode it opened this for too early.
    func playSettled(on title: CatchMeUpOffers.Title?) {
        guard let title, title.contentId == subject.contentId, !subject.isFileSettled else { return }
        subject.isFileSettled = true
        subject.fileId = title.fileId
        subject.savedPositionApplies = title.savedPositionApplies
        fileWait?.cancel()
        let readsAgain = if let file = title.fileId { recap.playsFile(file) } else { false }
        guard !isAway else { return }
        // Still waiting for it: what the viewer opened starts now.
        guard !recap.wanted.isEmpty else { return open() }
        recap.want(wanted, mayAsk: false)
        if readsAgain { recap.refresh() }
    }

    private var wanted: Set<RecapModel.Kind> {
        var kinds: Set<RecapModel.Kind> = subject.isMovie ? [] : [.previously]
        if subject.savedPositionApplies { kinds.insert(.soFar) }
        if openStopId == Self.lastSeasonId { kinds.insert(.lastSeason) }
        return kinds
    }

    /// Waits a moment for stored recaps, so the panel opens on its text and
    /// focus starts there. A recap still to be written doesn't hold it up.
    func openAndSettle(for limit: Duration = .milliseconds(450)) async {
        open()
        let deadline = ContinuousClock.now + limit
        while !recap.hasAnswered, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func close() { suspend() }

    /// The admin turned the feature off. What the viewer opened may still be
    /// read once it is on again, but only Try again asks for it.
    func turnOff() {
        fileWait?.cancel()
        recap.want(wanted, mayAsk: false)
        recap.turnOff()
    }

    // MARK: The timeline

    var stops: [CatchMeUpStop] {
        ([lastSeasonStop] + episodeStops + [currentStop]).compactMap { $0 }
    }

    var openStop: CatchMeUpStop? {
        openStopId.flatMap { id in stops.first { $0.id == id } }
    }

    func openStop(_ id: String?) {
        openStopId = id
        // Opened again, an episode shows its newest text.
        held = nil
        recap.want(wanted, mayAsk: subject.isFileSettled)
        // An episode the viewer opens is translated then, not before, and only
        // once it was read again.
        let isEpisode = id != nil && id != Self.lastSeasonId && id != Self.currentId
        let known = episodes.first { $0.id == id }
        let isTranslated = known != nil && [nil, .ready].contains(known?.translation?.state)
        guard let id, isEpisode, recap.showsOriginal || !isTranslated else {
            return recap.wantTranslation(ofEpisode: nil)
        }
        guard subject.isFileSettled else {
            untranslated.insert(id)
            return recap.wantTranslation(ofEpisode: nil)
        }
        untranslated.remove(id)
        recap.wantTranslation(ofEpisode: id)
    }

    /// The viewer is on the text of this stop, or on none. It stays as it is
    /// meanwhile.
    func setReading(_ stopId: String?) {
        recap.setReading(only: stopId.map { id in
            switch id {
            case Self.currentId: .soFar
            case Self.lastSeasonId: .lastSeason
            default: .previously
            }
        })
        guard stopId != held?.id else { return }
        held = nil
        if let stop = openStop, stop.id == stopId, stop.kind == .episode { held = (stop.id, stop.sentences) }
    }

    /// Newer text of the opened episode waits until the viewer has read the old.
    func holdsBackText(_ stop: CatchMeUpStop) -> Bool {
        guard let held, held.id == stop.id, let new = episodes.first(where: { $0.id == stop.id }) else { return false }
        return new.sentences != held.sentences
    }

    private func forgetEpisodes() {
        episodes = []
        held = nil
        hasEpisodes = false
        untranslated = []
        awaited = nil
        if openStopId != Self.lastSeasonId { openStopId = nil }
    }

    /// Where an opened episode's translation stands, while it isn't on screen.
    func translationState(_ stop: CatchMeUpStop) -> WatchRecapState? {
        guard !recap.showsOriginal, let state = stop.translation?.state, state != .ready else { return nil }
        return untranslated.contains(stop.id) || recap.isUnreachable ? .failed : state
    }

    /// Nothing on the timeline has text yet, or ever will.
    var hasText: Bool { stops.contains { !$0.summary.isEmpty || !$0.sentences.isEmpty } }

    /// The earlier episodes while they have nothing to read: being written,
    /// failed, off. Nil when they have, or when there are none.
    var previouslyStatus: RecapModel.Status? {
        guard !subject.isMovie else { return nil }
        let status = recap.status(.previously)
        switch status {
        case .ready: return hasEpisodes ? nil : .loading
        // On a season's first episode Last season stands in for it.
        // A video without subtitles says that instead.
        case .empty: return stops.isEmpty && recap.status(.soFar) != .noSubtitles ? .empty : nil
        default: return status
        }
    }

    /// What a recap says while it has no text. The help under a wait stands
    /// once, with the first of two.
    func notice(_ kind: RecapModel.Kind) -> RecapNotice? {
        var notice = RecapNotice(recap.status(kind), kind: kind)
        if kind == .soFar, [.loading, .writing].contains(previouslyStatus) { notice?.help = nil }
        return notice
    }

    static let lastSeasonId = "last-season"
    static let currentId = "current"

    private var lastSeasonStop: CatchMeUpStop? {
        guard let section = recap.sections[.lastSeason], section.isOffered else { return nil }
        return CatchMeUpStop(
            id: Self.lastSeasonId, kind: .lastSeason, season: section.range?.season,
            sentences: recap.sentences(.lastSeason)
        )
    }

    /// The episodes the recap cites and the ones it read but left out.
    private var episodeStops: [CatchMeUpStop] {
        guard recap.status(.previously) == .ready, hasEpisodes else { return [] }
        var stops: [String: CatchMeUpStop] = [:]
        for item in episodes {
            let heldSentences = held?.id == item.id ? held?.sentences : nil
            stops[item.id] = CatchMeUpStop(
                id: item.id, kind: .episode, season: item.episode.season, number: item.episode.number,
                title: item.episode.title, sentences: heldSentences ?? item.sentences,
                translation: item.translation
            )
        }
        for sentence in recap.sentences(.previously) {
            guard let episode = sentence.episode else { continue }
            var stop = stops[episode.id] ?? CatchMeUpStop(
                id: episode.id, kind: .episode, season: episode.season, number: episode.number, title: episode.title
            )
            stop.summary.append(sentence.text)
            // Without the episode's own read, the recap's sentences can still be checked.
            if !episodes.contains(where: { $0.id == episode.id }) { stop.sentences.append(sentence) }
            stops[episode.id] = stop
        }
        return stops.values.sorted { ($0.season ?? 0, $0.number ?? 0) < ($1.season ?? 0, $1.number ?? 0) }
    }

    private var currentStop: CatchMeUpStop? {
        guard subject.savedPositionApplies,
              recap.sections[.soFar]?.isOffered == true || recap.status(.soFar) == .ready else { return nil }
        let sentences = recap.sentences(.soFar)
        return CatchMeUpStop(
            id: Self.currentId, kind: .current, season: subject.season, number: subject.episode,
            summary: sentences.map(\.text), sentences: sentences
        )
    }

    /// The point the last stop covers, as text shows it.
    var currentPoint: Int? { recap.shown[.soFar]?.upToSeconds ?? recap.roundedPoint }

    /// The position Play resumes at, by the same rule as the page's own Play.
    var resumePosition: Double? {
        guard subject.savedPositionApplies else { return nil }
        return PlaybackResumePoint.position(recap.target?.resumeSeconds, duration: nil)
    }

    // MARK: Episodes

    /// Reads what the server noted of each episode the recap covers. Returns
    /// how long to wait before reading an opened one's translation.
    private func readEpisodes() async throws -> Double? {
        guard !subject.isMovie, recap.sections[.previously]?.state == .ready,
              let fileId = recap.source.fileId ?? recap.target.flatMap({ Int($0.fileId) }) else {
            recap.leaveEpisodeAsRead()
            return nil
        }
        let original = recap.showsOriginal
        if episodes.isEmpty || episodesOriginal != original || awaited != nil || recap.episodeToTranslate != nil {
            try await loadEpisodes(fileId: fileId, original: original)
        }
        guard !original else {
            awaited = nil
            return nil
        }
        // Only this read may say that the opened episode has no translation.
        guard let open = episodes.first(where: { $0.id == openStopId }), let translation = open.translation else {
            recap.leaveEpisodeAsRead()
            awaited = nil
            return nil
        }
        switch translation.state {
        case .preparing:
            recap.leaveEpisodeAsRead()
            awaited = open.id
            return 3
        case .notStarted:
            if let wait = try await recap.askForTranslation(ofEpisode: open.id) {
                awaited = open.id
                return wait
            }
            // Refused, or its writer is gone. Opening it again asks again.
            untranslated.insert(open.id)
        default:
            recap.leaveEpisodeAsRead()
        }
        awaited = nil
        return nil
    }

    private func loadEpisodes(fileId: Int, original: Bool) async throws {
        do {
            let page = try await api.watchCompanionEarlier(
                contentId: subject.contentId, fileId: fileId, recapped: true, original: original,
                language: recap.language, auth: recap.owner()
            )
            try Task.checkCancellation()
            episodes = page.items
            // The viewer asked for the other language.
            if episodesOriginal != original { held = nil }
            episodesOriginal = original
        } catch {
            // The recap's own sentences make a timeline until a later round
            // reads the episodes. Never in the language just switched from.
            if !Task.isCancelled {
                if episodesOriginal != original { episodes = [] }
                hasEpisodes = true
            }
            throw error
        }
        hasEpisodes = true
    }
}
#endif
