import Foundation
import MediaPlayer
import Nuke
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// Owns the system-media boundary for the audiobook player.
///
/// Aether's native audio route owns an `MPNowPlayingSession` tied to its
/// `AVPlayer`. Commands and metadata must use that session's centers so the
/// app remains the active Now Playing owner while paused in the background.
/// Software-audio routes do not have such a session, so those routes use the
/// process-wide centers explicitly as a fallback.
@MainActor
final class AudioNowPlayingCoordinator {
    struct Handlers {
        let play: () -> Void
        let pause: () -> Void
        let isPaused: () -> Bool
        let seek: (Double) -> Void
        /// Relative skip by signed seconds. Routed through the player so
        /// repeated presses build on a seek that is still loading.
        let skip: (Double) -> Void
        /// A speed chosen by Siri, CarPlay, or another system control.
        let setRate: (Double) -> Void
    }

    /// The speeds system controls may choose; the player's own list.
    private let supportedRates: [Double]

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "AudioNowPlaying"
    )

    /// Minimum spacing between publishes driven only by the playhead
    /// advancing. The system extrapolates elapsed time from the published
    /// rate, so steady playback needs no more; video uses the same cadence.
    static let playheadPublishInterval: Duration = .seconds(2)
    /// The least time between two publishes. MediaPlayer sends the first
    /// of several quick publishes at once and the rest about half a second
    /// later together, and that later send carries no cover: CarPlay and the
    /// lock screen then show none until the next publish. A start or a seek
    /// publishes several times within milliseconds, so publishes are spaced
    /// and the ones in between merged into the next.
    static let minimumPublishSpacing: Duration = .milliseconds(600)

    private let now: () -> ContinuousClock.Instant
    private var lastPublishedAt: ContinuousClock.Instant?
    private var deferredPublish: Task<Void, Never>?
    /// A newly activated `MPNowPlayingSession` emits its own initial info
    /// immediately; once metadata publishes for the first time, schedule one
    /// follow-up publish after `minimumPublishSpacing` so MediaPlayer does not
    /// coalesce the cover out of the activation burst.
    private var needsSessionActivationFollowUp = false
    private var handlers: Handlers?
    private var commandCenter: MPRemoteCommandCenter?
    private var infoCenter: MPNowPlayingInfoCenter?
    private var remoteCommandTargets: [(command: MPRemoteCommand, target: Any)] = []
    private var preferredSkipIntervals: (backward: TimeInterval, forward: TimeInterval) = (30, 30)
    private var nowPlayingInfo: [String: Any] = [:]
    /// Cache identity of the cover being shown or fetched.
    private var artworkKey: String?
    /// The cover at `artworkKey` could not be loaded.
    private var artworkFetchFailed = false
    /// Another link to the cover being fetched, to try if that fetch fails:
    /// the book's details arrive with a freshly signed one.
    private var fallbackArtworkURL: URL?
    private var artworkFetchTask: Task<Void, Never>?
    /// Monotonic token per artwork fetch/lifetime so a cancelled fetch can
    /// never clear a newer fetch's handle or publish into a later session.
    private var artworkFetchGeneration = 0

    /// `now` is the clock `updatePlayhead` measures its interval with.
    init(
        supportedRates: [Double],
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.supportedRates = supportedRates
        self.now = now
    }

    #if os(iOS) || os(tvOS)
    /// Binds to Aether's player-scoped centers when available. Turning off
    /// automatic publication is intentional: Aether's player clock is local
    /// to one audiobook file, while Silo publishes a stitched whole-book
    /// duration and playhead across file boundaries.
    func attach(session: MPNowPlayingSession?, handlers: Handlers) {
        self.handlers = handlers
        // Aether keeps one session across loads, so a skip that needs a new
        // stream or the next part of a book re-attaches to the centers already
        // bound. Rebinding would clear what they show, cover included, and the
        // system would draw it again from scratch. The registered commands
        // read `handlers` when they fire, so the new ones apply already.
        if isBound(to: session) {
            session?.becomeActiveIfPossible(completion: { _ in })
            if nowPlayingInfo[MPMediaItemPropertyTitle] != nil {
                publishNowPlayingInfo()
            }
            return
        }
        unbindCurrentCenters()

        if let session {
            session.automaticallyPublishesNowPlayingInfo = false
            commandCenter = session.remoteCommandCenter
            infoCenter = session.nowPlayingInfoCenter
            session.becomeActiveIfPossible(completion: { _ in })
            needsSessionActivationFollowUp = true
        } else {
            bindSharedCenters()
        }

        registerRemoteCommands()
        // Only publish now if metadata is already populated; otherwise wait for
        // the immediate `update(...)` right after `attach` so it is not delayed
        // behind an empty/artwork-only publish.
        if nowPlayingInfo[MPMediaItemPropertyTitle] != nil {
            publishNowPlayingInfo()
        }
    }
    #else
    /// MPNowPlayingSession is unavailable on macOS. This is the same explicit
    /// fallback used when an Aether software-audio route has no session.
    func attach(handlers: Handlers) {
        self.handlers = handlers
        if isBoundToSharedCenters {
            if nowPlayingInfo[MPMediaItemPropertyTitle] != nil {
                publishNowPlayingInfo()
            }
            return
        }
        unbindCurrentCenters()
        bindSharedCenters()
        registerRemoteCommands()
        if nowPlayingInfo[MPMediaItemPropertyTitle] != nil {
            publishNowPlayingInfo()
        }
    }
    #endif

    #if os(iOS) || os(tvOS)
    private func isBound(to session: MPNowPlayingSession?) -> Bool {
        guard let session else { return isBoundToSharedCenters }
        return commandCenter === session.remoteCommandCenter
    }
    #endif

    private var isBoundToSharedCenters: Bool {
        commandCenter === MPRemoteCommandCenter.shared()
            && SharedNowPlayingArbiter.shared.isCurrentClaimant(self)
    }

    /// Updates the intervals system controls advertise and fall back to,
    /// live when commands are already registered.
    func setPreferredSkipIntervals(backward: TimeInterval, forward: TimeInterval) {
        preferredSkipIntervals = (backward, forward)
        guard drivesBoundCenters, let center = commandCenter else { return }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: forward)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: backward)]
    }

    /// Drops the binding and what it published. The last cover stays in
    /// `lastArtwork`, so starting the same book again shows it at once.
    func detach() {
        handlers = nil
        unbindCurrentCenters()
        artworkFetchGeneration += 1
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        artworkKey = nil
        artworkFetchFailed = false
        fallbackArtworkURL = nil
        nowPlayingInfo = [:]
    }

    func update(
        title: String,
        artist: String?,
        albumTitle: String,
        duration: Double,
        position: Double,
        isPlaying: Bool,
        playbackRate: Double,
        chapter: (number: Int, count: Int)? = nil  // number is zero-based, as MediaPlayer expects
    ) {
        nowPlayingInfo[MPMediaItemPropertyTitle] = title
        nowPlayingInfo[MPNowPlayingInfoPropertyChapterNumber] = chapter.map { NSNumber(value: $0.number) }
        nowPlayingInfo[MPNowPlayingInfoPropertyChapterCount] = chapter.map { NSNumber(value: $0.count) }
        if let artist, !artist.isEmpty {
            nowPlayingInfo[MPMediaItemPropertyArtist] = artist
        } else {
            nowPlayingInfo[MPMediaItemPropertyArtist] = nil
        }
        nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = albumTitle
        nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = max(0, duration)
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, position)
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackRate : 0
        nowPlayingInfo[MPNowPlayingInfoPropertyDefaultPlaybackRate] = playbackRate
        nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = NSNumber(
            value: MPNowPlayingInfoMediaType.audio.rawValue
        )
        publishNowPlayingInfo()
    }

    /// Records the playhead from a clock tick. Publishes only once nothing
    /// has been published for `playheadPublishInterval`; other changes go
    /// through `update`, spaced by at least `minimumPublishSpacing`. The
    /// position is stored either way, so every later publish carries the
    /// latest one.
    func updatePlayhead(position: Double) {
        guard infoCenter != nil else { return }
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, position)
        if let lastPublishedAt, now() - lastPublishedAt < Self.playheadPublishInterval {
            return
        }
        publishNowPlayingInfo()
    }

    /// Shows the cover at `url`. Covers are matched by their cache identity,
    /// not the URL: the server signs each read of a cover differently, and
    /// the same cover must not be fetched or drawn twice for it. The player
    /// calls this as soon as a book is chosen and again once its details
    /// arrive.
    func setArtworkURL(_ url: URL?) {
        guard let url else {
            artworkFetchGeneration += 1
            artworkFetchTask?.cancel()
            artworkFetchTask = nil
            artworkKey = nil
            artworkFetchFailed = false
            fallbackArtworkURL = nil
            nowPlayingInfo[MPMediaItemPropertyArtwork] = nil
            publishNowPlayingInfo()
            return
        }
        #if canImport(UIKit)
        let request = PosterImageCache.nowPlayingArtworkRequest(for: url)
        let key = request.imageID ?? url.absoluteString
        // The same cover again is fetched again only after a failure: its new
        // link may be signed where the old one expired.
        guard artworkKey != key || artworkFetchFailed else { return }
        let keyChanged = artworkKey != key
        artworkKey = key
        artworkFetchFailed = false
        fallbackArtworkURL = nil
        artworkFetchGeneration += 1
        let generation = artworkFetchGeneration
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        if let lastArtwork, lastArtwork.key == key {
            showArtwork(lastArtwork.image)
            return
        }
        if keyChanged, nowPlayingInfo[MPMediaItemPropertyArtwork] != nil {
            // Clear the previous book's cover so it cannot linger while the new
            // cover loads or if the fetch fails.
            nowPlayingInfo[MPMediaItemPropertyArtwork] = nil
            publishNowPlayingInfo()
        }
        artworkFetchTask = Task { [weak self] in
            await self?.fetchArtwork(request, key: key, generation: generation)
        }
        #endif
    }

    /// Shows the cover at `url` only when none is shown or loading, or the
    /// one asked for earlier failed to load.
    func setArtworkURLIfMissing(_ url: URL) {
        if artworkKey == nil || artworkFetchFailed {
            setArtworkURL(url)
        } else if artworkFetchTask != nil {
            // Still loading the first cover: keep this link in case it fails.
            fallbackArtworkURL = url
        }
    }

    #if canImport(UIKit)
    /// The cover shown last and its cache identity. Kept across books, so a
    /// restart, a reload or a return to the same book needs no fetch; it is
    /// the one image the published Now Playing info holds anyway.
    private var lastArtwork: (key: String, image: UIImage)?

    /// Loads through the shared Nuke pipeline, as video does, so a cover
    /// already in its disk cache is not downloaded again and the decode is
    /// capped at the size the system draws. macOS publishes no artwork.
    private func fetchArtwork(_ request: ImageRequest, key: String, generation: Int) async {
        do {
            let image = try await ImagePipeline.shared.image(for: request)
            try Task.checkCancellation()
            guard artworkFetchGeneration == generation, artworkKey == key else { return }
            artworkFetchTask = nil
            lastArtwork = (key, image)
            showArtwork(image)
        } catch is CancellationError {
            if artworkFetchGeneration == generation { artworkFetchTask = nil }
            return
        } catch ImagePipeline.Error.cancelled {
            if artworkFetchGeneration == generation { artworkFetchTask = nil }
            return
        } catch {
            if artworkFetchGeneration == generation, artworkKey == key {
                artworkFetchTask = nil
                artworkFetchFailed = true
                if let fallback = fallbackArtworkURL {
                    fallbackArtworkURL = nil
                    setArtworkURL(fallback)
                }
            }
            Self.logger.warning(
                "Artwork fetch failed: \(String(describing: error), privacy: .private)"
            )
        }
    }

    private func showArtwork(_ image: UIImage) {
        nowPlayingInfo[MPMediaItemPropertyArtwork] = SizedNowPlayingArtwork.artwork(for: image)
        publishNowPlayingInfo()
    }
    #endif

    private func registerRemoteCommands() {
        guard let center = commandCenter else { return }

        center.playCommand.isEnabled = true
        addTarget(to: center.playCommand) { [weak self] _ in
            guard let handler = self?.handlers?.play else { return .commandFailed }
            handler()
            return .success
        }

        center.pauseCommand.isEnabled = true
        addTarget(to: center.pauseCommand) { [weak self] _ in
            guard let handler = self?.handlers?.pause else { return .commandFailed }
            handler()
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        addTarget(to: center.togglePlayPauseCommand) { [weak self] _ in
            guard let handlers = self?.handlers else { return .commandFailed }
            handlers.isPaused() ? handlers.play() : handlers.pause()
            return .success
        }

        // The system sends back the interval it displayed, which is the
        // preferred interval unless a client (such as CarPlay) chose its own.
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: preferredSkipIntervals.forward)]
        center.skipForwardCommand.isEnabled = true
        addTarget(to: center.skipForwardCommand) { [weak self] event in
            guard let self, let handlers else { return .commandFailed }
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? preferredSkipIntervals.forward
            handlers.skip(interval)
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: preferredSkipIntervals.backward)]
        center.skipBackwardCommand.isEnabled = true
        addTarget(to: center.skipBackwardCommand) { [weak self] event in
            guard let self, let handlers else { return .commandFailed }
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? preferredSkipIntervals.backward
            handlers.skip(-interval)
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        addTarget(to: center.changePlaybackPositionCommand) { [weak self] event in
            guard let handlers = self?.handlers,
                  let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            handlers.seek(event.positionTime)
            return .success
        }

        // Siri, CarPlay, and system Now Playing controls change speed through
        // this command on iOS, tvOS, and macOS.
        center.changePlaybackRateCommand.supportedPlaybackRates = supportedRates.map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.isEnabled = true
        addTarget(to: center.changePlaybackRateCommand) { [weak self] event in
            guard let handlers = self?.handlers,
                  let event = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            handlers.setRate(Double(event.playbackRate))
            return .success
        }
    }

    private func addTarget(
        to command: MPRemoteCommand,
        handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        let target = command.addTarget(handler: handler)
        remoteCommandTargets.append((command, target))
    }

    private func unregisterRemoteCommands() {
        for target in remoteCommandTargets {
            target.command.removeTarget(target.target)
        }
        remoteCommandTargets.removeAll()
    }

    private func publishNowPlayingInfo() {
        guard drivesBoundCenters, infoCenter != nil else { return }
        if let lastPublishedAt {
            let elapsed = now() - lastPublishedAt
            if elapsed < Self.minimumPublishSpacing {
                // The one waiting publishes whatever is current by then.
                guard deferredPublish == nil else { return }
                deferredPublish = Task { [weak self] in
                    try? await Task.sleep(for: Self.minimumPublishSpacing - elapsed)
                    guard !Task.isCancelled, let self else { return }
                    self.deferredPublish = nil
                    self.publishNowPlayingInfo()
                }
                return
            }
        }
        deferredPublish?.cancel()
        deferredPublish = nil
        guard let infoCenter else { return }
        infoCenter.nowPlayingInfo = nowPlayingInfo.isEmpty ? nil : nowPlayingInfo
        lastPublishedAt = now()
        // A new `MPNowPlayingSession` emits its own initial info as it
        // activates, which can coalesce this first send into a trailing
        // coverless update. Schedule one follow-up publish after the spacing.
        if needsSessionActivationFollowUp, !nowPlayingInfo.isEmpty {
            needsSessionActivationFollowUp = false
            publishNowPlayingInfo()
        }
    }

    /// False while suspended on the shared centers behind a newer claimant,
    /// whose metadata and command state this coordinator must not overwrite.
    /// A player-scoped center belongs to this binding alone.
    private var drivesBoundCenters: Bool {
        guard let commandCenter else { return false }
        return commandCenter !== MPRemoteCommandCenter.shared()
            || SharedNowPlayingArbiter.shared.isCurrentClaimant(self)
    }

    /// Binds the process-wide centers and registers this coordinator as a
    /// claimant so another coordinator's teardown cannot silently strip them.
    private func bindSharedCenters() {
        commandCenter = MPRemoteCommandCenter.shared()
        infoCenter = MPNowPlayingInfoCenter.default()
        SharedNowPlayingArbiter.shared.claim(
            self,
            suspend: { [weak self] in self?.unregisterRemoteCommands() },
            restore: { [weak self] in self?.restoreSharedBinding() }
        )
    }

    /// Re-registers targets and republishes metadata once this coordinator is
    /// again the newest claimant. No-op unless still bound to the shared centers.
    private func restoreSharedBinding() {
        guard commandCenter === MPRemoteCommandCenter.shared() else { return }
        unregisterRemoteCommands()
        registerRemoteCommands()
        publishNowPlayingInfo()
    }

    /// Drops the current binding and disables the transport commands it
    /// enabled, so Control Center stops advertising controls nobody drives.
    /// On the shared centers the arbiter owns the teardown order, so
    /// surviving claimants keep their commands and metadata. A player-scoped
    /// center belongs to this binding alone.
    private func unbindCurrentCenters() {
        deferredPublish?.cancel()
        deferredPublish = nil
        lastPublishedAt = nil
        needsSessionActivationFollowUp = false
        unregisterRemoteCommands()
        if commandCenter === MPRemoteCommandCenter.shared() {
            SharedNowPlayingArbiter.shared.releaseSharedCenters(self)
        } else {
            if let commandCenter {
                SharedNowPlayingArbiter.disableTransportCommands(on: commandCenter)
            }
            infoCenter?.nowPlayingInfo = nil
        }
        commandCenter = nil
        infoCenter = nil
    }
}

#if canImport(UIKit)
/// Now Playing artwork that hands the system the size it asks for: the lock
/// screen, Control Center and the car each request their own, and scaling
/// the full cover there for every redraw is what made a new cover slow to
/// appear. Each size is drawn once and kept.
final class SizedNowPlayingArtwork: @unchecked Sendable {
    private let image: UIImage
    private let lock = NSLock()
    private var sized: [String: UIImage] = [:]

    private init(image: UIImage) {
        self.image = image
    }

    /// MediaPlayer may ask from any thread; the handler touches only this
    /// object, which locks its cache.
    static func artwork(for image: UIImage) -> MPMediaItemArtwork {
        let source = SizedNowPlayingArtwork(image: image)
        return MPMediaItemArtwork(boundsSize: image.size) { @Sendable requested in
            source.image(fitting: requested)
        }
    }

    func image(fitting requested: CGSize) -> UIImage {
        // `requested` is in points; screens draw it at up to 3x. Never
        // larger than the cover itself.
        let full = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard requested.width > 0, requested.height > 0, full.width > 0, full.height > 0 else { return image }
        let scale = min(requested.width * 3 / full.width, requested.height * 3 / full.height)
        guard scale < 1 else { return image }
        let target = CGSize(width: max(1, (full.width * scale).rounded()), height: max(1, (full.height * scale).rounded()))
        let key = "\(Int(target.width))x\(Int(target.height))"
        lock.lock()
        if let cached = sized[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        lock.lock()
        sized[key] = drawn
        lock.unlock()
        return drawn
    }
}
#endif
