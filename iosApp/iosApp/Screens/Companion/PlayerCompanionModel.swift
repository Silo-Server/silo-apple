#if !os(macOS)
import Foundation
import Observation

/// Watch Companion in the player: Previously on, So far and Just said.
///
/// A playback reads once, for free, to learn what its library offers. Nothing
/// else is sent until the viewer opens the panel, and everything stops and is
/// forgotten when it closes.
@MainActor
@Observable
final class PlayerCompanionModel {
    enum Section: String, CaseIterable, Identifiable {
        case previously, soFar, justSaid
        var id: Self { self }
    }

    struct Playback: Equatable {
        let contentId: String
        let fileId: Int
        let attemptId: String
        let isMovie: Bool
        var isPart = false

        func isSameVideo(as other: Playback) -> Bool {
            contentId == other.contentId && fileId == other.fileId
        }
    }

    /// Where playback is when the viewer opens something.
    struct Moment {
        var position: Double
        var isPaused: Bool
        /// The language of the subtitles on screen.
        var subtitleLanguage: String?
    }

    enum Offer: Equatable {
        /// Nothing shows: unknown yet, or the server offers nothing.
        case none
        case justSaid
        /// `hasEarlier`: this season or the one before has something to recap.
        case recaps(hasEarlier: Bool)
    }

    enum JustSaid: Equatable {
        case loading
        case lines([WatchRecapLine])
        case noSubtitles
        case failed
    }

    /// The pages before the episodes Previously on covers.
    struct Earlier: Equatable {
        var episodes: [WatchEarlierEpisode] = []
        var nextCursor: String?
        var isLoading = true
        var hasFailed = false
        /// Where the newest page starts in `episodes`.
        var newest = 0
    }

    private(set) var playback: Playback?
    private(set) var offer: Offer = .none
    private(set) var isOpen = false
    private(set) var section: Section = .justSaid
    private(set) var recap: RecapModel?
    private(set) var isLastSeasonOpen = false
    /// The row whose subtitle line shows.
    private(set) var openRowId: String?
    /// Counts the times the server took away what the viewer was looking at,
    /// which closes the panel, and says why.
    private(set) var loss: (count: Int, error: WatchCompanionError) = (0, .off)

    private(set) var justSaid: JustSaid = .loading
    /// The position the lines come before, in whole seconds.
    private(set) var justSaidPoint = 0
    /// The language the lines are in, when it isn't the viewer's own choice.
    private(set) var justSaidLanguage: String?
    /// Nil while the recap itself shows.
    private(set) var earlier: Earlier?
    /// Counts the times the viewer opened a section.
    private(set) var opening = 0
    /// How long a section's text may take and still count as there at once.
    @ObservationIgnored var textLimit: Duration = .milliseconds(450)
    /// How many seconds each failed read of what the library offers adds to the
    /// wait before the next.
    @ObservationIgnored var offerRetryStep = 3.0
    /// Until when text moves focus. Nil once the viewer pressed a key.
    @ObservationIgnored private var textDeadline: ContinuousClock.Instant?

    @ObservationIgnored private let api: APIv2Client
    @ObservationIgnored private var auth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private var offerTask: Task<Void, Never>?
    @ObservationIgnored private var linesTask: Task<Void, Never>?
    @ObservationIgnored private var earlierTask: Task<Void, Never>?
    @ObservationIgnored private var lastPosition: Double = 0
    @ObservationIgnored private var isSuspended = false
    @ObservationIgnored private let moment: @MainActor () -> Moment
    @ObservationIgnored private let reportProgress: @MainActor () async -> Double?
    /// Asks the server again what it offers.
    @ObservationIgnored private let recheck: @MainActor () async -> Void

    /// `reportProgress` returns the position once the server accepted it.
    init(
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        moment: @escaping @MainActor () -> Moment,
        reportProgress: @escaping @MainActor () async -> Double?,
        recheck: @escaping @MainActor () async -> Void = {}
    ) {
        self.api = api
        self.moment = moment
        self.reportProgress = reportProgress
        self.recheck = recheck
    }

    // MARK: Playback

    /// Another file or another title forgets everything. A new session of the
    /// same video, as after a reconnect, keeps the text.
    func playbackChanged(to playback: Playback?, capability: WatchCompanionCapability?) {
        let old = self.playback
        self.playback = playback
        guard let playback, let capability, capability.justSaid else {
            offerTask?.cancel()
            // The feature went from under the same video.
            if capability != nil, let playback, old?.isSameVideo(as: playback) == true { return setOffer(.none) }
            offer = .none
            close()
            return
        }
        if let old, old.isSameVideo(as: playback) {
            recap?.sourceChanged(to: source(playback))
            if case .recaps = offer, capability.recaps { return }
        } else {
            offer = .none
            close()
        }
        offerTask?.cancel()
        guard capability.recaps else { return setOffer(.justSaid) }
        offerTask = Task { [weak self] in
            // Until the server answers, so that one restarting doesn't take the
            // recaps away for the rest of the film. It ends with the player.
            var failures = 0
            while let wait = await self?.readOffer(for: playback, failures: failures) {
                failures += 1
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Returns how long to wait before reading again, or nil once it is known.
    private func readOffer(for playback: Playback, failures: Int) async -> Double? {
        guard !Task.isCancelled else { return nil }
        do {
            let answer = try await api.watchCompanion(
                contentId: playback.contentId, fileId: playback.fileId, titlePage: false,
                language: AppLanguage.displayedLanguage, auth: api.captureRequestOwner()
            )
            guard !Task.isCancelled else { return nil }
            setOffer(answer.isOff ? .justSaid : .recaps(
                hasEarlier: answer.previously.isOffered || answer.lastSeason.isOffered
            ))
            return nil
        } catch {
            // Another video's answer by now, whatever it says.
            guard !Task.isCancelled else { return nil }
            if let loss = WatchCompanionError.loss(error) {
                lost(loss)
                return nil
            }
            // The library may have recaps off, so none are offered meanwhile.
            if failures >= 2 || error as? WatchCompanionError == .refused { setOffer(.justSaid) }
            return WatchCompanionError.wait(after: error, failures: failures, step: offerRetryStep)
        }
    }

    private func setOffer(_ offer: Offer, after error: WatchCompanionError = .off) {
        guard offer != self.offer else { return }
        self.offer = offer
        guard isOpen, !sections.contains(section) else { return }
        close()
        loss = (loss.count + 1, error)
    }

    /// The server took the title, or the library's recaps, away. The panel goes
    /// with all it read.
    ///
    /// Off can mean the library or the whole feature, which only the server's
    /// capability tells apart.
    private func lost(_ error: WatchCompanionError, keeps offer: Offer = .justSaid) {
        // An older read must not bring back what is gone.
        offerTask?.cancel()
        setOffer(error == .off ? offer : .none, after: error)
        if error == .off { Task { [recheck] in await recheck() } }
    }

    var sections: [Section] {
        switch offer {
        case .none: []
        case .justSaid: [.justSaid]
        case .recaps: playback?.isMovie == true ? [.soFar, .justSaid] : [.previously, .soFar, .justSaid]
        }
    }

    // MARK: Opening and closing

    func open() {
        guard !isOpen, offer != .none, playback != nil else { return }
        let now = moment()
        lastPosition = now.position
        isOpen = true
        auth = nil
        show(sections.count == 1 ? .justSaid : Self.firstSection(now, offer: offer))
    }

    /// Before So far can exist, the viewer wants the episodes before this one.
    /// Paused later, they want what happened. Otherwise a line they missed.
    static func firstSection(_ now: Moment, offer: Offer) -> Section {
        guard case .recaps(let hasEarlier) = offer else { return .justSaid }
        guard now.position >= Double(RecapModel.earliestPoint) else { return hasEarlier ? .previously : .justSaid }
        return now.isPaused ? .soFar : .justSaid
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        recap?.stop()
        recap = nil
        linesTask?.cancel()
        earlierTask?.cancel()
        earlier = nil
        openRowId = nil
        isLastSeasonOpen = false
        justSaid = .loading
        justSaidLanguage = nil
        auth = nil
    }

    /// Opens a section. That is what asks for its recap.
    func select(_ section: Section) {
        guard isOpen, sections.contains(section) else { return }
        // The lines are a snapshot. Choosing them again takes a new one.
        guard section != self.section || section == .justSaid else { return startOpening() }
        show(section)
    }

    private func show(_ section: Section) {
        // The row that was open there is closed.
        recap?.setReading(only: nil)
        self.section = section
        openRowId = nil
        linesTask?.cancel()
        closeEarlier()
        startOpening()
        switch section {
        case .justSaid:
            recap?.want([])
            readLines()
        case .soFar:
            openedRecap()?.want([.soFar])
        case .previously:
            openedRecap()?.want(isLastSeasonOpen ? [.previously, .lastSeason] : [.previously])
        }
    }

    private func startOpening() {
        opening += 1
        textDeadline = .now + textLimit
    }

    /// The viewer pressed a key: focus is theirs from here on.
    func viewerPressedKey() {
        textDeadline = nil
    }

    /// Whether Apple TV moves focus into the section just opened. It does when
    /// the text comes without a wait and the viewer pressed nothing meanwhile.
    /// Text that comes later never moves it.
    func textComesAtOnce() async -> Bool {
        let opening = opening
        while isOpen, opening == self.opening, let deadline = textDeadline, !Task.isCancelled {
            guard ContinuousClock.now < deadline else { break }
            guard hasTextToEnter else {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            // The rows need a turn to mount, and a key may be pressed in it.
            await Task.yield()
            guard isOpen, opening == self.opening, textDeadline != nil, !Task.isCancelled else { return false }
            textDeadline = nil
            return ContinuousClock.now < deadline
        }
        if opening == self.opening { textDeadline = nil }
        return false
    }

    /// The section shows something to read, and nothing is on its way to
    /// replace it: with focus on the text, a newer one would have to wait.
    private var hasTextToEnter: Bool {
        guard let kind = section.recapKind else {
            if case .lines(let lines) = justSaid { return !lines.isEmpty }
            return false
        }
        guard let recap else { return false }
        switch recap.status(kind) {
        case .ready:
            guard recap.translationNote(kind) != .translating else { return false }
            return kind != .soFar || (recap.hasReadSoFar && recap.writesSoFarUpTo == nil)
        case .empty:
            // A season's first episode has the closed Last season row.
            return kind == .previously && recap.sections[.lastSeason]?.isOffered == true
        default:
            return false
        }
    }

    private func openedRecap() -> RecapModel? {
        guard let playback else { return nil }
        if let recap { return recap }
        let created = RecapModel(source: source(playback), api: api) { [moment, reportProgress] in
            // Playback may have moved back while the server took the report.
            guard let position = await reportProgress(), position <= moment().position + 0.5 else { return nil }
            return position
        }
        created.onLost = { [weak self] error in self?.lost(error) }
        recap = created
        return created
    }

    private func source(_ playback: Playback) -> RecapModel.Source {
        .player(contentId: playback.contentId, fileId: playback.fileId, attemptId: playback.attemptId)
    }

    func toggleLastSeason() {
        isLastSeasonOpen.toggle()
        openRowId = nil
        recap?.want(isLastSeasonOpen ? [.previously, .lastSeason] : [.previously])
    }

    /// What the IDs of Last season's rows begin with, which are listed among
    /// Previously on's.
    static let lastSeasonRow = "last-season"

    /// The recap the open row belongs to.
    var openRowKind: RecapModel.Kind? {
        openRowId.flatMap { $0.hasPrefix(Self.lastSeasonRow) ? .lastSeason : section.recapKind }
    }

    func toggleRow(_ id: String) {
        openRowId = openRowId == id ? nil : id
    }

    /// The app left the screen: nothing asks while nobody looks.
    func suspend() {
        isSuspended = true
        textDeadline = nil
        recap?.stop()
        linesTask?.cancel()
        earlierTask?.cancel()
    }

    func resume() {
        isSuspended = false
        guard isOpen else { return }
        if section == .justSaid {
            if justSaid == .loading { readLines() }
        } else {
            recap?.resume()
            if earlier?.isLoading == true { readEarlier() }
        }
    }

    // MARK: Moving

    /// After a move backwards nothing past the new position stays on screen.
    func positionChanged(to position: Double) {
        guard isOpen else { return }
        let movedBack = position < lastPosition - 1
        lastPosition = position
        if movedBack { recap?.movedBack() }
        let droppedSoFar = recap?.dropSoFar(beyond: position) ?? false
        if section == .soFar, droppedSoFar { return close() }
        guard section == .justSaid, Double(justSaidPoint) > position + 0.5 else { return }
        readLines(at: position)
    }

    // MARK: Just said

    private func readLines(at position: Double? = nil) {
        guard let playback else { return }
        var now = moment()
        if let position { now.position = position }
        justSaid = .loading
        justSaidLanguage = nil
        justSaidPoint = Int(WatchCompanionNumber.position(now.position))
        linesTask?.cancel()
        // The film can move from the Lock Screen. `resume()` reads then.
        guard !isSuspended else { return }
        linesTask = Task { [weak self] in
            await self?.followLines(playback, language: now.subtitleLanguage)
        }
    }

    private func followLines(_ playback: Playback, language: String?) async {
        var failures = 0
        while !Task.isCancelled {
            var wait: Double = 3
            do {
                let answer = try await api.watchDialogueLines(
                    contentId: playback.contentId, fileId: playback.fileId, at: justSaidPoint,
                    language: language, auth: owner()
                )
                guard !Task.isCancelled else { return }
                failures = 0
                justSaidLanguage = answer.fallback == true ? answer.language : nil
                switch answer.state {
                case .ready: return justSaid = .lines(answer.lines)
                case .noSubtitles: return justSaid = .noSubtitles
                case .failed: return justSaid = .failed
                case .preparing: break
                }
            } catch {
                guard !Task.isCancelled else { return }
                // Even the lines are gone, which no library switch does.
                if let loss = WatchCompanionError.loss(error) { return lost(loss, keeps: .none) }
                switch error {
                case WatchCompanionError.busy(let seconds):
                    wait = max(wait, seconds)
                    failures += 1
                default:
                    failures += 1
                }
                guard failures < 4 else { return justSaid = .failed }
            }
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    private func owner() async throws -> CapturedOrdinaryRequestAuth {
        if let auth { return auth }
        let captured = try await api.captureRequestOwner()
        auth = captured
        return captured
    }

    // MARK: Earlier episodes

    /// Pages through what is stored. It asks for nothing.
    func showEarlier() {
        openRowId = nil
        earlier = Earlier()
        readEarlier()
    }

    func showMoreEarlier() {
        guard var current = earlier, !current.isLoading else { return }
        current.isLoading = true
        current.hasFailed = false
        earlier = current
        readEarlier()
    }

    func closeEarlier() {
        earlierTask?.cancel()
        openRowId = nil
        earlier = nil
    }

    private func readEarlier() {
        guard let playback, let cursor = earlier.map(\.nextCursor) else { return }
        earlierTask?.cancel()
        earlierTask = Task { [weak self, api] in
            guard let self else { return }
            do {
                let page = try await api.watchCompanionEarlier(
                    contentId: playback.contentId, fileId: playback.fileId, cursor: cursor,
                    language: AppLanguage.displayedLanguage, auth: owner()
                )
                guard !Task.isCancelled, var current = earlier else { return }
                current.newest = current.episodes.count
                current.episodes += page.items
                current.nextCursor = page.nextCursor
                current.isLoading = false
                earlier = current
            } catch {
                guard !Task.isCancelled else { return }
                if let loss = WatchCompanionError.loss(error) { return lost(loss) }
                earlier?.isLoading = false
                earlier?.hasFailed = true
            }
        }
    }
}
#endif
