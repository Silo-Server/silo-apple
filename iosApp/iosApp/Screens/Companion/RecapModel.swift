#if !os(macOS)
import Foundation
import Observation

/// Reads the recaps the viewer opened, asks for the ones the server doesn't
/// have, and follows them until they are written.
///
/// Asking spends the server's AI budget, so every request uses up a permission,
/// and only the viewer gives one: by opening a recap or an episode, or with Try
/// again. The next read ties it to the file and the point it finds, and drops
/// it unless the recap is missing or being written then. What a later read
/// finds missing waits for the viewer.
///
/// One change does not wait: a recap that turns to another language before it
/// is written. The server could not read the subtitles it meant to use, so what
/// was asked for will never come. What the viewer did then covers one request
/// in the new language too, and never two in the same one. Android and Roku
/// follow the same rule.
///
/// One request runs at a time, and all of them stop with `stop()`.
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
        /// The video has no subtitles the server can read.
        case noSubtitles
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

    /// What a permission is for: one file, and for So far one point.
    private struct Place: Equatable {
        var fileId: String?
        var point: Int?
    }

    /// What the app may still ask for since the viewer opened a recap.
    private enum Permission {
        /// Nothing was read since. `again` is Try again, which also asks for a
        /// recap that failed.
        case given(again: Bool)
        /// The recap is missing.
        case recap(Place, again: Bool)
        /// The recap is there or on its way. Its translation comes with it.
        case translation(Place)

        /// Nothing was sent for it yet.
        var asksForRecap: Bool {
            switch self {
            case .given, .recap: true
            case .translation: false
            }
        }
    }

    /// A recap the viewer chose that is not written yet, and the languages that
    /// choice has used up. It outlives the permission, so that a refusal or a
    /// lost writer counts only for the language it was in.
    private struct Choice {
        var place: Place
        var used: Set<String> = []

        /// Only a language the server names, after another it named, is a new one.
        func isNew(_ language: String?) -> Bool {
            guard let language, !used.isEmpty else { return false }
            return !used.contains(language)
        }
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
    private(set) var point: Int? {
        didSet { hasReadSoFar = false }
    }
    /// Whether the server has answered for `point`. Opened again, So far shows
    /// what it had until then.
    @ObservationIgnored private(set) var hasReadSoFar = false

    private(set) var wanted: Set<Kind> = []
    /// Reading ended without an answer: what was being written may be ready,
    /// but nobody is looking any more.
    private(set) var isUnreachable = false
    private var refused: Set<Kind> = []
    private var waitsForServer: Set<Kind> = []
    private var originals: [Kind: WatchRecapSection]?
    @ObservationIgnored private var reading: Set<Kind> = []
    @ObservationIgnored private var permissions: [Kind: Permission] = [:]
    @ObservationIgnored private var choices: [Kind: Choice] = [:]
    /// Until when a busy server wants no request for a recap.
    @ObservationIgnored private var heldBack: [Kind: ContinuousClock.Instant] = [:]
    /// The episode the viewer opened whose translation may be asked for.
    @ObservationIgnored private(set) var episodeToTranslate: String?
    /// A request for a recap is on its way, and cutting it off could lose it.
    @ObservationIgnored private var isSending = false
    /// The viewer opened something meanwhile, which the next round reads.
    @ObservationIgnored private var startsOver = false
    /// The first moment to ask the server again, as it asked or after a failure.
    @ObservationIgnored private var nextRound: ContinuousClock.Instant?
    /// `nextRound` follows a failure, so something newly opened waits for it too.
    @ObservationIgnored private var isBackingOff = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cooldowns: [Kind: Task<Void, Never>] = [:]
    @ObservationIgnored private var auth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private let api: APIv2Client
    @ObservationIgnored let language: String
    /// Reports the player's position and returns the one the server accepted.
    @ObservationIgnored private let reportProgress: (@MainActor () async -> Double?)?
    /// Runs after each read, as part of the same round. Returns how long to
    /// wait before reading again, or nil when it needs no more.
    @ObservationIgnored var afterRead: (@MainActor () async throws -> Double?)?
    /// Runs when the title page's Play would start another file than before.
    @ObservationIgnored var onOtherFile: (@MainActor () -> Void)?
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

    /// The viewer opened these recaps. Opening one again may ask again. With
    /// `mayAsk` off they are only read, and Try again asks.
    func want(_ kinds: Set<Kind>, mayAsk: Bool = true) {
        guard kinds != wanted else { return }
        let opened = kinds.subtracting(wanted)
        for kind in opened {
            permit(kind, again: false)
            if !mayAsk { permissions[kind] = nil }
        }
        permissions = permissions.filter { kinds.contains($0.key) }
        choices = choices.filter { kinds.contains($0.key) }
        if opened.contains(.soFar), isPlayer { point = nil }
        if opened.contains(.lastSeason) || opened.contains(.soFar) { originals = nil }
        wanted = kinds
        isUnreachable = false
        run()
    }

    /// The viewer pressed Try again.
    func retry(_ kind: Kind) {
        guard case .failed(canRetry: true) = status(kind) else { return }
        permit(kind, again: true)
        isUnreachable = false
        if kind == .soFar, isPlayer { point = nil }
        run()
    }

    /// The viewer opened an episode of the timeline that is not translated, or
    /// closed it.
    func wantTranslation(ofEpisode id: String?) {
        episodeToTranslate = id
        if id != nil { run() }
    }

    /// The opened episode was read, and needs no request.
    func leaveEpisodeAsRead() { episodeToTranslate = nil }

    private func permit(_ kind: Kind, again: Bool) {
        permissions[kind] = .given(again: again)
        choices[kind] = nil
        refused.remove(kind)
    }

    func showOriginal(_ original: Bool) {
        originalFailed = false
        showsOriginal = original
        if !original || originals != nil {
            for kind in Kind.allCases { updateShown(kind, viewerAsked: true) }
        }
        run()
    }

    /// The viewer is on this recap's text, or on none.
    func setReading(only kind: Kind?) {
        for each in Kind.allCases { setReading(each, each == kind) }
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
        isSending = false
        startsOver = false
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

    /// The page learned which file Play starts. Whatever was read or permitted
    /// for another one goes. The caller reads again when this returns true.
    func playsFile(_ fileId: Int) -> Bool {
        source = .titlePage(contentId: source.contentId, fileId: fileId)
        guard !wanted.isEmpty, target?.fileId != String(fileId) else { return false }
        target = nil
        withdrawAll()
        forgetFile()
        return true
    }

    /// Reads again now.
    func refresh() { run() }

    /// The admin turned the feature off.
    func turnOff() {
        stop()
        lose(.off)
    }

    /// Playback moved back before the server had accepted the position So far
    /// was to cover. The next round reports the new one.
    func movedBack() {
        if wanted.contains(.soFar), point == nil, task != nil { run() }
    }

    /// Drops So far when its text goes past `position`. True when nothing is
    /// left of it. What the viewer just opened is read for the new position.
    func dropSoFar(beyond position: Double) -> Bool {
        let covered = max(
            shown[.soFar]?.upToSeconds ?? 0, sections[.soFar]?.upToSeconds ?? 0, isPlayer ? roundedPoint ?? 0 : 0
        )
        // The clock of a paused player can settle a moment earlier.
        guard Double(covered) > position + 0.5 else { return false }
        forgetSoFar()
        point = nil
        if case .given = permissions[.soFar] {
            if task != nil { run() }
            return false
        }
        permissions[.soFar] = nil
        choices[.soFar] = nil
        return true
    }

    private func withdrawAll() {
        permissions = [:]
        choices = [:]
    }

    private func forgetSoFar() {
        shown[.soFar] = nil
        sections[.soFar] = nil
        originals = nil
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
        case .empty: return section.hasNoSubtitles ? .noSubtitles : .empty
        // Last season sends its text only once it is opened.
        case .ready:
            guard section.sentences.isEmpty else { return .ready }
            return isUnreachable ? .failed(canRetry: true) : .loading
        }
    }

    private func canAskAgain(_ kind: Kind) -> Bool { !waitsForServer.contains(kind) }

    func sentences(_ kind: Kind) -> [WatchRecapSentence] { shown[kind]?.sentences ?? [] }

    /// Newer text is there and waits until the viewer has read the old.
    func holdsBackText(_ kind: Kind) -> Bool {
        guard !showsOriginal, let old = shown[kind], let new = sections[kind], !new.sentences.isEmpty else { return false }
        return old.sentences != new.sentences
    }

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

    /// The recaps that speak for a title page's translation. One can still be
    /// translating, or have failed, beside one that is translated: each says so.
    var translatedKinds: [Kind] {
        let notes = [Kind.previously, .soFar].compactMap { kind in translationNote(kind).map { (kind, $0) } }
        let waiting = notes.first { $0.1 == .translating }
        let failed = notes.first { $0.1 == .failed }
        let translated = notes.first { $0.1 != .translating && $0.1 != .failed }
        return [waiting, failed, translated].compactMap { $0?.0 }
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
        if isSending, !wanted.isEmpty {
            startsOver = true
            return
        }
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
                    withdrawAll()
                    episodeToTranslate = nil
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
        withdrawAll()
        episodeToTranslate = nil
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
        // Turned on again since.
        isOff = false
        apply(answer)
        if wanted.contains(.soFar) { hasReadSoFar = true }
        let wait = try await askForMissing()
        if startsOver { return startOver() }
        if showsOriginal, originals == nil, try await !loadOriginals() { return 1 }
        let isWriting = wait != nil || wanted.contains { kind in
            sections[kind]?.state == .preparing || sections[kind]?.translation?.state == .preparing
        }
        let followUp: Double?
        do {
            followUp = try await afterRead?()
        } catch {
            // The recap itself was read. One being written is waited for, whatever
            // else fails meanwhile, and the next round tries the rest again.
            guard isWriting, !Task.isCancelled, WatchCompanionError.loss(error) == nil else { throw error }
            followUp = WatchCompanionError.wait(after: error, failures: 0, step: 3)
        }
        hasAnswered = true
        if startsOver { return startOver() }
        if wait != nil || followUp != nil { return max(wait ?? 0, followUp ?? 0) }
        return isWriting ? 3 : nil
    }

    /// Reads what the viewer opened while a request was on its way.
    private func startOver() -> Double {
        startsOver = false
        return 0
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

    /// False when the original is of another recap than the one that shows, as
    /// after the viewer watched on elsewhere. Then the usual read comes first.
    private func loadOriginals() async throws -> Bool {
        do {
            let before = place(of: .soFar)
            let answer = try await read(original: true)
            try Task.checkCancellation()
            takeTarget(answer.target)
            // It gives no permission, but a failure it saw takes one away.
            var asWritten = [Kind.previously: answer.previously, .lastSeason: answer.lastSeason]
            asWritten[.soFar] = answer.soFar
            for kind in wanted where asWritten[kind]?.isComing != true {
                if case .given = permissions[kind] { continue }
                permissions[kind] = nil
            }
            for kind in wanted {
                if case .given = permissions[kind] { continue }
                let section = asWritten[kind]
                if section?.isUnwritten != true { choices[kind] = nil }
                // Its translation comes with it, as after any other read.
                if section?.state == .preparing, choices[kind]?.isNew(section?.language) == true {
                    permissions[kind] = .translation(place(of: kind))
                }
                // One that is missing is still to be asked for by the next read.
                if section?.state != .notStarted { useUp(section?.language, kind) }
            }
            guard place(of: .soFar) == before,
                  !wanted.contains(.soFar) || answer.soFar?.upToSeconds == sections[.soFar]?.upToSeconds else {
                showsOriginal = false
                originalFailed = true
                return false
            }
            originals = asWritten
            for kind in Kind.allCases { updateShown(kind, viewerAsked: true) }
        } catch {
            guard !Task.isCancelled else { throw error }
            if let loss = WatchCompanionError.loss(error) { throw loss }
            showsOriginal = false
            originalFailed = true
        }
        return true
    }

    /// What any read of a title page says of the file Play starts and of where
    /// the viewer resumes. Text of another file, or from past a point that
    /// moved back, goes even while it is read, and so does the permission to
    /// ask for it, which doesn't return with the point.
    private func takeTarget(_ new: WatchCompanionRead.Target?) {
        guard let new else { return }
        let old = target
        target = new
        if let old, old.fileId != new.fileId {
            forgetFile()
        }
        let covered = max(
            shown[.soFar]?.upToSeconds ?? 0, sections[.soFar]?.upToSeconds ?? 0, originals?[.soFar]?.upToSeconds ?? 0
        )
        if !isPlayer, Double(covered) > new.resumeSeconds + 0.5 { forgetSoFar() }
        permissions = permissions.filter { kind, permission in
            switch permission {
            case .given: true
            case .recap(let place, _), .translation(let place): place == self.place(of: kind)
            }
        }
        choices = choices.filter { kind, choice in
            if case .given = permissions[kind] { return true }
            return choice.place == place(of: kind)
        }
    }

    private func apply(_ answer: WatchCompanionRead) {
        takeTarget(answer.target)
        let before = outline
        let languages = sections.compactMapValues(\.language)
        hasEarlierEpisodes = answer.earlierAvailable == true
        sections[.previously] = answer.previously
        // A closed Last season answers without its text.
        sections[.lastSeason] = answer.lastSeason
        if wanted.contains(.soFar) { sections[.soFar] = answer.soFar }
        // The original of a recap that has changed since is read again.
        if outline != before { originals = nil }
        for kind in wanted { settlePermission(kind) }
        for kind in Kind.allCases {
            // Try again waited for the other language.
            if let old = languages[kind], let new = sections[kind]?.language, new != old { startCooldown(kind, nil) }
            if let section = sections[kind], section.state == .failed { startCooldown(kind, section.retryAfterSeconds) }
            updateShown(kind)
        }
    }

    private func forgetFile() {
        shown = [:]
        sections = [:]
        originals = nil
        episodeToTranslate = nil
        onOtherFile?()
    }

    /// Which recaps were read, without their text.
    private var outline: [Kind: [String]] {
        sections.filter { wanted.contains($0.key) }
            .mapValues { [$0.state.rawValue, $0.upToSeconds.map(String.init) ?? ""] }
    }

    private func updateShown(_ kind: Kind, viewerAsked: Bool = false) {
        let current = showsOriginal ? originals?[kind] ?? sections[kind] : sections[kind]
        guard let current, !current.sentences.isEmpty else {
            // A closed Last season omits its stored text. Otherwise only
            // the sentence being read can outlive a response without text.
            if reading.contains(kind) { return }
            if kind == .lastSeason, !wanted.contains(kind), current?.state == .ready { return }
            shown[kind] = nil
            return
        }
        if !viewerAsked, reading.contains(kind), let old = shown[kind], old.sentences != current.sentences { return }
        if shown[kind] != current { shown[kind] = current }
    }

    // MARK: Asking

    private func place(of kind: Kind) -> Place {
        Place(fileId: source.fileId.map(String.init) ?? target?.fileId, point: kind == .soFar ? roundedPoint : nil)
    }

    /// Follows a permission through the read that just came. A recap that is
    /// missing without one waits for the viewer, whoever left it unwritten.
    private func settlePermission(_ kind: Kind) {
        let section = sections[kind]
        settleChoice(kind, section)
        permissions[kind] = section.flatMap { permission(for: kind, after: $0) }
        // A recap that is still to be asked for uses its language up then.
        if permissions[kind]?.asksForRecap != true { useUp(section?.language, kind) }
        let isMissing = section?.state == .notStarted
            || (section?.state == .ready && section?.translation?.state == .notStarted)
        if isMissing, permissions[kind] == nil {
            refused.insert(kind)
        } else {
            refused.remove(kind)
        }
    }

    private func useUp(_ language: String?, _ kind: Kind) {
        if let language { choices[kind]?.used.insert(language) }
    }

    /// Gives the permission again when the recap has turned to another language,
    /// and takes it away for one it was already asked for in.
    private func settleChoice(_ kind: Kind, _ section: WatchRecapSection?) {
        let here = place(of: kind)
        var choice: Choice
        if case .given = permissions[kind] {
            choice = choices[kind] ?? Choice(place: here)
            choice.place = here
        } else if let known = choices[kind], known.place == here {
            choice = known
        } else {
            choices[kind] = nil
            return
        }
        if choice.isNew(section?.language) {
            if permissions[kind]?.asksForRecap != true { permissions[kind] = .recap(here, again: false) }
        } else if !choice.used.isEmpty, section?.state == .notStarted {
            permissions[kind] = nil
        }
        choices[kind] = section?.isUnwritten == true ? choice : nil
    }

    private func permission(for kind: Kind, after section: WatchRecapSection) -> Permission? {
        let here = place(of: kind)
        var asksForRecap = false
        var again = false
        switch permissions[kind] {
        case nil: return nil
        case .given(let isAgain): (asksForRecap, again) = (true, isAgain)
        case .recap(let place, let isAgain):
            guard place == here else { return nil }
            (asksForRecap, again) = (true, isAgain)
        case .translation(let place):
            guard place == here else { return nil }
        }
        switch section.state {
        case .notStarted: return asksForRecap ? .recap(here, again: again) : nil
        case .failed: return asksForRecap && again ? .recap(here, again: true) : nil
        case .preparing: return .translation(here)
        case .ready: return section.translation?.state == .notStarted ? .translation(here) : nil
        case .empty, .off: return nil
        }
    }

    private func askForMissing() async throws -> Double? {
        var wait: Double?
        for kind in Kind.allCases where wanted.contains(kind) {
            let next: Permission?
            switch permissions[kind] {
            case .recap(let place, _): next = .translation(place)
            case .translation where sections[kind]?.state == .ready: next = nil
            default: continue
            }
            // The server was too busy a moment ago. Another language, or the
            // recap opened again, is read on until it may be asked for.
            if let until = heldBack[kind], until > .now {
                wait = max(wait ?? 0, 3)
                continue
            }
            let body = try await prepare(kind)
            // From here it may have been sent, so it is not sent again.
            permissions[kind] = next
            useUp(sections[kind]?.language, kind)
            do {
                let answer = try await send(body)
                // Opened again meanwhile, it is another choice.
                if permissions[kind]?.asksForRecap != true {
                    // The server may have turned to another language since the read.
                    useUp(answer.section.language, kind)
                    if !answer.section.isUnwritten { choices[kind] = nil }
                }
                // An answer can say that it failed, like a read.
                if next != nil, case .translation = permissions[kind] {
                    permissions[kind] = permission(for: kind, after: answer.section)
                }
                let isWriting = answer.section.state == .preparing || answer.section.translation?.state == .preparing
                wait = max(wait ?? 0, isWriting ? answer.retryAfter ?? 3 : 0)
            } catch {
                guard !Task.isCancelled else { throw error }
                if let loss = WatchCompanionError.loss(error) { throw loss }
                if case WatchCompanionError.busy(let seconds) = error {
                    startCooldown(kind, Int(seconds.rounded(.up)))
                    heldBack[kind] = .now + .seconds(seconds)
                }
                // Opened again meanwhile, it has a new permission.
                if case .given = permissions[kind] {} else {
                    permissions[kind] = nil
                    refused.insert(kind)
                }
            }
            if startsOver { break }
        }
        return wait
    }

    /// The only call that spends. Whoever makes it has used up a permission.
    private func send(_ body: APIv2WatchRecapRequest) async throws -> WatchRecapReceipt {
        let auth = try await owner()
        try Task.checkCancellation()
        isSending = true
        // `stop()` has cleared it for a task that was cancelled.
        defer { if !Task.isCancelled { isSending = false } }
        let answer = try await api.requestRecap(contentId: source.contentId, body, auth: auth)
        try Task.checkCancellation()
        return answer
    }

    /// The request for a recap. A player first reports where it is: the server
    /// writes only for a playback, and only up to a position, it has accepted.
    private func prepare(_ kind: Kind) async throws -> APIv2WatchRecapRequest {
        var request = APIv2WatchRecapRequest(kind: kind.request, appLanguage: language)
        // The file that was read, also when the server chose it.
        request.fileId = source.fileId.map(String.init) ?? target?.fileId
        guard case .player(_, _, let attemptId) = source else { return request }
        guard let position = await reportProgress?() else { throw WatchCompanionError.busy(retryAfter: 2) }
        try Task.checkCancellation()
        request.playbackAttemptId = attemptId
        if kind == .soFar {
            guard let point, abs(position - Double(point)) < 25 else {
                // Playback has moved on. Nothing was sent: read for the new point.
                // A film that plays while the server reads its subtitles always
                // has, so a new language is asked for where playback is now.
                if choices[.soFar]?.used.isEmpty == false { permissions[.soFar] = .given(again: false) }
                self.point = nil
                throw WatchCompanionError.busy(retryAfter: 1)
            }
            request.atSeconds = point
        }
        return request
    }

    /// Asks for the translation of the episode the viewer opened. Returns
    /// how long to wait before reading it, or nil when it won't be written.
    func askForTranslation(ofEpisode episodeId: String) async throws -> Double? {
        guard episodeToTranslate == episodeId else { return nil }
        episodeToTranslate = nil
        var request = APIv2WatchRecapRequest(kind: .episode, appLanguage: language)
        request.fileId = source.fileId.map(String.init) ?? target?.fileId
        request.episodeId = episodeId
        do {
            let answer = try await send(request)
            return answer.section.translation?.state == .failed ? nil : answer.retryAfter ?? 1
        } catch {
            guard !Task.isCancelled else { throw error }
            if let loss = WatchCompanionError.loss(error) { throw loss }
            // The episode stays as written.
            return nil
        }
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

private extension WatchRecapSection {
    /// It is there, or being written.
    var isComing: Bool { state == .ready || state == .preparing }
    /// There can still be something to ask for.
    var isUnwritten: Bool { [.notStarted, .preparing, .failed].contains(state) }
}
#endif
