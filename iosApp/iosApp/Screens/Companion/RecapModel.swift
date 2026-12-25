#if !os(macOS)
import Foundation
import Observation

/// Reads the recaps the viewer opened, asks for the ones the server doesn't
/// have, and follows them until they are written.
///
/// Asking spends the server's AI budget, so nothing here asks for a recap that
/// is not in `wanted`, which only `want(_:)` fills: opening is the request.
/// Every round reads first, and each recap is asked for once. However that
/// request ends, only the viewer sends another, by opening the recap again or
/// with Try again. One request runs at a time, and all of them stop with
/// `stop()`.
@MainActor
@Observable
final class RecapModel {
    enum Kind: CaseIterable, Hashable, Sendable {
        case soFar, previously, lastSeason

        var request: WatchRecapKind {
            switch self {
            case .soFar: .soFar
            case .previously: .previously
            case .lastSeason: .lastSeason
            }
        }
    }

    enum Source: Equatable, Sendable {
        /// The server takes the profile's resume point. Without a file it
        /// takes the version Play starts.
        case titlePage(contentId: String, fileId: Int?)
        case player(contentId: String, fileId: Int, attemptId: String)

        var contentId: String {
            switch self {
            case .titlePage(let contentId, _), .player(let contentId, _, _): contentId
            }
        }

        var fileId: Int? {
            switch self {
            case .titlePage(_, let fileId): fileId
            case .player(_, let fileId, _): fileId
            }
        }
    }

    enum Status: Equatable {
        /// The first read has not answered.
        case loading
        case writing
        case ready
        case tooEarly
        case empty
        case off
        /// `canRetry` once the server would try again.
        case failed(canRetry: Bool)
    }

    /// What a recap says about its translation.
    enum TranslationNote: Equatable {
        case translating
        case failed
        case translated(from: String)
        case original
    }

    /// The least a video must have played for So far, and the step its points
    /// are rounded down to.
    static let earliestPoint = 120
    static let pointStep = 30

    private(set) var source: Source
    /// The recaps as last read.
    private(set) var sections: [Kind: WatchRecapSection] = [:]
    /// The recaps on screen. They fall behind `sections` while the viewer is
    /// reading: new text never replaces the sentence they are on.
    private(set) var shown: [Kind: WatchRecapSection] = [:]
    private(set) var target: WatchCompanionRead.Target?
    private(set) var hasEarlierEpisodes = false
    /// The first read has answered, or won't.
    private(set) var hasAnswered = false
    private(set) var isOff = false
    /// The viewer may no longer open the title.
    private(set) var isDenied = false
    private(set) var showsOriginal = false
    private(set) var originalFailed = false
    /// The position So far was asked for, in whole seconds.
    private(set) var point: Int?
    /// The position of the last read So far.
    @ObservationIgnored private var readPoint: Int?

    private(set) var wanted: Set<Kind> = []
    /// Reading ended without an answer: what was being written may be ready,
    /// but nobody is looking any more.
    private(set) var isUnreachable = false
    private var refused: Set<Kind> = []
    private var waitsForServer: Set<Kind> = []
    private var originals: [Kind: WatchRecapSection]?
    @ObservationIgnored private var reading: Set<Kind> = []
    /// Requests sent since the viewer opened the recap. Each is sent once.
    @ObservationIgnored private var asked: Set<String> = []
    /// The first moment to ask the server again, as it asked or after a failure.
    @ObservationIgnored private var nextRound: ContinuousClock.Instant?
    /// `nextRound` follows a failure, so something newly opened waits for it too.
    @ObservationIgnored private var isBackingOff = false
    @ObservationIgnored private var retrying: Set<Kind> = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cooldowns: [Kind: Task<Void, Never>] = [:]
    @ObservationIgnored private var auth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private let api: APIv2Client
    @ObservationIgnored private let language: String
    /// Reports the player's position and returns the one the server accepted.
    @ObservationIgnored private let reportProgress: (@MainActor () async -> Double?)?
    /// Runs after each read, as part of the same round. Returns how long to
    /// wait before reading again, or nil when it needs no more.
    @ObservationIgnored var afterRead: (@MainActor () async throws -> Double?)?
    /// Runs when the server takes the title or its recaps away.
    @ObservationIgnored var onLost: (@MainActor (WatchCompanionError) -> Void)?

    init(
        source: Source,
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        reportProgress: (@MainActor () async -> Double?)? = nil
    ) {
        self.source = source
        self.api = api
        self.reportProgress = reportProgress
        language = AppLanguage.displayedLanguage
    }

    // MARK: What the viewer does

    /// The viewer opened these recaps. Opening one again may ask again.
    func want(_ kinds: Set<Kind>) {
        guard kinds != wanted else { return }
        let opened = kinds.subtracting(wanted)
        for kind in opened { forgetRequests(for: kind) }
        if opened.contains(.soFar), isPlayer { point = nil }
        if opened.contains(.lastSeason) || opened.contains(.soFar) { originals = nil }
        wanted = kinds
        isUnreachable = false
        run()
    }

    /// The viewer pressed Try again.
    func retry(_ kind: Kind) {
        guard case .failed(canRetry: true) = status(kind) else { return }
        forgetRequests(for: kind)
        retrying.insert(kind)
        isUnreachable = false
        if kind == .soFar, isPlayer { point = nil }
        run()
    }

    func showOriginal(_ original: Bool) {
        originalFailed = false
        showsOriginal = original
        if !original || originals != nil {
            for kind in Kind.allCases { updateShown(kind, viewerAsked: true) }
        }
        run()
    }

    /// While the viewer reads a recap its text stays as it is.
    func setReading(_ kind: Kind, _ isReading: Bool) {
        if isReading {
            reading.insert(kind)
        } else if reading.remove(kind) != nil {
            updateShown(kind)
        }
    }

    /// Stops every request. `resume()` reads again.
    func stop() {
        task?.cancel()
        task = nil
    }

    func resume() {
        guard !wanted.isEmpty, task == nil else { return }
        run(isNews: false)
    }

    /// Another session of the same playback, as after a reconnect.
    func sourceChanged(to source: Source) {
        guard source != self.source else { return }
        self.source = source
        if task != nil { run() }
    }

    /// Reads again now, as for an episode the viewer opened.
    func refresh() { run() }

    /// Playback moved back before the server had accepted the position So far
    /// was to cover. The next round reports the new one.
    func movedBack() {
        if wanted.contains(.soFar), point == nil, task != nil { run() }
    }

    /// Drops So far when its text goes past `position`. True when it did.
    func dropSoFar(beyond position: Double) -> Bool {
        let covered = max(
            shown[.soFar]?.upToSeconds ?? 0, sections[.soFar]?.upToSeconds ?? 0, isPlayer ? roundedPoint ?? 0 : 0
        )
        // The clock of a paused player can settle a moment earlier.
        guard Double(covered) > position + 0.5 else { return false }
        shown[.soFar] = nil
        sections[.soFar] = nil
        originals = nil
        point = nil
        return true
    }

    // MARK: What the screen shows

    func status(_ kind: Kind) -> Status {
        if shown[kind]?.sentences.isEmpty == false { return .ready }
        if isOff { return .off }
        if isDenied { return .failed(canRetry: false) }
        if kind == .soFar, let point, point < Self.earliestPoint { return .tooEarly }
        guard let section = sections[kind] else {
            if isUnreachable || refused.contains(kind) { return .failed(canRetry: canAskAgain(kind)) }
            // A title page's answer leaves out what has nothing to recap.
            return target == nil ? .loading : .empty
        }
        switch section.state {
        case .preparing: return isUnreachable ? .failed(canRetry: true) : .writing
        case .notStarted:
            // It is being asked for, until the server says no.
            if refused.contains(kind) || isUnreachable { return .failed(canRetry: canAskAgain(kind)) }
            return wanted.contains(kind) ? .writing : .loading
        case .failed: return .failed(canRetry: canAskAgain(kind))
        case .off: return .off
        case .empty: return .empty
        // Last season sends its text only once it is opened.
        case .ready: return section.sentences.isEmpty ? .loading : .ready
        }
    }

    private func canAskAgain(_ kind: Kind) -> Bool { !waitsForServer.contains(kind) }

    func sentences(_ kind: Kind) -> [WatchRecapSentence] { shown[kind]?.sentences ?? [] }

    /// The point a newer So far is being written for while an older one shows.
    var writesSoFarUpTo: Int? {
        guard status(.soFar) == .ready, let section = sections[.soFar], section.exact == false,
              section.state == .preparing || section.state == .notStarted,
              !refused.contains(.soFar), !isUnreachable else { return nil }
        return roundedPoint
    }

    /// The newer So far stays unwritten: the older one is all there is.
    var newerSoFarFailed: Bool {
        guard status(.soFar) == .ready, let section = sections[.soFar], section.exact == false else { return false }
        return section.state == .failed || refused.contains(.soFar) || isUnreachable
    }

    /// Opened again, So far shows what it had until the server answers for the
    /// position playback is at now.
    var hasReadSoFar: Bool { point != nil && readPoint == point }

    /// So far's point rounded as the server rounds it.
    var roundedPoint: Int? {
        let seconds = point ?? target.map { Int($0.resumeSeconds) }
        return seconds.map { $0 - $0 % Self.pointStep }
    }

    func translationNote(_ kind: Kind) -> TranslationNote? {
        guard let section = sections[kind], let translation = section.translation, !sentences(kind).isEmpty else {
            return nil
        }
        switch translation.state {
        case .ready:
            if showsOriginal, originals != nil { return .original }
            return section.language.map { .translated(from: $0) }
        case .failed: return .failed
        case .preparing: return isUnreachable ? .failed : .translating
        case .notStarted: return refused.contains(kind) || isUnreachable ? .failed : .translating
        case .empty, .off: return nil
        }
    }

    // MARK: Requests

    /// The owner every request of this model names, so another profile never
    /// gets an answer meant for this one.
    func owner() async throws -> CapturedOrdinaryRequestAuth {
        if let auth { return auth }
        let captured = try await api.captureRequestOwner()
        auth = captured
        return captured
    }

    private var isPlayer: Bool {
        if case .player = source { true } else { false }
    }

    /// `isNews` is false when it only carries on, which keeps the server's wait.
    private func run(isNews: Bool = true) {
        stop()
        guard !wanted.isEmpty, !isDenied else { return }
        if isNews, !isBackingOff { nextRound = nil }
        task = Task { [weak self] in
            await self?.follow()
            guard !Task.isCancelled else { return }
            self?.task = nil
        }
    }

    private func follow() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                if let nextRound { try await Task.sleep(until: nextRound) }
                let wait = try await round()
                failures = 0
                isBackingOff = false
                nextRound = wait.map { .now + .seconds($0) }
                guard wait != nil else { return }
            } catch {
                guard !Task.isCancelled else { return }
                if let loss = WatchCompanionError.loss(error) { return lose(loss) }
                failures += 1
                hasAnswered = true
                guard failures < 4 else {
                    isUnreachable = true
                    return
                }
                var wait = Double(failures) * 2
                if case WatchCompanionError.busy(let seconds) = error { wait = max(wait, seconds) }
                nextRound = .now + .seconds(wait)
                isBackingOff = true
            }
        }
    }

    /// Nothing read so far may stay on screen or in memory.
    private func lose(_ error: WatchCompanionError) {
        isOff = error == .off
        isDenied = error == .denied
        shown = [:]
        sections = [:]
        originals = nil
        hasAnswered = true
        onLost?(error)
    }

    /// One read, and the requests it shows are missing. Returns how long to
    /// wait before the next round, or nil when there is nothing to wait for.
    private func round() async throws -> Double? {
        if isPlayer, wanted.contains(.soFar), point == nil {
            // The server recaps up to a position it has accepted.
            guard let position = await reportProgress?() else { throw WatchCompanionError.busy(retryAfter: 2) }
            try Task.checkCancellation()
            point = Int(WatchCompanionNumber.position(position))
        }
        if wanted == [.soFar], let point, point < Self.earliestPoint {
            hasAnswered = true
            return nil
        }
        let answer = try await read(original: false)
        try Task.checkCancellation()
        isUnreachable = false
        apply(answer)
        if wanted.contains(.soFar) { readPoint = point }
        let wait = try await askForMissing()
        if showsOriginal, originals == nil { try await loadOriginals() }
        let followUp = try await afterRead?()
        hasAnswered = true
        if wait != nil || followUp != nil { return max(wait ?? 0, followUp ?? 0) }
        let isWriting = wanted.contains { kind in
            sections[kind]?.state == .preparing || sections[kind]?.translation?.state == .preparing
        }
        return isWriting ? 3 : nil
    }

    private func read(original: Bool) async throws -> WatchCompanionRead {
        var titlePage = true
        var at: Int?
        if case .player = source {
            titlePage = false
            if wanted.contains(.soFar), let point, point >= Self.earliestPoint { at = point }
        }
        let answer = try await api.watchCompanion(
            contentId: source.contentId, fileId: source.fileId, titlePage: titlePage, at: at,
            opensLastSeason: wanted.contains(.lastSeason), original: original,
            language: language, auth: owner()
        )
        // The library's recaps were turned off since: an answer, not an error.
        if answer.isOff { throw WatchCompanionError.off }
        return answer
    }

    private func loadOriginals() async throws {
        do {
            let answer = try await read(original: true)
            originals = [.previously: answer.previously, .lastSeason: answer.lastSeason]
            originals?[.soFar] = answer.soFar
            for kind in Kind.allCases { updateShown(kind, viewerAsked: true) }
        } catch {
            guard !Task.isCancelled else { throw error }
            if let loss = WatchCompanionError.loss(error) { throw loss }
            showsOriginal = false
            originalFailed = true
        }
    }

    private func apply(_ answer: WatchCompanionRead) {
        if answer.target != nil { target = answer.target }
        hasEarlierEpisodes = answer.earlierAvailable == true
        sections[.previously] = answer.previously
        // A closed Last season answers without its text.
        sections[.lastSeason] = answer.lastSeason
        if wanted.contains(.soFar) { sections[.soFar] = answer.soFar }
        for kind in Kind.allCases {
            if let section = sections[kind], section.state == .failed { startCooldown(kind, section.retryAfterSeconds) }
            updateShown(kind)
        }
    }

    private func updateShown(_ kind: Kind, viewerAsked: Bool = false) {
        let current = showsOriginal ? originals?[kind] ?? sections[kind] : sections[kind]
        guard let current, !current.sentences.isEmpty else {
            // Text for nothing that is stored any more goes, but not from
            // under the viewer, and a closed Last season keeps its own.
            if !reading.contains(kind), sections[kind]?.isOffered != true { shown[kind] = nil }
            return
        }
        if !viewerAsked, reading.contains(kind), let old = shown[kind], old.sentences != current.sentences { return }
        if shown[kind] != current { shown[kind] = current }
    }

    // MARK: Asking

    private func askForMissing() async throws -> Double? {
        var wait: Double?
        for kind in Kind.allCases where wanted.contains(kind) {
            guard let request = missing(kind) else { continue }
            guard !asked.contains(request) else {
                // Accepted once and still not being written: its writer is gone.
                refused.insert(kind)
                continue
            }
            let body = try await prepare(kind)
            // From here it may have been sent, so it is not sent again.
            asked.insert(request)
            retrying.remove(kind)
            do {
                let answer = try await api.requestRecap(contentId: source.contentId, body, auth: owner())
                let isWriting = answer.section.state == .preparing || answer.section.translation?.state == .preparing
                wait = max(wait ?? 0, isWriting ? answer.retryAfter ?? 3 : 0)
            } catch {
                guard !Task.isCancelled else { throw error }
                if let loss = WatchCompanionError.loss(error) { throw loss }
                if case WatchCompanionError.busy(let seconds) = error {
                    startCooldown(kind, Int(seconds.rounded(.up)))
                }
                refused.insert(kind)
            }
        }
        return wait
    }

    /// The request for a recap. A player first reports where it is: the server
    /// writes only for a playback, and only up to a position, it has accepted.
    private func prepare(_ kind: Kind) async throws -> APIv2WatchRecapRequest {
        var request = APIv2WatchRecapRequest(kind: kind.request, appLanguage: language)
        request.fileId = source.fileId.map(String.init)
        guard case .player(_, _, let attemptId) = source else { return request }
        guard let position = await reportProgress?() else { throw WatchCompanionError.busy(retryAfter: 2) }
        try Task.checkCancellation()
        request.playbackAttemptId = attemptId
        if kind == .soFar {
            guard let point, abs(position - Double(point)) < 25 else {
                // Playback has moved on. Nothing was sent: read for the new point.
                self.point = nil
                throw WatchCompanionError.busy(retryAfter: 1)
            }
            request.atSeconds = point
        }
        return request
    }

    /// Names the request a recap still needs, or nil when it needs none.
    private func missing(_ kind: Kind) -> String? {
        guard let section = sections[kind] else { return nil }
        let point = kind == .soFar ? roundedPoint ?? 0 : 0
        switch section.state {
        case .failed where !retrying.contains(kind):
            return nil
        case .notStarted, .failed:
            return "\(kind) \(point)"
        case .ready:
            guard let translation = section.translation, translation.state == .notStarted else { return nil }
            return "\(kind) \(translation.language) \(point)"
        case .preparing, .empty, .off:
            return nil
        }
    }

    /// Asks once for the translation of an episode the viewer opened. Returns
    /// how long to wait before reading it, or nil when it won't be written.
    func askForTranslation(ofEpisode episodeId: String, into language: String) async throws -> Double? {
        guard asked.insert("\(episodeId) \(language)").inserted else { return nil }
        var request = APIv2WatchRecapRequest(kind: .episode, appLanguage: self.language)
        request.fileId = source.fileId.map(String.init) ?? target?.fileId
        request.episodeId = episodeId
        do {
            let answer = try await api.requestRecap(contentId: source.contentId, request, auth: owner())
            return answer.section.translation?.state == .failed ? nil : answer.retryAfter ?? 1
        } catch {
            guard !Task.isCancelled else { throw error }
            if let loss = WatchCompanionError.loss(error) { throw loss }
            // The episode stays as written.
            return nil
        }
    }

    private func forgetRequests(for kind: Kind) {
        asked = asked.filter { !$0.hasPrefix("\(kind) ") }
        refused.remove(kind)
        retrying.remove(kind)
    }

    private func startCooldown(_ kind: Kind, _ seconds: Int?) {
        cooldowns[kind]?.cancel()
        guard let seconds, seconds > 0, let wait = WatchCompanionNumber.wait(Double(seconds)) else {
            waitsForServer.remove(kind)
            return
        }
        waitsForServer.insert(kind)
        cooldowns[kind] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.waitsForServer.remove(kind)
        }
    }
}
#endif
