#if os(iOS) || os(tvOS)
import Foundation

/// The TV channel on this screen, for ``SiloRemoteDevices``: what the server is
/// told of it, and what the server's commands do with it.
///
/// A channel has no session to read back on the server, so the reports follow
/// one rule. A viewing counts from its first picture until the server has
/// answered the stop of its stream.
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
    private var owner: CredentialOwnerSnapshot?
    private var ending: Task<Void, Never>?
    private var isObserving = false
    /// The last change of channel for every room. The server goes on naming the
    /// session from before it until it has the answer, also in a newer change or
    /// a Stop, whatever plays here by then.
    private struct Change {
        let named: String
        /// What is to play again when the next channel is refused.
        var before: (session: String, channel: LiveTVChannel)?
        var opening: String?
    }
    private var change: Change?
    private var caughtUpAt: ContinuousClock.Instant?

    /// A screen that fell behind goes to the live point by itself, but gets
    /// this long to arrive there. Internal for tests.
    var catchUpInterval = Duration.seconds(5)
    private static let look = Duration.milliseconds(50)
    /// How long a stop may take to be answered before nobody waits for it.
    private static let longestEnd: TimeInterval = 90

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
            _ = (stream.viewing, stream.hasComeUp, stream.paused, stream.behindLive, stream.isShared)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        update()
    }

    private func update() {
        let before = (reported, paused)
        if let viewing = stream.viewing, stream.hasComeUp, viewing.id != reported?.session {
            ending?.cancel()
            ending = nil
            reported = Viewing(session: viewing.id, channel: viewing.channelID)
            owner = currentOwner()
        } else if let reported, stream.viewing?.id != reported.session, ending == nil {
            ending = Task { [weak self, stream] in
                if stream.viewing == nil {
                    await stream.settled(within: Self.longestEnd)
                } else {
                    await stream.earlierEnded(within: Self.longestEnd)
                }
                guard let self, !Task.isCancelled else { return }
                ending = nil
                guard self.reported == reported, !isOn(reported.session) else { return }
                forget()
                onChange()
            }
        }
        stayLive()
        if before != (reported, paused) { onChange() }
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
        guard stream.isShared, stream.phase == .playing, !stream.paused, stream.behindLive else { return }
        if let caughtUpAt, caughtUpAt.duration(to: .now) < catchUpInterval { return }
        caughtUpAt = .now
        stream.catchUp()
        Task { [weak self, catchUpInterval] in
            try? await Task.sleep(for: catchUpInterval)
            self?.stayLive()
        }
    }

    // MARK: Commands

    /// Opens a channel where nothing plays. `mayOpen` says whether that still
    /// holds once the channel is found.
    func start(_ channel: String, as session: String, until deadline: ContinuousClock.Instant,
               mayOpen: @escaping () -> Bool = { true }) async -> Outcome {
        change = nil
        return await open(channel, as: session, until: deadline, mayOpen: mayOpen)
    }

    /// Whether a command for `session` is for what is on here.
    private func isMeant(_ session: String) -> Bool { isOn(session) || change?.named == session }

    /// Changes channel for every room, which wait for this screen. It goes back
    /// to the channel it had when the new one is refused.
    /// - Returns: What is on now, or nothing.
    func change(from session: String, to channel: String, as next: String,
                until deadline: ContinuousClock.Instant) async -> (outcome: Outcome, session: String?) {
        guard isMeant(session) else { return (.failed(reason: nil), nil) }
        // While the last change still opens, what was on before that counts.
        let isOpening = change?.named == session && isOn(change?.opening)
        if isOpening {
            stream.giveUpOpening(for: change?.before?.channel)
        } else {
            change = Change(named: session, before: stream.viewing.flatMap { viewing in stream.channel.map { (viewing.id, $0) } })
        }
        change?.opening = next
        let viewing = stream.viewing
        // Leaves the time to go back.
        let outcome = await open(channel, as: next, until: deadline - .seconds(25)) { [stream] in stream.viewing == viewing }
        guard outcome != .withdrawn, change?.opening == next else { return (.withdrawn, nil) }
        change?.opening = nil
        if outcome == .started { return (.started, next) }
        // The viewer went elsewhere, which is theirs and not the rooms'.
        guard isOn(next) || isOn(change?.before?.session) else { return (outcome, nil) }
        if let before = change?.before {
            if isOn(next) { stream.leaveFailedLaunch(for: before.channel) }
            let back = await opened(before.session, until: deadline)
            if back == .withdrawn { return (.withdrawn, nil) }
            if back == .started { return (outcome, before.session) }
        }
        _ = await stop(session, until: deadline)
        return (outcome, nil)
    }

    private func open(_ channel: String, as session: String, until deadline: ContinuousClock.Instant,
                      mayOpen: () -> Bool) async -> Outcome {
        let found = await store.channelToPlay(channel) { !Task.isCancelled && mayOpen() }
        guard !Task.isCancelled else { return .withdrawn }
        guard let found else { return .failed(reason: "channel_unavailable") }
        guard ContinuousClock.now < deadline, mayOpen(),
              stream.tune(found, store: store, viewingID: session) else { return .failed(reason: nil) }
        return await opened(session, until: deadline)
    }

    private func opened(_ session: String, until deadline: ContinuousClock.Instant) async -> Outcome {
        func reason(_ failure: LiveTVStreamPlayer.ControlFailure) -> Outcome {
            .failed(reason: failure.code == SiloControlChannelError.streamLimit ? "stream_limit_reached" : "channel_unavailable")
        }
        while !Task.isCancelled {
            guard isOn(session) else {
                // The player went back by itself, or the viewer elsewhere.
                guard let refused = stream.refusedViewing, refused.viewing.id == session else { return .failed(reason: nil) }
                return reason(.init(refused.trouble))
            }
            if stream.hasComeUp { return .started }
            if let failure = stream.launchFailure { return reason(failure) }
            guard ContinuousClock.now < deadline else { return .failed(reason: nil) }
            try? await Task.sleep(for: Self.look)
        }
        return .withdrawn
    }

    /// Closes `session`, also one that is still opening, or that a change of
    /// channel is replacing.
    /// - Returns: Whether the server has answered for everything that was open.
    func stop(_ session: String, until deadline: ContinuousClock.Instant) async -> Bool {
        if isMeant(session) { stream.stop() }
        change = nil
        guard await stream.settled(within: max(0, ContinuousClock.now.duration(to: deadline) / .seconds(1))) else { return false }
        if !isOn(reported?.session) { forget() }
        return true
    }
}
#endif
