#if os(iOS) || os(tvOS)
import Foundation
import OSLog

/// One player's live session, from the pick of a channel to the stop. It
/// holds no player: ``LiveTVStreamPlayer`` opens the address it names and
/// tells it whether there is a picture.
///
/// - A new pick overtakes the one before it at once. Whatever an overtaken
///   start still makes is stopped once the newer one has its answer.
/// - A change names the session that has the picture, which is kept alive
///   until the new one is ready. Back on that channel, after a refusal or by
///   the viewer, its session goes on if it has not ended.
/// - Only this player's own starts end a session as `replaced`. One that such
///   a start had named, or that ends right after a change, is started again.
/// - A failed heartbeat changes nothing: the buffer plays on. Only when the
///   picture stops is the session read, or a new one started, after 1, 2, 4,
///   8 and then every 15 seconds, and at once when the network is back.
/// - Ten minutes after the last picture it stops, and the session with it,
///   also when the device slept meanwhile.
@MainActor
final class LiveTVStreamController {
    /// An address to play. `number` changes when it must be opened again.
    struct Load: Equatable {
        let url: URL
        let number: Int
        /// The channel's own stream, not a playlist.
        var isDirect = false
    }

    enum State: Equatable {
        case idle
        /// The channel is being opened for the first time.
        case starting
        case ready(Load)
        /// Trying again by itself.
        case waiting(LiveTVTrouble)
        /// The next try is the viewer's.
        case stopped(LiveTVTrouble)
    }

    /// What Play finds after a pause.
    enum Resumed {
        case goesOn
        /// The server closed the session because the pause outlasted it.
        case pausedTooLong
        /// The session ended for another reason.
        case restarted
    }

    private struct Held {
        let channel: LiveTVChannel
        let service: LiveTVStreamService
        /// When its start answered: the time to become ready counts from here.
        let since: Date
        let forms: LiveTVForms
        var session: LiveTVStreamSession
        /// The session it takes the place of. That one ends when this is ready.
        let replaces: String?
        var stalls = LiveTVStalls()
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo", category: "LiveTV"
    )

    /// Changes this close together settle on the last one.
    static let settle: TimeInterval = 0.3
    static let poll: TimeInterval = 1
    /// How long a channel may take to become ready, and a ready one to show a
    /// picture. The server itself gives up after 45 seconds: 40, and 5 more to
    /// load the viewer's extra buffer.
    static let startLimit: TimeInterval = 50
    static let pictureLimit: TimeInterval = 20
    /// The server says ready once it has a picture to begin at.
    static let directPictureLimit: TimeInterval = 10
    /// So many breaks this close together, and the channel's own stream does
    /// not suit this player.
    static let directBreaks: (count: Int, within: TimeInterval) = (3, 120)
    /// A stream that stalled but did not fail gets this long to go on by itself.
    static let stallLimit: TimeInterval = 8
    static let retry: [TimeInterval] = [1, 2, 4, 8, 15]
    /// For a channel that never started because its source does not answer.
    static let sourceRetry: [TimeInterval] = [5, 15, 30, 60]
    static let giveUp: TimeInterval = 10 * 60
    static let refusedStep: TimeInterval = 60
    /// Starts can reach the server in the wrong order. It then ends the newest
    /// one, which is told from any other end by how soon after the pick that
    /// happens. More than one older start can still be on its way.
    static let crossedStarts: (within: TimeInterval, tries: Int) = (10, 3)
    /// A picture that holds this long ends the trouble before it.
    static let steady: TimeInterval = 30

    private(set) var state = State.idle
    /// The channel the viewer is on.
    private(set) var channel: LiveTVChannel?
    /// Whether it has shown a picture since the viewer picked it.
    private(set) var hadPicture = false
    /// The session of the channel on screen.
    var session: LiveTVStreamSession? {
        held.flatMap { $0.channel.id == channel?.id ? $0.session : nil }
    }
    var recovering: Bool { troubleSince != nil }
    /// Told to the server at once: a long pause ends the session. A start on
    /// its way goes on, and the channel comes up paused. Nothing else is opened
    /// until ``resume()``.
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            pausedAt = isPaused ? scheduler.now : nil
            if isPaused { hasOutlasted = false }
            if let held { sendBeat(held) }
            if isPaused, case .waiting(let trouble) = state { rest(trouble) }
        }
    }

    var onChange: () -> Void = {}
    /// A change was refused, and the player is on its way back.
    var onRefusedChange: (LiveTVMessage) -> Void = { _ in }
    /// The channel to go back to is a scheduled one, which another player shows.
    var onReturnToScheduled: (LiveTVChannel) -> Void = { _ in }

    private let connect: @MainActor () async throws -> LiveTVStreamService
    private let scheduler: LiveTVScheduler
    /// Kept while the viewer watches. The next watch may be another profile's.
    private var service: LiveTVStreamService?
    /// The session that is or was playing. It can be that of the channel before.
    private var held: Held?
    /// The session of the channel on screen while it is `starting`.
    private var opening: Held?
    /// Unfinished sessions of earlier picks.
    private var overtaken: [Held] = []
    /// Going back to a channel after a refused change.
    private var isReturning = false
    /// The viewer's last change waits for another one before it is sent.
    private var isSettling = false
    private var pickedAt = Date.distantPast
    /// How often this pick was started again after ``crossedStarts``.
    private var crossings = 0
    /// Sessions that a start of this player named as the one to replace.
    private var named: Set<String> = []
    private var refusedChange: (channel: LiveTVChannel, at: Date)?
    /// Why the last change was refused.
    private(set) var refusal: LiveTVTrouble?
    /// The last channel with a picture, to go back to if the change is refused.
    private var previous: LiveTVChannel?
    /// What must finish before the next start: another player giving up its stream.
    private var earlier: Task<Void, Never>?
    /// The last start of this pick, when its answer was lost. It may have made
    /// a session, which the same attempt sent again answers. Never that of an
    /// earlier pick: two answers for one session would stop it as a leftover.
    private var unanswered: (pick: Int, replacing: String?, attempt: String, forms: LiveTVForms)?
    /// What the server has open for this player, as far as it is known.
    private(set) var openSessions = LiveTVOpenSessions()
    /// Starts without an answer yet, and stops on their way.
    private var grants: [UUID: Task<Void, Never>] = [:]
    private var stops: Set<UUID> = []
    /// Bumped by every pick, so that an answer for an earlier one is told apart.
    private var pick = 0
    /// Bumped by every read, and by what makes the answer to one pointless.
    private var reads = 0
    private var load: Load?
    private var tries = 0
    private var pausedAt: Date?
    /// The session ended because this pause was too long for it.
    private var hasOutlasted = false
    /// A new session was opened by itself since the last steady picture.
    private var hasRestarted = false
    private var troubleSince: Date?
    private var pictureSince: Date?
    private var lastPicture: Date?
    private var stalledSince: Date?
    private var streamFailed = false
    /// Whether the held session has shown a picture.
    private var sessionHadPicture = false
    /// What gave this pick no picture here.
    private var leavesOutHEVC = false
    /// The direct session given up at the last change, until there is another.
    private var released: String?
    private var leavesOutDirect = false
    private var directBreaks: [Date] = []
    /// They were asked for once more, as the server had nothing else.
    private(set) var triedFormsAgain = false
    /// The last start left out a form that this device takes.
    private var hasLastResort = false
    private var step: LiveTVTimer?
    private var beat: LiveTVTimer?

    init(
        scheduler: LiveTVScheduler,
        connect: @escaping @MainActor () async throws -> LiveTVStreamService
    ) {
        self.scheduler = scheduler
        self.connect = connect
    }

    // MARK: The viewer

    /// `scheduled` is the scheduled channel the viewer comes from, if any.
    func watch(_ next: LiveTVChannel, after earlier: Task<Void, Never>? = nil, from scheduled: LiveTVChannel? = nil) {
        refusedChange = nil
        // Also one the server has ready, and one on its way back from a
        // refusal: the next change may be refused too.
        var isReady: Bool { if case .ready = state { true } else { false } }
        if hadPicture || isReturning || isReady { previous = channel }
        if let scheduled { previous = scheduled }
        let changing = state != .idle || scheduled != nil
        self.earlier = earlier
        aim(at: next)
        letGo()
        set(.starting)
        guard changing else { return open() }
        isSettling = true
        later(Self.settle) { $0.open() }
    }

    /// Where channel up and down count from. A refused change puts the viewer
    /// back, and the same direction must not ask for that channel again. Any
    /// new pick ends this, and so does a minute without one.
    var stepOrigin: LiveTVChannel? {
        guard let refusedChange, scheduler.now.timeIntervalSince(refusedChange.at) < Self.refusedStep else { return channel }
        return refusedChange.channel
    }

    func tryAgain() {
        guard let channel, case .stopped = state else { return }
        aim(at: channel)
        set(.starting)
        open()
    }

    func leave() {
        refusedChange = nil
        pick += 1
        step?.cancel()
        channel = nil
        previous = nil
        isSettling = false
        named = []
        released = nil
        hadPicture = false
        troubleSince = nil
        release()
        isPaused = false
        service = nil
        load = nil
        set(.idle)
    }

    /// Waits until every known session is given up, but for no unanswered start.
    func stopped() async {
        while let id = stops.first { await grants[id]?.value }
    }

    /// Waits until no start is unanswered and every stop has been sent.
    func settled() async {
        while let grant = grants.values.first { await grant.value }
    }

    /// Play after a pause. When the session ended meanwhile, the channel is
    /// opened again, at live.
    func resume() -> Resumed {
        isPaused = false
        // The time of the pause is not time without a picture.
        troubleSince = nil
        lastPicture = nil
        guard case .ready(let load) = state else { return .goesOn }
        guard session == nil else {
            // It may have been opened during the pause, or have failed then.
            later(load.isDirect ? Self.directPictureLimit : Self.pictureLimit) { $0.pictureStopped(failed: true) }
            return .goesOn
        }
        hasRestarted = false
        restart(after: .unreachable)
        return hasOutlasted ? .pausedTooLong : .restarted
    }

    // MARK: The picture

    /// The stream is playing. Called again while it goes on.
    func pictureIsMoving() {
        hadPicture = true
        sessionHadPicture = true
        previous = nil
        isReturning = false
        stalledSince = nil
        streamFailed = false
        let now = scheduler.now
        let since = pictureSince ?? now
        pictureSince = since
        lastPicture = now
        guard session != nil else { return }
        if case .waiting = state, let load {
            reads += 1
            set(.ready(load))
        }
        if case .ready = state { step?.cancel() }
        if now.timeIntervalSince(since) >= Self.steady {
            troubleSince = nil
            tries = 0
            hasRestarted = false
        }
    }

    /// The stream ran out of picture (`failed`: it cannot go on by itself,
    /// `notReached`: for want of an answer).
    func pictureStopped(failed: Bool, notReached: Bool = false) {
        guard !isPaused else { return }
        pictureSince = nil
        stalledSince = stalledSince ?? scheduler.now
        streamFailed = streamFailed || failed
        guard case .ready = state else { return }
        // It may be the form that this player does not take. Any takes H.264.
        if session?.isDirect == true {
            let now = scheduler.now
            directBreaks = directBreaks.filter { now.timeIntervalSince($0) < Self.directBreaks.within } + [now]
            let hadNone = failed && !notReached && !sessionHadPicture
            // Where the server has nothing else, a break is only that.
            let keepsBreaking = directBreaks.count >= Self.directBreaks.count && !triedFormsAgain
            if hadNone || keepsBreaking { return leaveOutDirect() }
        } else if failed, !notReached, session != nil, !sessionHadPicture, held?.forms.hevc != nil {
            leavesOutHEVC = true
            return startInAnotherForm()
        }
        tryLater(.unreachable)
    }

    /// The channel goes on in a playlist, until the viewer picks it again.
    func leaveOutDirect() {
        leavesOutDirect = true
        switch state {
        case .ready, .waiting: if session?.isDirect == true { startInAnotherForm() }
        default: break
        }
    }

    private func startInAnotherForm() {
        guard let gone = held else { return }
        // The next start names the session, which keeps its place.
        set(.starting)
        drop()
        overtaken.append(gone)
        open()
    }

    /// The picture ran dry, and nobody asked for that.
    func stallBegan() {
        if session != nil { held?.stalls.begin(at: scheduler.now) }
    }

    /// It moves again, or the viewer has done something else.
    func stallEnded() { held?.stalls.end(at: scheduler.now) }

    /// The network, or the app, is back: whatever waits goes now.
    func hurry() {
        guard case .waiting = state, grants.isEmpty else { return }
        tries = 0
        goOn()
    }

    /// The events socket says a session of this profile is over.
    func sessionEnded(id: String, reason: String?) {
        if held?.session.id == id { ended(reason) }
        // Only the session itself says what an unfinished start was refused for.
        if opening?.session.id == id { read() }
    }

    // MARK: Starting

    private func aim(at next: LiveTVChannel) {
        pickedAt = scheduler.now
        crossings = 0
        pick += 1
        reads += 1
        step?.cancel()
        channel = next
        if previous?.id == next.id { previous = nil }
        hadPicture = false
        leavesOutHEVC = false
        leavesOutDirect = false
        directBreaks = []
        triedFormsAgain = false
        isPaused = false
        tries = 0
        hasRestarted = false
        troubleSince = nil
        pictureSince = nil
        lastPicture = nil
        stalledSince = nil
        streamFailed = false
        isReturning = false
        isSettling = false
        if let opening { overtaken.append(opening) }
        opening = nil
    }

    private func open() {
        guard let channel else { return }
        step?.cancel()
        step = nil
        isSettling = false
        // Back on the channel whose session is still held.
        if session != nil {
            overtaken.forEach(stop)
            overtaken = []
            return read()
        }
        let asked = pick
        let id = UUID()
        openSessions.begin(id)
        grants[id] = Task {
            await start(channel, asked: asked, grant: id)
            openSessions.answer(id, with: nil)
            grants[id] = nil
        }
    }

    private func start(_ channel: LiveTVChannel, asked: Int, grant: UUID, again: Bool = false) async {
        await earlier?.value
        guard asked == pick else { return }
        // The same attempt names the same session, even one given up since.
        let lost = unanswered.flatMap { $0.pick == asked ? $0 : nil }
        // Named also when it was let go: the start can come before that.
        let replacing = lost.map(\.replacing) ?? (held ?? overtaken.last)?.session.id ?? released
        if let replacing { named.insert(replacing) }
        let attempt = lost?.attempt ?? UUID().uuidString
        var forms = lost?.forms ?? LiveTVForms()
        unanswered = nil
        do {
            let service = if let service { service } else { try await connect() }
            guard asked == pick else { return }
            self.service = service
            if lost == nil {
                forms = service.forms(triedFormsAgain)
                if leavesOutHEVC {
                    forms.hevc = nil
                    forms.direct?.videoCodecs.removeAll { $0 == "hevc" }
                }
                if leavesOutDirect { forms.direct = nil }
            }
            hasLastResort = forms != service.forms(true)
            let session = try await service.start(channel.id, replacing, attempt, forms)
            openSessions.answer(grant, with: session.state == "ended" ? nil : session.id)
            let made = Held(channel: channel, service: service, since: scheduler.now, forms: forms, session: session,
                            replaces: replacing)
            guard asked == pick else {
                if session.state == "ended" { return }
                let isReady = session.state == "ready"
                // While the next pick settles, its start can still name this one.
                if isSettling, !isReady {
                    overtaken.append(made)
                } else if isSettling, held == nil || held?.session.id == replacing {
                    hold(made)
                } else {
                    stop(made)
                    if isReady, let replacing, held?.session.id == replacing { ended("replaced") }
                }
                return
            }
            overtaken.filter { $0.session.id != replacing }.forEach(stop)
            // The server gives up an unfinished start at once, but one that was
            // ready only when the new one is. Until then it still has to be stopped.
            overtaken.removeAll {
                guard $0.session.id != replacing || $0.session.state != "ready" else { return false }
                if $0.session.id == replacing { openSessions.end($0.session.id) }
                return true
            }
            opening = made
            follow(session)
        } catch {
            guard asked == pick else { return }
            if forms != LiveTVForms(), LiveTVTrouble.isInvalidRequest(error) {
                // An older server, as while a cluster is updated. It can be
                // too old for HEVC as well.
                if forms.direct != nil { leavesOutDirect = true } else { leavesOutHEVC = true }
                Task { await LiveTVFeatureStore.shared.refresh() }
                return await start(channel, asked: asked, grant: grant, again: again)
            }
            let trouble = LiveTVTrouble(error)
            if trouble == .unreachable { unanswered = (asked, replacing, attempt, forms) }
            overtaken.forEach(stop)
            overtaken = []
            // An overtaken start may still have the stream.
            let others = grants.filter { $0.key != grant }.values
            if case .limit = trouble, !again, !others.isEmpty {
                for other in others { await other.value }
                // Its answer may have come only now, and its stop with it.
                await stopped()
                await start(channel, asked: asked, grant: grant, again: true)
                return
            }
            LiveTVFeatureStore.shared.noteRefusal(error)
            refused(trouble)
        }
    }

    /// `session` is the newest word on the channel on screen.
    private func follow(_ session: LiveTVStreamSession) {
        switch session.state {
        case "ended":
            guard let made = opening else { return ended(session.endReason) }
            opening = nil
            openSessions.end(made.session.id)
            if let refusal = session.refusal {
                refused(LiveTVTrouble(refusal: refusal.type, code: refusal.code), wait: refusal.retryAfterSeconds)
            } else if session.endReason == "replaced", isOwnDoing(made.session.id) {
                open()
            } else {
                refused(LiveTVTrouble(endReason: session.endReason) ?? .notAnswering)
            }
        case "ready":
            // The server has ended the session this one replaces.
            if var ready = opening {
                opening = nil
                overtaken = []
                ready.session = session
                hold(ready)
                // Any stall was of the picture before, which this one replaces.
                stalledSince = nil
                streamFailed = false
            } else {
                held?.session = session
            }
            if !streamFailed, let stalledSince, scheduler.now.timeIntervalSince(stalledSince) < Self.stallLimit {
                later(Self.poll) { $0.read() }
                return
            }
            guard let held, let url = try? session.media(on: held.service.server) else { return finish(.failed) }
            let next = Load(url: url, number: (load?.number ?? 0) + 1, isDirect: session.isDirect)
            load = next
            stalledSince = nil
            streamFailed = false
            set(.ready(next))
            // The player can have asked for another form at once.
            guard state == .ready(next) else { return }
            later(next.isDirect ? Self.directPictureLimit : Self.pictureLimit) { $0.pictureStopped(failed: true) }
        default:
            // Opening, or reconnecting to its source.
            if let made = opening, scheduler.now.timeIntervalSince(made.since) > Self.startLimit {
                opening = nil
                stop(made)
                return refused(.notAnswering)
            }
            if troubleOutlasts(.notAnswering) { return }
            // The same playlist goes on afterwards. Leave the player time to notice.
            if stalledSince != nil { stalledSince = scheduler.now }
            if troubleSince != nil { set(.waiting(.notAnswering)) }
            later(Self.poll) { $0.read() }
        }
    }

    private func refused(_ trouble: LiveTVTrouble, wait: Int? = nil) {
        if hasLastResort, trouble.needsConversion, !triedFormsAgain {
            // The server does not convert, so this is all there is. It may
            // have been the network that kept its picture away, or a receiver
            // that left it out. A viewer who paused keeps the channel this way.
            leavesOutHEVC = false
            leavesOutDirect = false
            triedFormsAgain = true
            return open()
        }
        if trouble == .unreachable || (trouble.passes && previous == nil) { return tryLater(trouble, wait: wait) }
        // Nor is another channel opened for a viewer who paused.
        guard !isPaused, let back = previous, let asked = channel else { return finish(trouble) }
        refusal = trouble
        let message = LiveTVMessage.refusedChange(to: asked, for: trouble)
        guard back.isLive else {
            leave()
            onReturnToScheduled(back)
            refusedChange = (asked, scheduler.now)
            onRefusedChange(message)
            return
        }
        refusedChange = (asked, scheduler.now)
        aim(at: back)
        isReturning = true
        set(.starting)
        onRefusedChange(message)
        goOn()
    }

    // MARK: Trying again

    private func tryLater(_ trouble: LiveTVTrouble, wait asked: Int? = nil) {
        if isPaused { return rest(trouble) }
        noteTrouble()
        if troubleOutlasts(trouble) { return }
        let waits = trouble == .notAnswering && !hadPicture ? Self.sourceRetry : Self.retry
        let wait = max(waits[min(tries, waits.count - 1)], TimeInterval(asked ?? 0))
        tries += 1
        set(.waiting(trouble))
        later(wait) { $0.goOn() }
    }

    private func goOn() {
        // The device may have slept since the last try.
        if case .waiting(let trouble) = state, troubleOutlasts(trouble) { return }
        step?.cancel()
        if opening != nil || session != nil { read() } else { open() }
    }

    /// The session is over: open another at once, and after that no more
    /// often than any other try.
    private func restart(after trouble: LiveTVTrouble) {
        guard !hasRestarted else { return tryLater(trouble) }
        noteTrouble()
        if troubleOutlasts(trouble) { return }
        hasRestarted = true
        set(.waiting(trouble))
        open()
    }

    /// Paused while the channel was being brought back: what is left of the
    /// picture stays, and ``resume()`` goes on. Without one nothing can stay.
    private func rest(_ trouble: LiveTVTrouble) {
        guard hadPicture, let load else { return finish(trouble) }
        pick += 1
        reads += 1
        step?.cancel()
        troubleSince = nil
        if let opening { stop(opening) }
        opening = nil
        set(.ready(load))
    }

    /// Trouble begins with the last picture, however late it is noticed.
    private func noteTrouble() {
        troubleSince = troubleSince ?? lastPicture ?? scheduler.now
    }

    private func troubleOutlasts(_ trouble: LiveTVTrouble) -> Bool {
        guard let troubleSince, scheduler.now.timeIntervalSince(troubleSince) >= Self.giveUp else { return false }
        finish(trouble)
        return true
    }

    private func finish(_ trouble: LiveTVTrouble) {
        // Also what is still on its way comes to nothing.
        pick += 1
        reads += 1
        step?.cancel()
        previous = nil
        hadPicture = false
        troubleSince = nil
        release()
        set(.stopped(trouble))
    }

    // MARK: A running session

    private func read() {
        guard let reading = opening ?? held else { return }
        let id = reading.session.id
        reads += 1
        let asked = reads
        Task {
            do {
                let session = try await Self.answer { try await reading.service.read(id) }
                if asked == reads, (opening ?? held)?.session.id == id { follow(session) }
            } catch {
                guard asked == reads, (opening ?? held)?.session.id == id else { return }
                LiveTVFeatureStore.shared.noteRefusal(error)
                guard Self.isGone(error) else { return tryLater(.unreachable) }
                if opening == nil { return ended(nil) }
                opening = nil
                openSessions.end(id)
                refused(.notAnswering)
            }
        }
    }

    /// `next` is ready, which ends the session that it replaces.
    private func hold(_ next: Held) {
        drop()
        if let replaces = next.replaces { openSessions.end(replaces) }
        held = next
        released = nil
        sessionHadPicture = false
        scheduleBeat()
    }

    private func scheduleBeat() {
        guard let held else { return }
        beat?.cancel()
        beat = scheduler.schedule(after: TimeInterval(max(1, held.session.heartbeatIntervalSeconds))) { [weak self] in
            self?.sendBeat(held)
        }
    }

    private func sendBeat(_ beating: Held) {
        let id = beating.session.id
        var next = LiveTVHeartbeat(isPaused: isPaused)
        if beating.service.reportsStalls(), let held, held.session.id == id {
            let stalls = held.stalls.totals(at: scheduler.now)
            next.stallCount = stalls.count
            next.stalledMs = stalls.milliseconds
        }
        Task { [next] in
            do {
                let session = try await Self.answer { try await beating.service.heartbeat(id, next) }
                guard held?.session.id == id else { return }
                held?.session = session
                if session.state == "ended" { return ended(session.endReason) }
                onChange()
            } catch {
                if Self.isGone(error) {
                    let last = try? await Self.answer { try await beating.service.read(id) }
                    if held?.session.id == id { ended(last?.endReason) }
                    return
                }
                // The buffer plays on, and the next beat says more.
                LiveTVFeatureStore.shared.noteRefusal(error)
            }
            if held?.session.id == id { scheduleBeat() }
        }
    }

    /// The held session is over on the server.
    private func ended(_ reason: String?) {
        guard let gone = held else { return }
        drop()
        openSessions.end(gone.session.id)
        // The channel before, or one whose own start is still to come.
        guard gone.channel.id == channel?.id, !isSettling else { return }
        if let reason, let trouble = LiveTVTrouble(endReason: reason) {
            guard trouble == .replaced, isOwnDoing(gone.session.id) else { return refused(trouble) }
            hasRestarted = false
        }
        // Nothing is opened for a viewer who paused; Play does it. Everyone
        // else still counts as watching, also outside the app.
        if let pausedAt {
            hasOutlasted = (reason ?? "expired") == "expired"
                && scheduler.now.timeIntervalSince(pausedAt) >= gone.session.pauseLimit
            return
        }
        let trouble: LiveTVTrouble = reason == "upstream_lost" || reason == "ingest_ended" ? .notAnswering : .unreachable
        restart(after: trouble)
    }

    /// Whether a session of the channel on screen ended as `replaced` through
    /// a start the viewer has given up since.
    private func isOwnDoing(_ id: String) -> Bool {
        if named.remove(id) != nil { return true }
        guard crossings < Self.crossedStarts.tries,
              scheduler.now.timeIntervalSince(pickedAt) < Self.crossedStarts.within else { return false }
        crossings += 1
        return true
    }

    private func drop() {
        held = nil
        beat?.cancel()
    }

    private func release() {
        let sessions = [held, opening].compactMap { $0 } + overtaken
        drop()
        opening = nil
        overtaken = []
        sessions.forEach(stop)
    }

    /// A direct stream has no picture to go back to once the viewer changes the
    /// channel, and a source of one stream needs a moment between two. So that
    /// moment begins now, not when it is known which channel it will be.
    private func letGo() {
        guard let held, held.session.isDirect, let release = held.service.release else { return }
        drop()
        released = held.session.id
        stop(held, by: release)
    }

    private func stop(_ made: Held) { stop(made, by: made.service.stop) }

    private func stop(_ made: Held, by end: @escaping (String) async throws -> Void) {
        let grant = UUID()
        stops.insert(grant)
        grants[grant] = Task {
            do {
                do {
                    try await end(made.session.id)
                } catch where LiveTVTrouble.isInvalidRequest(error) {
                    // An older server of a cluster does not know `release`.
                    try await made.service.stop(made.session.id)
                }
                openSessions.end(made.session.id)
            } catch {
                if Self.isGone(error) { openSessions.end(made.session.id) } else { stopAgain(made) }
                Self.logger.notice("[CMP-TV] stop failed session=\(made.session.id, privacy: .public): \(MediaLogRedactor.sanitize(error), privacy: .public)")
            }
            stops.remove(grant)
            grants[grant] = nil
        }
    }

    /// The server did not confirm the stop. Nothing waits for these.
    private func stopAgain(_ made: Held, tries: Int = 0) {
        let waits = LiveTVOpenSessions.stopsAgain, isLast = tries == waits.count
        _ = scheduler.schedule(after: isLast ? LiveTVOpenSessions.lapse : waits[tries]) { [self] in
            guard !isLast else { return openSessions.end(made.session.id) }
            Task {
                do {
                    try await made.service.stop(made.session.id)
                    openSessions.end(made.session.id)
                } catch {
                    if Self.isGone(error) { openSessions.end(made.session.id) } else { stopAgain(made, tries: tries + 1) }
                }
            }
        }
    }

    // MARK: Helpers

    private func set(_ next: State) {
        state = next
        onChange()
    }

    private func later(_ delay: TimeInterval, _ run: @escaping @MainActor (LiveTVStreamController) -> Void) {
        step?.cancel()
        step = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            step = nil
            run(self)
        }
    }

    private static func isGone(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.status == 410 || problem.status == 404
    }

    /// A request on a dead connection must not hold up the next try.
    private static func answer(
        _ request: @escaping @MainActor () async throws -> LiveTVStreamSession
    ) async throws -> LiveTVStreamSession {
        try await withThrowingTaskGroup(of: LiveTVStreamSession.self) { group in
            group.addTask { try await request() }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let answer = try await group.next() else { throw URLError(.timedOut) }
            return answer
        }
    }
}
#endif
