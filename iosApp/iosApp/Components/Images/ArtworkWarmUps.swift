#if !os(tvOS)
import Foundation
import Nuke

/// Loads artwork before a view asks for it, a few pictures at a time, like
/// Nuke's `ImagePrefetcher`, with two differences:
///
/// - Downloads make way for the pictures on screen (see `VisibleArtwork`)
///   and carry on by themselves afterwards, so callers need not ask again.
///   Artwork already on disk needs no connection and is decoded right away.
/// - Requests run in the order they were made, except that those made while
///   downloads are held back go first, the newest ahead, and downloads that
///   were stopped go last. A fast scroll queues warm-ups for every row it
///   passes, and the rows around where it ends are the ones asked for last.
@MainActor
final class ArtworkWarmUps {
    private struct Key: Hashable {
        let imageID: String?
        let thumbnail: ImageRequest.ThumbnailOptions?
    }

    private struct Pending {
        let key: Key
        let request: ImageRequest
        var checkedDisk = false
    }

    private static let maxConcurrent = 4

    private let destination: ImagePrefetcher.Destination
    private let priority: ImageRequest.Priority
    private let pipeline: ImagePipeline
    private let visibleArtwork: VisibleArtwork
    /// The next one to start first.
    private var waiting: [Pending] = []
    private var diskReads: [Key: Task<Void, Never>] = [:]
    private var running: [Key: Task<Void, Never>] = [:]
    private var starting: Task<Void, Never>?

    nonisolated init(
        destination: ImagePrefetcher.Destination,
        priority: ImageRequest.Priority,
        pipeline: ImagePipeline = .shared,
        visibleArtwork: VisibleArtwork = .shared
    ) {
        self.destination = destination
        self.priority = priority
        self.pipeline = pipeline
        self.visibleArtwork = visibleArtwork
    }

    func startPrefetching(with requests: [ImageRequest]) {
        var seen = Set(running.keys)
        let fresh = requests.compactMap { request -> Pending? in
            let key = Self.key(for: request)
            guard seen.insert(key).inserted else { return nil }
            var request = request
            request.priority = priority
            return Pending(key: key, request: request)
        }
        if visibleArtwork.isHoldingBack {
            waiting.removeAll { seen.contains($0.key) }
            waiting.insert(contentsOf: fresh, at: 0)
        } else {
            let queued = Set(waiting.map(\.key))
            waiting += fresh.filter { !queued.contains($0.key) }
        }
        startNext()
    }

    func stopPrefetching() {
        waiting = []
        for task in diskReads.values { task.cancel() }
        diskReads = [:]
        for task in running.values { task.cancel() }
        running = [:]
    }

    func stopPrefetching(with requests: [ImageRequest]) {
        let keys = Set(requests.map(Self.key))
        waiting.removeAll { keys.contains($0.key) }
        for key in keys {
            diskReads.removeValue(forKey: key)?.cancel()
            running.removeValue(forKey: key)?.cancel()
        }
        startNext()
    }

    private func startNext() {
        guard !waiting.isEmpty else { return }
        if visibleArtwork.isHoldingBack {
            if starting == nil {
                starting = Task {
                    await visibleArtwork.untilFree()
                    starting = nil
                    startNext()
                }
            }
        } else {
            while running.count < Self.maxConcurrent,
                  let index = waiting.firstIndex(where: { diskReads[$0.key] == nil }) {
                let next = waiting.remove(at: index)
                guard !isDecoded(next.request) else { continue }
                running[next.key] = Task { await download(next.request, key: next.key) }
            }
        }

        // Decode queued posters even when all download slots are busy or held.
        // A data-only warm-up has nothing left to do on a disk hit.
        guard destination == .memoryCache else { return }
        while diskReads.count < Self.maxConcurrent,
              let next = waiting.first(where: { !$0.checkedDisk && diskReads[$0.key] == nil }) {
            diskReads[next.key] = Task { await decodeFromDisk(next) }
        }
    }

    private func decodeFromDisk(_ next: Pending) async {
        var request = next.request
        request.options.insert(.returnCacheDataDontLoad)
        let decoded = (try? await load(request)) != nil
        // A stop may have been followed by a new request for the same key.
        guard !Task.isCancelled else { return }
        diskReads[next.key] = nil
        if let index = waiting.firstIndex(where: { $0.key == next.key }) {
            if decoded {
                waiting.remove(at: index)
            } else {
                // Missing, evicted or corrupt. Keep its place for a gated download.
                waiting[index].checkedDisk = true
            }
        }
        startNext()
    }

    private func download(_ request: ImageRequest, key: Key) async {
        var wasStopped = false
        do {
            try await visibleArtwork.loadAhead { try await self.load(request) }
        } catch {
            wasStopped = error is VisibleArtwork.Stopped
        }
        // A cancelled one has given its place back already.
        guard !Task.isCancelled else { return }
        running[key] = nil
        if wasStopped {
            waiting.append(Pending(key: key, request: request))
        }
        startNext()
    }

    private func load(_ request: ImageRequest) async throws {
        try Task.checkCancellation()
        switch destination {
        case .memoryCache:
            // Commit on the same actor as stopPrefetching and memory trimming.
            // A decode finishing concurrently with a warning must not refill it.
            var read = request
            read.options.insert(.disableMemoryCacheWrites)
            let response = try await pipeline.imageTask(with: read).response
            try Task.checkCancellation()
            pipeline.cache[request] = response.container
        case .diskCache: _ = try await pipeline.data(for: request)
        }
    }

    private func isDecoded(_ request: ImageRequest) -> Bool {
        destination == .memoryCache && pipeline.cache.containsCachedImage(for: request, caches: .memory)
    }

    private static func key(for request: ImageRequest) -> Key {
        Key(imageID: request.imageID, thumbnail: request.thumbnail)
    }
}
#endif
