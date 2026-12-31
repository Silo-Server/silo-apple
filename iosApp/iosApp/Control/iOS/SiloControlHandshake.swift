#if os(iOS)
import Foundation

/// Why a launch's profile handoff failed.
enum SiloControlHandoffError: LocalizedError, Equatable {
    case updateRequired
    case timedOut
    case cancelled(String)
    case identityChanged
    case invalidResponse
    /// The TV needs a sign-in, and the viewer never picked it.
    case notPicked
    /// The connection the handoff ran on closed, or the client moved to
    /// another one.
    case connectionClosed
    /// The TV is playing another profile's title. Resend the offer with
    /// `replaceConfirmed` once the user agrees.
    case replaceConfirmationRequired(SiloControlNowPlayingSummary?, message: String)

    var errorDescription: String? {
        switch self {
        case .updateRequired:
            return AppLanguage.string(.remoteErrorUpdateTv)
        case .timedOut:
            return AppLanguage.string(.remoteErrorProfileSlow)
        case .cancelled(let message):
            return message
        case .identityChanged:
            return AppLanguage.string(.remoteErrorIdentityChanged)
        case .invalidResponse:
            return AppLanguage.string(.remoteErrorProfileUnverified)
        case .notPicked:
            return AppLanguage.string(.remoteErrorChooseTvFirst)
        case .connectionClosed:
            return AppLanguage.string(.castRemoteErrorLostTv)
        case .replaceConfirmationRequired(_, let message):
            return message
        }
    }
}

/// What the phone waits for from the TV on one SiloControl connection: the
/// TV's hello, which fixes the protocol version, and the TV's replies to a
/// profile handoff offer.
///
/// `SiloControlClient` makes one per connection, feeds it that connection's
/// frames, and closes it when the connection goes away. Closing ends every
/// wait at once with `.connectionClosed`, so a TV that drops mid-handoff
/// fails the launch immediately rather than at the wait's deadline. A closed
/// handshake stays closed; the next connection gets a new one, so a launch
/// can never read another connection's hello or replies.
@MainActor
final class SiloControlHandshake {
    enum FirstReply: Equatable {
        case challenge(SiloControlHandoffChallenge)
        case ready(SiloControlHandoffReady)
    }

    private var isClosed = false
    private var receivedHello = false
    private var helloVersion: Int?
    /// `SiloControlFeature` names from the TV's hello.
    private var tvFeatures: Set<String> = []
    private(set) var handoffRequestId: String?
    private var challenge: SiloControlHandoffChallenge?
    private var ready: SiloControlHandoffReady?
    private var cancellation: SiloControlHandoffCancel?
    private let changes = SiloControlChangeSignal()

    /// Records the TV's hello, or a handoff reply to the pending offer, and
    /// wakes the waits. Replies to any other offer, and every other frame,
    /// are ignored.
    func receive(_ message: SiloControlMessage) {
        guard !isClosed else { return }
        switch message {
        case .hello(let hello):
            receivedHello = true
            helloVersion = SiloControlProtocol.negotiatedVersion(with: hello.supportedVersions)
            tvFeatures = Set(hello.features ?? [])
        case .handoffChallenge(let challenge):
            guard challenge.requestId == handoffRequestId else { return }
            self.challenge = challenge
        case .handoffReady(let ready):
            guard ready.requestId == handoffRequestId else { return }
            self.ready = ready
        case .handoffCancel(let cancel):
            guard cancel.requestId == handoffRequestId else { return }
            cancellation = cancel
        default:
            return
        }
        changes.notify()
    }

    /// Starts accepting replies to the offer `requestId`, dropping any
    /// earlier offer's.
    func beginHandoff(requestId: String) {
        handoffRequestId = requestId
        challenge = nil
        ready = nil
        cancellation = nil
        changes.notify()
    }

    /// Stops accepting handoff replies.
    func endHandoff() {
        handoffRequestId = nil
        challenge = nil
        ready = nil
        cancellation = nil
        changes.notify()
    }

    /// Fails every current and future wait with `.connectionClosed`.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        changes.notify()
    }

    /// Whether the TV's hello listed `feature`. False until the hello arrives.
    func tvSupports(_ feature: String) -> Bool {
        tvFeatures.contains(feature)
    }

    /// The protocol version the TV's hello agreed, or nil when the two
    /// devices share none or no hello arrives within `timeout`.
    func negotiatedVersion(within timeout: Duration) async throws -> Int? {
        do {
            return try await wait(within: timeout) { receivedHello ? .some(helloVersion) : nil }
        } catch SiloControlHandoffError.timedOut {
            return nil
        }
    }

    /// The TV's first reply to the offer `requestId`: a challenge to approve,
    /// or, when the TV already holds this phone's profile, a ready straight
    /// away.
    func firstReply(to requestId: String, within timeout: Duration) async throws -> FirstReply {
        try await wait(within: timeout) {
            try throwIfCancelled(requestId)
            if let ready, ready.requestId == requestId { return .ready(ready) }
            if let challenge, challenge.requestId == requestId { return .challenge(challenge) }
            return nil
        }
    }

    /// The TV's ready for the offer `requestId`, including one that arrived
    /// while the phone was still approving the challenge.
    func ready(for requestId: String, within timeout: Duration) async throws -> SiloControlHandoffReady {
        try await wait(within: timeout) {
            try throwIfCancelled(requestId)
            if let ready, ready.requestId == requestId { return ready }
            return nil
        }
    }

    /// Returns once the offer `requestId` can't be approved any more: the TV
    /// answered or withdrew it, a later offer took its place, the connection
    /// closed, or `timeout` passed.
    func offerEnds(_ requestId: String, within timeout: Duration) async {
        _ = try? await ready(for: requestId, within: timeout)
    }

    /// Throws when the TV withdrew the offer `requestId` or can't hear about it.
    func requireOpenOffer(_ requestId: String) throws {
        if isClosed { throw SiloControlHandoffError.connectionClosed }
        try throwIfCancelled(requestId)
    }

    private func throwIfCancelled(_ requestId: String) throws {
        guard handoffRequestId == requestId else { throw CancellationError() }
        guard let cancellation, cancellation.requestId == requestId else { return }
        let provided = cancellation.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = provided.isEmpty ? AppLanguage.string(.castRemoteErrorSetupCancelled) : provided
        if cancellation.reason == SiloControlHandoffCancelReason.replaceConfirmationRequired {
            throw SiloControlHandoffError.replaceConfirmationRequired(cancellation.nowPlaying, message: message)
        }
        throw SiloControlHandoffError.cancelled(message)
    }

    /// Returns `value()` once it's non-nil. Each frame and `close()` wakes
    /// the loop to check again; `close()`, the deadline and task
    /// cancellation end it.
    private func wait<Value>(
        within timeout: Duration,
        for value: () throws -> Value?
    ) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while true {
            if isClosed { throw SiloControlHandoffError.connectionClosed }
            if let value = try value() { return value }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SiloControlHandoffError.timedOut }
            await changes.nextChange(before: deadline)
        }
    }
}

/// Parks a main-actor wait until something it watches may have changed.
/// Producers call `notify()`. A parked wait also ends at its deadline or when
/// its task is cancelled. Waiters re-check their own condition after every
/// wake, so an early wake is harmless.
@MainActor
final class SiloControlChangeSignal {
    private var parked: [UUID: CheckedContinuation<Void, Never>] = [:]

    func nextChange(before deadline: ContinuousClock.Instant) async {
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(until: deadline)
            guard !Task.isCancelled else { return }
            self?.wake(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { parked[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake(id) }
        }
    }

    func notify() {
        let waiting = parked
        parked.removeAll()
        for continuation in waiting.values { continuation.resume() }
    }

    private func wake(_ id: UUID) {
        parked.removeValue(forKey: id)?.resume()
    }
}
#endif
