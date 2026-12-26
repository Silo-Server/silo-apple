import Foundation

/// Pure decisions for a receiver that serves several controllers at once.
/// Kept outside the tvOS conditional so the rules can be regression-tested
/// from the iOS test bundle; `TVControlReceiver` applies them.
enum SiloControlReceiverPolicy {
    /// Most controllers one TV keeps connected.
    static let maxControllers = 8

    /// What the admission rules need to know about a connected controller.
    struct ControllerSummary: Equatable {
        let id: UUID
        /// Order of acceptance; lower is older.
        let sequence: Int
        let didReceiveHello: Bool
        let passive: Bool
        var isAuthorized = true
        var isHandingOff = false
    }

    enum Admission: Equatable {
        case admit
        /// Admit after closing this controller to make room.
        case admitEvicting(UUID)
        case refuse
    }

    /// Whether a new connection fits. At the cap, a connection that never
    /// said hello goes first (likely half-open or a port scan), then a
    /// cross-server controller that isn't handing off (it can do nothing
    /// else, and nothing else times it out), then the oldest passive
    /// controller. A controller mid-handoff and an active one are never
    /// evicted by a stranger; the newcomer is refused instead.
    static func admission(existing: [ControllerSummary]) -> Admission {
        guard existing.count >= maxControllers else { return .admit }
        let byAge = existing.sorted { $0.sequence < $1.sequence }
        if let silent = byAge.first(where: { !$0.didReceiveHello }) {
            return .admitEvicting(silent.id)
        }
        if let idle = byAge.first(where: { !$0.isAuthorized && !$0.isHandingOff }) {
            return .admitEvicting(idle.id)
        }
        if let passive = byAge.first(where: { $0.passive && !$0.isHandingOff }) {
            return .admitEvicting(passive.id)
        }
        return .refuse
    }

    /// Other connections from the device that just said hello on
    /// `connection`. They are older sockets the device has abandoned (a
    /// Wi-Fi change, a return from background) whose heartbeat hasn't
    /// noticed yet, so the newest connection replaces them.
    static func connectionsReplaced(
        byHelloFrom deviceId: String,
        on connection: UUID,
        existing: [(id: UUID, deviceId: String?)]
    ) -> [UUID] {
        guard !deviceId.isEmpty else { return [] }
        return existing
            .filter { $0.id != connection && $0.deviceId == deviceId }
            .map(\.id)
    }

    /// Whether a handoff offer targets the server and profile this TV already
    /// has open, so playback can run under the TV's own identity with no
    /// device-login round-trip. Never applies while a borrowed temporary
    /// identity is active: ending that identity first stays the handoff's job.
    static func canUseOwnIdentity(
        authorizedAtHello: Bool,
        holdsTemporaryIdentity: Bool,
        signedIn: Bool,
        ownServerId: String?,
        ownServerIdentity: String?,
        ownProfileId: String?,
        offerServerId: String,
        offerServerIdentity: String?,
        offerProfileId: String
    ) -> Bool {
        guard authorizedAtHello,
              !holdsTemporaryIdentity,
              signedIn,
              let ownProfileId, !ownProfileId.isEmpty,
              ownProfileId == offerProfileId else { return false }
        return ServerRegistry.serversMatch(
            serverId: ownServerId, verifiedServerId: ownServerIdentity,
            serverId: offerServerId, verifiedServerId: offerServerIdentity
        )
    }

    /// Server and profile bound when a handoff offer qualified for the TV's
    /// own open identity. Verified again against both current server and
    /// profile at launch time so a server switch with a colliding profile ID
    /// cannot reuse stale readiness.
    struct OwnIdentityApproval: Equatable, Sendable {
        let serverId: String
        let serverIdentity: String?
        let profileId: String
    }

    /// A v2 launch plays under the temporary identity, so it is allowed only
    /// for the controller whose handoff produced the identity now active.
    /// Another controller's later handoff replaces the identity and with it
    /// every earlier controller's readiness.
    static func canLaunch(readyGeneration: UUID?, activeGeneration: UUID?) -> Bool {
        guard let readyGeneration, let activeGeneration else { return false }
        return readyGeneration == activeGeneration
    }

    /// Same check, also admitting a launch that was approved on the TV's own
    /// open profile (no temporary identity active, and the TV is still signed
    /// into that exact server and profile).
    static func canLaunch(
        readyGeneration: UUID?,
        activeGeneration: UUID?,
        ownIdentityApproval: OwnIdentityApproval?,
        currentOwnServerId: String?,
        currentOwnServerIdentity: String?,
        currentOwnProfileId: String?
    ) -> Bool {
        if canLaunch(readyGeneration: readyGeneration, activeGeneration: activeGeneration) {
            return true
        }
        guard activeGeneration == nil,
              let approval = ownIdentityApproval,
              !approval.profileId.isEmpty,
              let currentOwnProfileId, !currentOwnProfileId.isEmpty,
              approval.profileId == currentOwnProfileId else { return false }
        return ServerRegistry.serversMatch(
            serverId: approval.serverId, verifiedServerId: approval.serverIdentity,
            serverId: currentOwnServerId, verifiedServerId: currentOwnServerIdentity
        )
    }

    /// Keep the presented player when a phone replaces a title under the
    /// same handoff (or when both the player and the incoming launch run on
    /// the TV's own identity). Rebuilding its view would flash behind the
    /// cover or run the outgoing player's identity teardown while the
    /// replacement is starting.
    static func canReplaceInPlayer(
        playerGeneration: UUID?, activeGeneration: UUID?,
        playerIsDisposed: Bool, playerIsWatchParty: Bool, playerIsChannel: Bool,
        launchUsesOwnIdentity: Bool = false
    ) -> Bool {
        // A scheduled channel owns a tuner and cannot load a phone title
        // in place, even under the TV's own profile.
        guard !playerIsDisposed, !playerIsWatchParty, !playerIsChannel else { return false }
        if canLaunch(readyGeneration: playerGeneration, activeGeneration: activeGeneration) {
            return true
        }
        return launchUsesOwnIdentity && playerGeneration == nil && activeGeneration == nil
    }

    /// What becomes of the phone's identity when a player leaves the screen.
    enum PlayerExit: Equatable {
        /// The player wasn't playing under the active identity.
        case keepIdentity
        /// Another player is taking its place and plays under the identity.
        case handToNextPlayer(UUID)
        /// The title is over: give the TV its own identity back.
        case endIdentity(UUID)
    }

    /// A player that started under the active identity ends it when it
    /// leaves, unless a title is still presented. A launch that arrives while
    /// the previous title's cover is closing mounts its player twice: the
    /// first leaves at once and the second takes its place. Ending the
    /// identity for the first would fail the second with "the active server
    /// or profile changed", or start it under the TV's own profile.
    static func playerExit(
        playerGeneration: UUID?, activeGeneration: UUID?, presentationIsUp: Bool
    ) -> PlayerExit {
        guard let playerGeneration, playerGeneration == activeGeneration else { return .keepIdentity }
        return presentationIsUp ? .handToNextPlayer(playerGeneration) : .endIdentity(playerGeneration)
    }

    /// Whether an offer that matches the active identity (same server,
    /// profile and device ID) may reuse it without a new approval. Device IDs
    /// are self-reported, so the match alone proves nothing: reuse needs the
    /// connection that completed the handoff, or the resume token issued to
    /// it.
    static func mayReuseIdentity(
        offerMatchesIdentity: Bool,
        identityConnection: UUID?,
        connection: UUID,
        issuedResumeToken: String?,
        offeredResumeToken: String?
    ) -> Bool {
        guard offerMatchesIdentity else { return false }
        if identityConnection == connection { return true }
        guard let issuedResumeToken, let offeredResumeToken else { return false }
        return constantTimeEquals(issuedResumeToken, offeredResumeToken)
    }

    /// Whether a handoff must stop and ask before replacing what the TV is
    /// showing. Only a title playing under another profile needs consent.
    /// Controllers without `replace_confirmation` can't ask, so they keep
    /// the older newest-launch-wins behavior.
    static func needsReplaceConfirmation(
        titleOnScreen: Bool,
        playingUnderOfferedProfile: Bool,
        replaceConfirmed: Bool,
        controllerCanConfirm: Bool
    ) -> Bool {
        titleOnScreen && !playingUnderOfferedProfile && !replaceConfirmed && controllerCanConfirm
    }

    /// A confirmation covers only the title the user agreed to replace. If
    /// another one started while they decided, the TV asks again.
    static func confirmationCovers(
        onScreenContentId: String?,
        replaceConfirmed: Bool,
        replacingContentId: String?
    ) -> Bool {
        replaceConfirmed && replacingContentId == onScreenContentId
    }

    static func makeResumeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<4)
            .map { _ in String(format: "%016llx", generator.next() as UInt64) }
            .joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Per-controller command budget: a token bucket, so a stuck
    /// integration loop can't wedge the player while bursts of hardware
    /// volume steps still go through.
    struct CommandBudget {
        static let perSecond: Double = 20
        static let burst: Double = 40

        private var tokens = burst
        private var refilledAt: Date?
        private var noticedAt: Date?

        mutating func allow(at now: Date = Date()) -> Bool {
            if let refilledAt {
                let elapsed = max(0, now.timeIntervalSince(refilledAt))
                tokens = min(Self.burst, tokens + elapsed * Self.perSecond)
            }
            refilledAt = now
            guard tokens >= 1 else { return false }
            tokens -= 1
            return true
        }

        /// Whether a command over the budget gets an answer: once a second at
        /// most. Replying to every dropped command would only add to the flood.
        mutating func allowNotice(at now: Date = Date()) -> Bool {
            if let noticedAt, now.timeIntervalSince(noticedAt) < 1 { return false }
            noticedAt = now
            return true
        }
    }
}

/// Wakes a handoff's poll loop as soon as the phone signals `handoff_approved`
/// over LAN instead of sleeping through the server's `poll_after` interval.
/// Consumes the wakeup edge once so a still-pending server response never
/// spins in a tight loop. Kept outside `#if os(tvOS)` so iOS unit tests cover
/// the timing and cancellation rules.
@MainActor
final class SiloControlHandoffApprovalSignal {
    private var hasPendingWake = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Records the phone's `handoff_approved` signal and wakes any parked wait.
    func signalApproved() {
        hasPendingWake = true
        let current = waiters
        waiters.removeAll()
        for continuation in current.values {
            continuation.resume()
        }
    }

    /// Waits up to `timeout` for `signalApproved()`, returning immediately if
    /// the signal already arrived. Consumes the wakeup edge when it fires.
    func wait(upTo timeout: Duration) async throws {
        try Task.checkCancellation()
        if hasPendingWake {
            hasPendingWake = false
            return
        }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.resumeWaiter(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWaiter(id)
            }
        }
        try Task.checkCancellation()
        if hasPendingWake {
            hasPendingWake = false
        }
    }

    private func resumeWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}

/// Each appearance of a player action gets one ID shared by all controllers.
/// Scope changes (including a new occurrence in the same file) retire old IDs.
struct SiloControlActionRoster {
    struct Offer {
        let name: String
        let occurrence: String
        var remainingSeconds: Int? = nil
    }

    private struct Entry {
        let offer: Offer
        let id: String
        var consumed = false
    }

    private var entries: [Entry] = []
    private var sessionId: String?
    private var contentId: String?

    mutating func publish(_ offers: [Offer], session: String?, content: String?) -> [SiloControlContextAction] {
        if sessionId != session || contentId != content {
            entries.removeAll()
            sessionId = session
            contentId = content
        }
        entries = offers.map { offer in
            if let current = entries.first(where: {
                $0.offer.name == offer.name && $0.offer.occurrence == offer.occurrence
            }) {
                return Entry(offer: offer, id: current.id, consumed: current.consumed)
            }
            return Entry(offer: offer, id: UUID().uuidString)
        }
        return entries.compactMap { entry in
            guard !entry.consumed else { return nil }
            return SiloControlContextAction(id: entry.id, name: entry.offer.name, remainingSeconds: entry.offer.remainingSeconds)
        }
    }

    func offeredName(_ id: String) -> String? {
        entries.first { $0.id == id && !$0.consumed }?.offer.name
    }

    @discardableResult
    mutating func take(_ id: String) -> String? {
        guard let index = entries.firstIndex(where: { $0.id == id && !$0.consumed }) else { return nil }
        entries[index].consumed = true
        return entries[index].offer.name
    }
}

/// Each connection replays the first outcome of a tagged command only
/// while the same playback session is mounted.
struct SiloControlReceiptLog {
    /// In bytes. Phones send a UUID.
    static let longestId = 64

    private(set) var recent: [SiloControlCommandReceipt] = []
    private var session: String?

    mutating func resetIfChanged(session: String?) {
        guard session != self.session else { return }
        self.session = session
        recent.removeAll()
    }

    subscript(id: String) -> SiloControlCommandReceipt? {
        recent.first { $0.commandId == id }
    }

    enum Admission: Equatable {
        case perform, rateLimited, playbackChanged
        /// Its ID is too long to store or to send back.
        case unusableId
        /// Over the budget, and so was one that got an answer just now.
        case ignored
        case replay(SiloControlCommandReceipt)
    }

    mutating func admit(_ command: SiloControlCommand, receiptId: String?, session: String?,
                        budget: inout SiloControlReceiverPolicy.CommandBudget, at now: Date = Date()) -> Admission {
        resetIfChanged(session: session)
        // Every delivery counts, a repeated one too.
        let isWithinBudget = budget.allow(at: now)
        guard isWithinBudget || budget.allowNotice(at: now) else { return .ignored }
        if let receiptId {
            guard receiptId.utf8.count <= Self.longestId else { return .unusableId }
            // Over the budget as well, a repeat hears what it heard at first.
            if command.targets(session: session), let prior = self[receiptId] { return .replay(prior) }
        }
        guard isWithinBudget else { return .rateLimited }
        guard command.targets(session: session) else { return .playbackChanged }
        return .perform
    }

    mutating func record(_ receipt: SiloControlCommandReceipt) {
        guard self[receipt.commandId] == nil else { return }
        if recent.count >= 64 { recent.removeFirst() }
        recent.append(receipt)
    }
}

extension SiloControlCommand {
    func targets(session: String?) -> Bool {
        sessionId == nil || sessionId == session
    }
}
