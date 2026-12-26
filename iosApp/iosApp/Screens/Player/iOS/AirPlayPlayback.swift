#if os(iOS)
import OSLog
import SwiftUI

/// Holds a title that goes on on an AirPlay TV after its player closed, so
/// the viewer can use the rest of the app. The bar by the tab bar controls it
/// and brings the player back.
///
/// The player's own graph plays on as it is, the way it does for Picture in
/// Picture. Only its owner changes: the closed screen's view model would
/// otherwise end with the screen.
@MainActor
@Observable
final class AirPlayPlayback {
    static let shared = AirPlayPlayback()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo", category: "AirPlayPlayback")

    /// The title playing without a screen here. Nil while a player shows it.
    private(set) var player: PlayerViewModel?
    var isPlaying: Bool { player?.isPlaying == true }

    /// Time without playback, outside the app, is time away from the profile.
    @ObservationIgnored var notePlayback: (Bool) -> Void = {
        ProfileLaunchPreferences.shared.noteChannelPlayback(isPlaying: $0)
    }
    @ObservationIgnored private var wasPlaying = false

    private init() { followPlayback() }

    /// Here and not in a view: the title can pause or end on a locked phone.
    private func followPlayback() {
        let playing = withObservationTracking { isPlaying } onChange: { [weak self] in
            Task { @MainActor in self?.followPlayback() }
        }
        guard playing != wasPlaying else { return }
        wasPlaying = playing
        notePlayback(playing)
    }

    /// Takes over `player` from the screen that is about to close. False when
    /// no TV shows it: closing then ends it, as ever.
    func keep(_ player: PlayerViewModel, onReceiver: Bool? = nil) -> Bool {
        guard player.goesOnWithoutScreen(onReceiver: onReceiver) else { return false }
        Self.logger.info("The player closed; its title goes on on the AirPlay TV")
        self.player = player
        return true
    }

    /// Shows the player again, for the session that is still playing.
    func reopen() {
        guard let player else { return }
        // The bar stays until the player is up: `PlayerView` lets go then.
        _ = PlayerPresentationRestoration.reopen(player, evenOverTV: true)
    }

    /// A screen owns `player` again.
    func letGo(of player: PlayerViewModel) {
        if self.player === player { self.player = nil }
    }

    /// Ends the title, for good: the viewer closed the bar, something else
    /// starts to play, or the profile it belongs to is left.
    func stop() {
        guard let player else { return }
        self.player = nil
        player.cleanup()
    }
}

/// Follows the held title for as long as no player does.
struct AirPlayPlaybackHost: ViewModifier {
    @State private var playback = AirPlayPlayback.shared

    func body(content: Content) -> some View {
        content.background {
            if let player = playback.player {
                Color.clear
                    .modifier(RemotePlayerObserver(viewModel: player))
                    // An administrator, the server or another device ended it.
                    .onChange(of: player.remoteDismissToken) { _, token in
                        if token != nil { playback.stop() }
                    }
                    // Play after the TV let go of it: the picture is here now.
                    .onChange(of: player.playsOnThisDevice, initial: true) { _, playsHere in
                        if playsHere { playback.reopen() }
                    }
                    .id(ObjectIdentifier(player))
            }
        }
    }
}

/// The bar for a title on an AirPlay TV: what plays where, Play/Pause, and
/// the way to stop it. Tapping it opens the player.
struct AirPlayMiniBar: View {
    let player: PlayerViewModel
    var style: NowPlayingBarStyle = .card
    @State private var artwork = SiloControlArtworkResolver()
    @Environment(\.nowPlayingAccessoryIsInline) private var isInline

    var body: some View {
        HStack(spacing: 4) {
            Button { AirPlayPlayback.shared.reopen() } label: {
                HStack(spacing: 12) {
                    NowPlayingPosterThumb(slot: artwork.tilePosterSlot, style: style)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: player.title).font(.subheadline.weight(.semibold))
                        if !isInline {
                            status.font(.caption).foregroundStyle(Color.siloSecondaryText)
                        }
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("airplaybar.open")
            if player.error != nil {
                if player.errorIsRetryable {
                    control("arrow.clockwise", label: .commonTryAgain, id: "retry", action: player.retry)
                }
            } else if player.isLoading {
                ProgressView().frame(width: 44, height: 44)
            } else {
                control(player.isPlaying ? "pause.fill" : "play.fill",
                        label: player.isPlaying ? .playerControlsPause : .playerControlsPlay, id: "playpause",
                        action: player.togglePlayPause)
            }
            control("xmark", label: .castRemoteStopPlayback, id: "stop", action: AirPlayPlayback.shared.stop)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
        // The tab bar gives this one line of fixed height.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, style == .accessory ? 0 : 4)
        .modifier(NowPlayingBarChrome(style: style))
        .padding(.horizontal, style == .card ? 12 : 0)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .task(id: player.currentRemoteContentId) { await artwork.resolve(contentId: player.currentRemoteContentId) }
    }

    private var status: Text {
        if let error = player.error { return Text(verbatim: error) }
        if player.isLoading { return Text(.commonLoading) }
        guard player.isPlaying else { return Text(.playerStatsPhasePaused) }
        return Text(.castPlayingOn(PlayerViewModel.airPlayRouteName ?? "AirPlay"))
    }

    private func control(
        _ symbol: String, label: LocalizedStringResource, id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("airplaybar.\(id)")
    }
}
#endif
