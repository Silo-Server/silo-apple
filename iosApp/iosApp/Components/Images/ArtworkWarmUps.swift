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

    private static let maxConcurrent = 4

    private let destination: ImagePrefetcher.Destination
    private let priority: ImageRequest.Priority
    private let pipeline: ImagePipeline
    private let visibleArtwork: VisibleArtwork
    /// The next one to start first.
    private var waiting: [(key: Key, request: ImageRequest)] = []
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

    nonisolated func startPrefetching(with requests: [ImageRequest]) {
        Task { @MainActor in start(requests) }
    }

    nonisolated func stopPrefetching(with requests: [ImageRequest]) {
        Task { @MainActor in stop(requests) }
    }

    nonisolated func stopPrefetching() {
        Task { @MainActor in
            waiting = []
            for task in running.values { task.cancel() }
            running = [:]
        }
    }

    private func start(_ requests: [ImageRequest]) {
        var seen = Set(running.keys)
        let fresh = requests.compactMap { request -> (key: Key, request: ImageRequest)? in
            let key = Self.key(for: request)
            guard seen.insert(key).inserted else { return nil }
            var request = request
            request.priority = priority
            return (key, request)
        }
        if visibleArtwork.isHoldingBack {
            waiting.removeAll { seen.contains($0.key) }
            waiting.insert(contentsOf: fresh, at: 0)
        } else {
            let queued = Set(waiting.map(\.key))
            waiting += fresh.filter { !queued.contains($0.key) }
        }
        decodeFromDisk(fresh)
        startNext()
    }

    /// Artwork on disk needs no connection, so it doesn't queue for one.
    private func decodeFromDisk(_ requests: [(key: Key, request: ImageRequest)]) {
        Task {
            for (key, request) in requests where await isOnDisk(request) {
                // Stopped or already started meanwhile.
                guard let index = waiting.firstIndex(where: { $0.key == key }) else { continue }
                waiting.remove(at: index)
                try? await load(request)
            }
        }
    }

    private func stop(_ requests: [ImageRequest]) {
        let keys = Set(requests.map(Self.key))
        waiting.removeAll { keys.contains($0.key) }
        for key in keys { running.removeValue(forKey: key)?.cancel() }
        startNext()
    }

    /// Fills the free places once nothing is held back, so that the newest
    /// requests at that moment get them.
    private func startNext() {
        guard starting == nil else { return }
        starting = Task {
            await visibleArtwork.untilFree()
            starting = nil
            while running.count < Self.maxConcurrent, !waiting.isEmpty {
                let (key, request) = waiting.removeFirst()
                guard !isDecoded(request) else { continue }
                running[key] = Task { await download(request, key: key) }
            }
        }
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
            waiting.append((key, request))
            // It may have started before the disk was checked.
            decodeFromDisk([(key, request)])
        }
        startNext()
    }

    private func load(_ request: ImageRequest) async throws {
        switch destination {
        case .memoryCache: _ = try await pipeline.image(for: request)
        case .diskCache: _ = try await pipeline.data(for: request)
        }
    }

    private func isDecoded(_ request: ImageRequest) -> Bool {
        destination == .memoryCache && pipeline.cache.containsCachedImage(for: request, caches: .memory)
    }

    /// Whether the artwork's bytes are there, which every size decodes from.
    /// Not isolated, so the file lookup stays off the main thread.
    private nonisolated func isOnDisk(_ request: ImageRequest) async -> Bool {
        var original = request
        original.thumbnail = nil
        return pipeline.cache.containsData(for: original)
    }

    private static func key(for request: ImageRequest) -> Key {
        Key(imageID: request.imageID, thumbnail: request.thumbnail)
    }
}
#endif
