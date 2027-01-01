#if os(iOS) || os(tvOS)
import Foundation

/// The TV channel on this screen, for ``SiloRemoteDevices``: what the server is
/// told of it, and what the server's commands do with it.
///
/// A channel has no session to read back on the server, so the reports follow
/// one rule. A viewing counts from the moment it is on the screen until the
/// server has confirmed the end of everything that it had open there. Stalls
/// and new programs leave it. A failure, or a way back that only waits, ends it.
@MainActor
final class SiloRemoteChannel {
    struct Viewing: Equatable {
        let session: String
        let channel: String
    }

    enum Outcome: Equatable {
        case started
        /// `reason` is for the server.
        case failed(reason: String?)
        /// Nobody waits for it any more.
        case withdrawn
    }

    private let store: LiveTVStore
    let stream: LiveTVStreamPlayer
    private let currentOwner: () -> CredentialOwnerSnapshot?
    /// The report would be another one now.
    var onChange: () -> Void = {}

    private(set) var reported: Viewing?
    private var wasPaused = false
    private var owner: CredentialOwnerSnapshot?
    private var ending: Task<Void, Never>?
    private var isObserving = false
    /// The last change of channel for every room. The server goes on naming the
    /// session from before it until it has the answer, also in a newer change or
    /// a Stop, whatever plays here by then.
    private struct Change {
        let named: String
        /// What is to play again when the next channel is refused.
        let before: (session: String, channel: LiveTVChannel)?
        var opening: String?
        /// The viewings that it opened. Once the viewer has gone on to another
        /// one, `named` is not about what is on.
        var opened: Set<String> = []
    }
    private var change: Change?
    /// How often this screen has gone to the live point since it was there.
    private var catchUps = (count: 0, last: ContinuousClock.now)

    /// A screen that fell behind goes to the live point by itself, but gets
    /// this long to arrive there. Internal for tests.
    var catchUpInterval = Duration.seconds(5)
    private static let look = Duration.milliseconds(50)
    /// When it does not help, more of it only breaks the sound.
    private static let mostCatchUps = 3
    /// How long a command waits for the end of the channel before.
    /// Internal for tests.
    var longestEnd = Duration.seconds(10)

    init(store: LiveTVStore, stream: LiveTVStreamPlayer? = nil, owner: @escaping () -> CredentialOwnerSnapshot?) {
        self.store = store
        self.stream = stream ?? store.stream
        currentOwner = owner
    }

    /// Whether `session` is on here, also while it still opens.
    func isOn(_ session: String?) -> Bool { session != nil && stream.viewing?.id == session }

    // MARK: Reports

    func observe() {
        guard !isObserving else { return }
        isObserving = true
        follow()
    }

    private func follow() {
        withObservationTracking {
            _ = (stream.viewing, stream.hasComeUp, stream.paused, stream.behindLive, stream.isShared, stream.hasGivenUpStream)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        update()
    }

    private func update() {
        let before = reported
        if let viewing = stream.viewing, stream.hasComeUp, reported == nil || viewing.id == reported?.session {
            ending?.cancel()
            ending = nil
            report(viewing)
        } else if let reported, ending == nil, !isOn(reported.session) || stream.hasGivenUpStream {
            // What failed here is over too, though its card stays.
            if isOn(reported.session), stream.controlFailure != nil { stream.noteEnd(of: reported.session) }
            ending = Task { [weak self, stream] in
                _ = await stream.hasEnded(reported.session)
                guard let self, !Task.isCancelled else { return }
                ending = nil
                guard self.reported == reported else { return }
                forget()
                // The next channel may have come up since.
                update()
                onChange()
            }
        }
        stayLive()
        guard before != reported || wasPaused != paused else { return }
        wasPaused = paused
        onChange()
    }

    private func report(_ viewing: LiveTVViewing) {
        guard reported?.session != viewing.id else { return }
        reported = Viewing(session: viewing.id, channel: viewing.channelID)
        owner = currentOwner()
    }

    private func forget() {
        reported = nil
        owner = nil
    }

    private var paused: Bool { isOn(reported?.session) && stream.paused }

    /// What `sync` says of it. A phone's borrowed login plays here for another
    /// profile, whose devices this is not.
    func report(for account: CapturedOrdinaryRequestAuth) -> SiloRemoteSync? {
        guard let reported, owner?.matches(account) == true else { return nil }
        return SiloRemoteSync(sessionId: reported.session, paused: paused, channelId: reported.channel)
    }

    /// Together with others nobody rewinds, so a screen that fell behind has
    /// only stalled.
    private func stayLive() {
        guard stream.isShared, stream.phase == .playing, !stream.paused else { return }
        let hadTime = catchUps.last.duration(to: .now) >= catchUpInterval
        guard stream.behindLive else {
            // Going there says so at once. Only where it is some time later counts.
            if hadTime { catchUps.count = 0 }
            return
        }
        guard catchUps.count < Self.mostCatchUps, catchUps.count == 0 || hadTime else { return }
        catchUps = (catchUps.count + 1, .now)
        stream.catchUp()
        Task { [weak self, catchUpInterval] in
            repeat { try? await Task.sleep(for: catchUpInterval) } while self?.stream.isMeasured == false
            self?.stayLive()
        }
    }

    // MARK: Commands

    /// Opens a channel where nothing plays, for as long as `isWanted`.
    func start(_ channel: String, as session: String, until deadline: ContinuousClock.Instant,
               while isWanted: @escaping () -> Bool = { true }) async -> Outcome {
        change = nil
        return await open(channel, as: session, until: deadline, while: isWanted)
    }

    /// Whether a command for `session` is for what is on here.
    private func isMeant(_ session: String) -> Bool {
        if isOn(session) { return true }
        guard let change, change.named == session else { return false }
        return stream.viewing.map { change.opened.contains($0.id) || $0.id == change.before?.session } ?? true
    }

    /// Changes channel for every room, which wait for this screen. It goes back
    /// to the channel it had when the new one is refused.
    /// - Returns: What is on now, or nothing.
    func change(from session: String, to channel: String, as next: String, until deadline: ContinuousClock.Instant,
                while isWanted: @escaping () -> Bool = { true }) async -> (outcome: Outcome, session: String?) {
        guard isMeant(session) else { return (.failed(reason: nil), nil) }
        let last = change.flatMap { $0.named == session ? $0 : nil }
        let isOpening = isOn(last?.opening) && !stream.hasComeUp
        // While the last change still opens, what was on before that counts.
        var this = (isOpening || stream.isHolding ? last : nil) ?? Change(named: session, before: channelBefore)
        this.opening = next
        this.opened.insert(next)
        change = this
        if isOpening { stream.giveUpOpening(for: this.before?.channel) }
        let viewing = stream.viewing
        // Leaves the time to go back.
        let outcome = await open(channel, as: next, until: deadline - .seconds(25)) { [weak self, stream] in
            isWanted() && self?.change?.opening == next && (stream.viewing == viewing || stream.viewing?.id == next)
        }
        guard outcome != .withdrawn, change?.opening == next else { return (.withdrawn, nil) }
        change?.opening = nil
        if outcome == .started { return (.started, next) }
        // It never left the channel, which can play on in the small window.
        if let before = this.before, isOn(before.session), stream.hasComeUp { return (outcome, before.session) }
        if let before = this.before, isOn(next) || isOn(before.session), isWanted() {
            if isOn(next) || stream.isHolding { stream.leaveLaunch(for: before.channel, hasFailed: true) }
            let back = await opened(before.session, until: deadline, while: isWanted)
            if back == .withdrawn { return (.withdrawn, nil) }
            if back == .started { return (outcome, before.session) }
        }
        // The viewer went elsewhere, which is theirs and not the rooms'.
        guard isOn(next) || isOn(this.before?.session) else { return (outcome, nil) }
        _ = await stop(session, until: deadline)
        return (outcome, nil)
    }

    /// The channel that is on. One that never came up is nothing to go back to.
    private var channelBefore: (session: String, channel: LiveTVChannel)? {
        guard let viewing = stream.viewing, let channel = stream.channel,
              stream.hasComeUp || viewing.id == reported?.session else { return nil }
        return (viewing.id, channel)
    }

    /// `isWanted` is asked again after every wait.
    private func open(_ channel: String, as session: String, until deadline: ContinuousClock.Instant,
                      while isWanted: () -> Bool) async -> Outcome {
        func isStillWanted() -> Bool { !Task.isCancelled && ContinuousClock.now < deadline && isWanted() }
        let found = await store.channelToPlay(channel, while: isStillWanted)
        guard !Task.isCancelled else { return .withdrawn }
        guard isStillWanted() else { return .failed(reason: nil) }
        guard let found else { return .failed(reason: "channel_unavailable") }
        let before = reported?.session
        guard stream.tune(found, store: store, viewingID: session) else { return .failed(reason: nil) }
        let outcome = await opened(session, until: deadline, while: isWanted)
        guard outcome == .started, let before, before != session else { return outcome }
        // The answer tells the server that the channel before is over, which
        // it is as soon as this one is ready. Only a stop that failed takes
        // longer, and that does not keep the rooms from the channel that is on.
        _ = await stream.hasEnded(before, before: min(.now + longestEnd, deadline))
        guard !Task.isCancelled else { return .withdrawn }
        guard isStillWanted(), let viewing = stream.viewing, viewing.id == session else { return .failed(reason: nil) }
        if let failure = stream.launchFailure { return .failed(reason: Self.reason(failure)) }
        guard stream.hasComeUp else { return .failed(reason: nil) }
        ending?.cancel()
        ending = nil
        report(viewing)
        return .started
    }

    private static func reason(_ failure: LiveTVStreamPlayer.ControlFailure) -> String {
        failure.code == SiloControlChannelError.streamLimit ? "stream_limit_reached" : "channel_unavailable"
    }

    private func opened(_ session: String, until deadline: ContinuousClock.Instant, while isWanted: () -> Bool) async -> Outcome {
        while !Task.isCancelled {
            guard isOn(session) else {
                // The player went back by itself, or the viewer elsewhere.
                guard let refused = stream.refusedViewing, refused.viewing.id == session else { return .failed(reason: nil) }
                return .failed(reason: Self.reason(.init(refused.trouble)))
            }
            if stream.hasComeUp { return .started }
            if let failure = stream.launchFailure { return .failed(reason: Self.reason(failure)) }
            guard ContinuousClock.now < deadline, isWanted() else { return .failed(reason: nil) }
            try? await Task.sleep(for: Self.look)
        }
        return .withdrawn
    }

    /// The profile or the app has left, and nobody carries the change on. What
    /// it was opening must not come back by itself. The channel before it stays
    /// if it still plays.
    func abandonChange() {
        defer { change = nil }
        guard let change, !stream.hasComeUp, isOn(change.opening) || stream.isHolding else { return }
        stream.stop()
    }

    /// Closes `session`, also one that is still opening, or that a change of
    /// channel is replacing.
    /// - Returns: Whether the server has confirmed the end of everything that
    ///   was open.
    func stop(_ session: String, until deadline: ContinuousClock.Instant) async -> Bool {
        if isMeant(session) { stream.stop() }
        change = nil
        guard await stream.hasEnded(before: deadline) else { return false }
        if !isOn(reported?.session) { forget() }
        return true
    }
}
#endif
