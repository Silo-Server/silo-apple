#if !os(tvOS)
import Foundation
import Nuke

/// Keeps what is loaded ahead of need off the connection while the pictures
/// on screen take long to load.
///
/// A request's priority only orders what has not started. Downloads already
/// running share the connection, so on a slow one a few look-ahead posters
/// and one backdrop for a page nobody opened double the wait for the cards
/// on screen.
///
/// `AsyncImageView` reports each load it starts; a picture already in memory
/// starts none. Once the screen has been loading for `Limits.grace` without a
/// break, `loadAhead` starts nothing and stops what it runs, until the screen
/// is complete. Nuke keeps the bytes of a stopped download and resumes it
/// where the server allows that, as Silo's does.
@MainActor
final class VisibleArtwork {
    nonisolated static let shared = VisibleArtwork()

    struct Limits {
        /// On a fast connection one picture arrives sooner than this. Loads
        /// that overlap count together, though, so a fast scroll can hold
        /// look-ahead back there too.
        var grace: Duration = .milliseconds(250)
        /// How long one load can hold others back, so that a server that
        /// accepts a request and never answers doesn't end look-ahead.
        var longestHold: Duration = .seconds(15)
    }

    /// Thrown to a load that had to make way before it was done.
    struct Stopped: Error {}

    private let limits: Limits
    private var loading: Set<Int> = []
    private(set) var isHoldingBack = false
    private var grace: Task<Void, Never>?
    /// Cancels each load running in `loadAhead`.
    private var ahead: [Int: () -> Void] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var lastID = 0

    nonisolated init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// A view on screen started `task`. It counts until it succeeds, fails or
    /// is cancelled, as `LazyImage` does when its view leaves the screen.
    func began(_ task: ImageTask) {
        began { _ = try? await task.response }
    }

    func began(until ended: @escaping @MainActor () async -> Void) {
        let id = nextID()
        loading.insert(id)
        if loading.count == 1 { holdBackAfterGrace() }
        let limit = Task {
            try? await Task.sleep(for: limits.longestHold)
            guard !Task.isCancelled else { return }
            end(id)
        }
        Task {
            await ended()
            limit.cancel()
            end(id)
        }
    }

    /// Returns once nothing is held back.
    func untilFree() async {
        while isHoldingBack {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    /// Runs `load`, which downloads something not needed yet, once nothing is
    /// held back. Throws `Stopped` if a picture on screen needs the connection.
    func loadAhead<Value>(_ load: @escaping @MainActor () async throws -> Value) async throws -> Value {
        await untilFree()
        try Task.checkCancellation()
        let id = nextID()
        let attempt = Task { try await load() }
        ahead[id] = attempt.cancel
        do {
            let value = try await withTaskCancellationHandler {
                try await attempt.value
            } onCancel: {
                attempt.cancel()
            }
            ahead[id] = nil
            return value
        } catch {
            let wasStopped = ahead.removeValue(forKey: id) == nil
            throw wasStopped && !Task.isCancelled ? Stopped() : error
        }
    }

    private func nextID() -> Int {
        lastID += 1
        return lastID
    }

    private func holdBackAfterGrace() {
        grace = Task {
            try? await Task.sleep(for: limits.grace)
            guard !Task.isCancelled else { return }
            isHoldingBack = true
            let stopped = ahead
            ahead = [:]
            for cancel in stopped.values { cancel() }
        }
    }

    private func end(_ id: Int) {
        guard loading.remove(id) != nil, loading.isEmpty else { return }
        grace?.cancel()
        isHoldingBack = false
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }
}
#endif
