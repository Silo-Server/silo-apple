#if os(iOS)
import AetherEngine
import AVFoundation
import MediaPlayer

/// A channel outside the app: Picture in Picture for both kinds of channel,
/// and lock-screen controls for a live one. The library player that runs a
/// scheduled channel publishes its own.
@MainActor
final class LiveTVSystemPlayback {
    private struct Shown: Equatable {
        let title: String
        let channel: String
        let artwork: String?
        let playing: Bool
        let canSkip: Bool
    }

    private let nowPlaying = NowPlayingController()
    private var session: MPNowPlayingSession?
    private var shown: Shown?
    /// The engine that shows the channel's own stream; nil for a playlist.
    private weak var engine: AetherEngine?
    private var pictureInPicture: PictureInPictureCoordinator { .shared }

    /// A scheduled channel's player lasts from tune to close.
    func show(_ model: PlayerViewModel, of stream: LiveTVStreamPlayer) {
        clearLive(stream)
        pictureInPicture.bind(
            engine: model.aetherEngine, owner: model,
            onEngagementEnded: { [weak stream] in stream?.pictureInPictureEnded() },
            onRestoreUserInterface: { [weak stream] in Self.restore(stream, $0) }
        )
    }

    /// The live channel on screen, as it is now.
    func showLive(_ stream: LiveTVStreamPlayer, title: String?) {
        guard let channel = stream.channel, stream.isOpen || shown != nil else { return }
        let engine = (stream.direct as? LiveTVEnginePicture)?.engine
        if stream.isOpen, engine !== self.engine {
            // The channel goes on in another player, which has its own controls.
            let hasLeftPlayer = pictureInPicture.isLeavingPlayer && pictureInPicture.ownsEngagedSession(stream)
            clearLive(stream)
            // The window that the full player closed for ends here.
            if hasLeftPlayer { stream.expanded = true }
            self.engine = engine
        }
        let ended = { [weak stream] in stream?.pictureInPictureEnded() ?? () }
        let restore = { [weak stream] in Self.restore(stream, $0) }
        if let engine {
            pictureInPicture.bind(engine: engine, owner: stream, onEngagementEnded: ended, onRestoreUserInterface: restore)
        } else if self.engine == nil {
            pictureInPicture.bind(layer: stream.videoLayer, owner: stream, onEngagementEnded: ended, onRestoreUserInterface: restore)
        }
        let next = Shown(title: title ?? channel.displayName, channel: channel.displayName, artwork: channel.logoUrl,
                         playing: stream.isRunning && !stream.paused, canSkip: stream.canSeek)
        guard next != shown else { return }
        let first = shown == nil
        shown = next
        if first { attach(stream) }
        nowPlaying.update(title: next.title, duration: 0, position: 0, isPlaying: next.playing,
                          artist: next.title == next.channel ? nil : next.channel)
        nowPlaying.setArtworkURL(next.artwork.flatMap(URL.init(string:)))
    }

    func clearLive(_ stream: LiveTVStreamPlayer) {
        pictureInPicture.endSession(owner: stream)
        shown = nil
        nowPlaying.detach()
    }

    private func attach(_ stream: LiveTVStreamPlayer) {
        // Only an AVPlayer can have a session of its own.
        let session = engine == nil ? session ?? MPNowPlayingSession(players: [stream.player]) : nil
        self.session = session
        let skips = SeekIntervalPreferences.shared.pair(for: .videoSystemControls)
        nowPlaying.setPreferredSkipIntervals(backward: Double(skips.backward), forward: Double(skips.forward))
        nowPlaying.attach(session: session, useSharedFallback: session == nil, handlers: .init(
            play: { [weak stream] in stream?.setPaused(false) },
            pause: { [weak stream] in stream?.setPaused(true) },
            isPaused: { [weak stream] in stream?.paused ?? true },
            currentTime: { [weak stream] in stream?.rewind?.position ?? 0 },
            seek: { [weak stream] in if stream?.canSeek == true { stream?.seek(to: $0) } },
            hasActiveLoad: { [weak stream] in stream?.isRunning == true },
            isLive: true,
            canSkip: { [weak stream] in stream?.canSeek == true }
        ))
    }

    /// The small window goes back into the player. AVKit is told so only
    /// once the player is on screen.
    private static func restore(_ stream: LiveTVStreamPlayer?, _ completion: @escaping (Bool) -> Void) {
        guard let stream, stream.channel != nil else { return completion(false) }
        stream.expanded = true
        Task {
            for _ in 0..<30 where !stream.coverPresented {
                try? await Task.sleep(for: .milliseconds(100))
            }
            completion(stream.coverPresented)
        }
    }
}
#endif
