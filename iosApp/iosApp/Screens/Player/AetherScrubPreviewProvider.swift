import AetherEngine
import CoreGraphics
import Foundation
import os

/// What scrub previews ask of the engine.
@MainActor
protocol ScrubPreviewEngine: AnyObject {
    var supportsCacheBackedStills: Bool { get }
    func scrubThumbnail(atSeconds seconds: Double, maxWidth: Int) async -> CGImage?
    func scrubPreviewFrame(
        atSeconds seconds: Double, refined: Bool, maxWidth: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ScrubFrame?
    func makeFrameExtractor(url: URL, httpHeaders: [String: String]) -> FrameExtractor
}

extension AetherEngine: ScrubPreviewEngine {}

/// Owns disposable still extraction for the active Aether load generation.
///
/// Silo's controls speak in source-media time while Aether's still APIs use
/// the active player/transport axis. Keeping the conversion and generation
/// fences here prevents a late frame from a replaced V3 plan appearing over
/// the next item. Cache-backed native stills are preferred because they do
/// not open a second connection; software playback falls back to Aether's
/// session-coupled `FrameExtractor` over the exact load URL and headers.
/// When the server published seek-bar previews for the file, they answer
/// what the cache cannot, before any second reader: they cover the whole
/// file, not only what has been buffered, and need no decode. Without them,
/// the engine's own keyframes stand in past the buffer.
@MainActor
final class AetherScrubPreviewProvider {
    struct Preview {
        let image: CGImage
        let sourceTime: Double
    }

    var onPreview: ((Preview?) -> Void)?

    /// The server's previews for the file being played, set by the owner of
    /// the playback item. They outlive load generations: a replan or quality
    /// switch plays the same file.
    var serverPreviews: ServerTrickplaySheets?

    private static let requestDebounce: Duration = .milliseconds(80)
    private static let thumbnailWidth = 480
    /// How far from its own time a still may stay up when nothing replaces
    /// it. The engine's keyframes stand in over the same distance.
    private static let maximumStillDistance: Double = 60

    private struct PendingRequest {
        let sourceTime: Double
        /// Nil when the loaded transport cannot express the target; only
        /// the server's previews can answer it then.
        let playerTime: Double?
        let extractor: FrameExtractor?
        let sessionGeneration: UInt64
        let requestGeneration: UInt64
        /// Asked again once its sheet arrived; it is not retried again.
        let isRetry: Bool
    }

    private let engine: any ScrubPreviewEngine
    private var activeSpec: AetherLoadSpec?
    private var extractor: FrameExtractor?
    private var sessionGeneration: UInt64 = 0
    private var requestGeneration: UInt64 = 0 {
        didSet { latestRequest.withLock { [requestGeneration] in $0 = requestGeneration } }
    }
    /// `requestGeneration`, for the engine's queues.
    private let latestRequest = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var pendingRequest: PendingRequest?
    /// The source time the still on screen is from, nil without one.
    private var shownStillTime: Double?
    private var workerTask: Task<Void, Never>?
    private var prewarmTask: Task<Void, Never>?
    private var shutdownTasks: [UUID: Task<Void, Never>] = [:]

    init(engine: any ScrubPreviewEngine) {
        self.engine = engine
    }

    /// Binds previews to a successfully loaded Aether generation. The
    /// explicit URL/header overload is intentional: it guarantees an
    /// authenticated V3 transport is extracted with the same inputs that
    /// were validated by `AetherLoadSpec`.
    func activate(_ spec: AetherLoadSpec) {
        endSession()
        sessionGeneration &+= 1
        activeSpec = spec
        extractor = engine.makeFrameExtractor(
            url: spec.sourceURL,
            httpHeaders: spec.options.httpHeaders
        )
    }

    /// Starts one interaction. Prewarming is elective and Aether will yield
    /// it while playback is starved; the first requested still is therefore
    /// never allowed to compete with startup/recovery media.
    func begin(atSourceTime sourceTime: Double) {
        guard let spec = activeSpec else { return }
        publish(nil)
        // The extractor is kept even when the server's previews are set: it
        // is the fallback for a sheet that cannot be fetched.
        if !engine.supportsCacheBackedStills {
            if extractor == nil {
                extractor = engine.makeFrameExtractor(
                    url: spec.sourceURL,
                    httpHeaders: spec.options.httpHeaders
                )
            }
        }
        if serverPreviews == nil, !engine.supportsCacheBackedStills, let extractor {
            prewarmTask?.cancel()
            prewarmTask = Task {
                await extractor.prewarm()
            }
        }
        request(atSourceTime: sourceTime)
    }

    /// Requests only the latest scrub target. The short trailing debounce,
    /// single pending slot, and prompt extractor shutdown bound work during a
    /// fast drag. A valid local request keeps the last successful still visible
    /// until a replacement succeeds, or until nothing answers a target more
    /// than a minute away from that still: it would show the wrong scene.
    /// Both session and request generations fence late cache/decode results
    /// before publication.
    ///
    /// Targets the loaded transport cannot express — chiefly a backward scrub
    /// before a re-anchored HLS plan's `timeline_offset_seconds` — are dropped
    /// with a neutral (nil) publication. Converting them through
    /// `playerPosition(forSourceTime:)` clamps to player time 0, which would
    /// present the transport's first frame as if it were the requested source
    /// moment. The server's previews still answer them, since they are
    /// indexed by source time; without those, only a server replan can
    /// produce a transport containing them.
    func request(atSourceTime sourceTime: Double) {
        request(atSourceTime: sourceTime, isRetry: false)
    }

    private func request(atSourceTime sourceTime: Double, isRetry: Bool) {
        guard sourceTime.isFinite, sourceTime >= 0 else {
            // An invalid target still supersedes whatever was decoding: fence
            // the in-flight result and clear the published preview, or a stale
            // frame can land after this newer request.
            requestGeneration &+= 1
            pendingRequest = nil
            publish(nil)
            return
        }
        guard let spec = activeSpec else {
            return
        }

        requestGeneration &+= 1
        let playerTime: Double?
        if case let .local(time) = spec.timeline.seekDisposition(forSourceTime: sourceTime) {
            playerTime = time
        } else if serverPreviews != nil {
            playerTime = nil
        } else {
            pendingRequest = nil
            publish(nil)
            return
        }
        pendingRequest = PendingRequest(
            sourceTime: sourceTime,
            playerTime: playerTime,
            extractor: extractor,
            sessionGeneration: sessionGeneration,
            requestGeneration: requestGeneration,
            isRetry: isRetry
        )
        if workerTask == nil {
            workerTask = Task { @MainActor [weak self] in
                await self?.runRequestWorker()
            }
        }
    }

    func endInteraction() {
        requestGeneration &+= 1
        pendingRequest = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        publish(nil)
        retireExtractor()
    }

    /// Detaches the active load immediately and begins prompt asynchronous
    /// teardown. The returned task lets final player cleanup await the
    /// extractor's decode-queue shutdown without blocking the main actor.
    @discardableResult
    func endSession() -> Task<Void, Never>? {
        sessionGeneration &+= 1
        endInteraction()
        activeSpec = nil
        let extractorShutdowns = Array(shutdownTasks.values)
        let requestWorker = workerTask
        guard !extractorShutdowns.isEmpty || requestWorker != nil else { return nil }
        return Task {
            for task in extractorShutdowns {
                await task.value
            }
            await requestWorker?.value
        }
    }

    private func publish(_ preview: Preview?, stillTime: Double? = nil) {
        shownStillTime = stillTime
        onPreview?(preview)
    }

    /// One worker means at most one cache decode or independent-reader pull
    /// is in flight. Requests arriving during that await replace the single
    /// pending slot, so a drag is bounded to one active + one latest target.
    private func runRequestWorker() async {
        defer { workerTask = nil }
        while pendingRequest != nil {
            try? await Task.sleep(for: Self.requestDebounce)
            guard let request = pendingRequest else { continue }
            pendingRequest = nil
            guard sessionGeneration == request.sessionGeneration else { continue }

            // Cache-backed stills come first: they are local, exact, and
            // answer quickly with nil when the segment is not resident. The
            // server's previews cover the rest of the file. A second network
            // reader is the last resort, after the server's previews.
            var image: CGImage?
            var imageTime = request.sourceTime
            if engine.supportsCacheBackedStills, let playerTime = request.playerTime {
                // Do not fall through to a second network reader: that
                // breaks single-connection/debrid sources.
                image = await engine.scrubThumbnail(
                    atSeconds: playerTime,
                    maxWidth: Self.thumbnailWidth
                )
            }
            if image == nil, let serverPreviews {
                // On the software path the extractor answers a target in the
                // stream, so do not hold it for a sheet still downloading.
                let extractorAnswers = !engine.supportsCacheBackedStills
                    && request.playerTime != nil && request.extractor != nil
                image = await serverPreviews.thumbnail(
                    atSourceTime: request.sourceTime,
                    waitingForDownload: !extractorAnswers
                )
            }
            var isStandIn = false
            if image == nil, engine.supportsCacheBackedStills, let playerTime = request.playerTime {
                // While the link is idle, the engine reads one keyframe for
                // every minute of the title and then every half minute. This
                // asks for the last it holds before the target, else the
                // next, and reads nothing itself. A newer request ends it.
                if let frame = await engine.scrubPreviewFrame(
                    atSeconds: playerTime, refined: false, maxWidth: Self.thumbnailWidth,
                    isCancelled: { [latestRequest, generation = request.requestGeneration] in
                        latestRequest.withLock { $0 } != generation
                    }
                ) {
                    image = frame.image
                    imageTime += frame.actualSeconds - playerTime
                    isStandIn = true
                }
            }
            if image == nil, !engine.supportsCacheBackedStills,
               let playerTime = request.playerTime, let extractor = request.extractor {
                image = await extractor.thumbnail(
                    at: playerTime,
                    maxWidth: Self.thumbnailWidth
                )
            }

            guard sessionGeneration == request.sessionGeneration,
                  requestGeneration == request.requestGeneration else {
                continue
            }
            guard let image else {
                // A target outside the loaded stream, or too far from the
                // last still, must not keep it (see `request(atSourceTime:)`).
                let isFar = shownStillTime.map { abs($0 - request.sourceTime) > Self.maximumStillDistance } ?? false
                if request.playerTime == nil || isFar { publish(nil) }
                if !request.isRetry { retryWhenSheetArrives(request) }
                continue
            }
            publish(Preview(image: image, sourceTime: request.sourceTime), stillTime: imageTime)
            // A sheet that arrives late still replaces the stand-in.
            if isStandIn, !request.isRetry { retryWhenSheetArrives(request) }
        }
    }

    /// A scrub held still past the buffer gave up on a sheet that was still
    /// downloading, or that arrived just after. Ask once more for the same
    /// target when it is held, unless a newer target or session has
    /// replaced it.
    private func retryWhenSheetArrives(_ request: PendingRequest) {
        guard let sheets = serverPreviews else { return }
        Task { @MainActor [weak self] in
            guard await sheets.awaitSheet(atSourceTime: request.sourceTime),
                  let self,
                  self.serverPreviews === sheets,
                  self.sessionGeneration == request.sessionGeneration,
                  self.requestGeneration == request.requestGeneration else { return }
            self.request(atSourceTime: request.sourceTime, isRetry: true)
        }
    }

    private func retireExtractor() {
        guard let extractor else { return }
        self.extractor = nil
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await extractor.shutdown()
            self?.shutdownTasks.removeValue(forKey: id)
        }
        shutdownTasks[id] = task
    }
}
