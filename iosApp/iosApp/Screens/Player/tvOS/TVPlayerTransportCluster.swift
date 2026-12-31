#if os(tvOS)
import SwiftUI

/// The buttons under the timeline. One native focus row, entered at the button
/// used last, Pause first.
struct TVPlayerTransportCluster: View {
    let viewModel: PlayerViewModel
    let onOpenHUD: (TVPlayerMenu) -> Void
    /// False while the scrubber's timeline-scrub mode is active — pulls every
    /// button out of the focus graph so a Down press/swipe on the puck finds
    /// no target and focus stays on the scrub.
    var allowsFocus: Bool = true
    /// Set while the player shows a TV channel, which has a list to open.
    var channelSession: LiveChannelSession? = nil
    var onShowChannels: () -> Void = {}

    @FocusState.Binding var focusedButton: FocusTarget?

    enum FocusTarget: Hashable {
        case playPause, returnToTitle, channels, menu(TVPlayerMenu), nextUp

        @MainActor
        func isAvailable(in player: PlayerViewModel) -> Bool {
            switch self {
            case .playPause: true
            case .returnToTitle: player.titleReturn != nil
            case .channels: player.isLiveChannelPlayback
            case .nextUp: player.offersNextEpisodeButton
            case .menu(let menu): TVPlayerMenu.controls(for: player).contains(menu)
            }
        }

        /// The same names as the iPhone player's buttons.
        var identifier: String {
            switch self {
            case .playPause: "player.play-pause"
            case .returnToTitle: "player.return-title"
            case .channels: "player.channels"
            case .nextUp: "player.next"
            case .menu(let menu): "player.\(menu)"
            }
        }
    }

    @State private var lastButton: FocusTarget = .playPause
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 14) {
            button(
                viewModel.offersPause ? .playerControlsPause : .playerControlsPlay,
                viewModel.offersPause ? "pause.fill" : "play.fill", .playPause
            ) { viewModel.togglePlayPause() }
            if let name = viewModel.titleReturnName(locale: locale) {
                button(.playerReturnToTitle(name), "arrow.uturn.backward", .returnToTitle, action: viewModel.goToReturnTitle)
            }
            if channelSession != nil {
                // The browser can search beyond a single channel or a partial lineup.
                button(.tvPlayerChannels, "list.bullet", .channels, action: onShowChannels)
            }
            ForEach(TVPlayerMenu.controls(for: viewModel), id: \.self) { menu in
                button(menu.title, menu.symbol, .menu(menu)) { onOpenHUD(menu) }
            }
            if viewModel.offersNextEpisodeButton {
                button(
                    viewModel.nextUpEpisode?.isEpisode == true ? .settingsPlaybackNextEpisode : .upNextPickAnother,
                    "forward.end.fill", .nextUp, action: viewModel.showNextUpNow
                )
            }
        }
        // As wide as its buttons: the corner button stands beside this section.
        .fixedSize()
        .focusSection()
        .defaultFocus($focusedButton, lastButton, priority: .userInitiated)
        .onChange(of: focusedButton) { _, target in
            if let target { lastButton = target }
        }
        .onChange(of: lastButton.isAvailable(in: viewModel)) { _, available in
            guard !available else { return }
            if focusedButton == lastButton { focusedButton = .playPause }
            lastButton = .playPause
        }
    }

    private func button(
        _ title: LocalizedStringResource, _ systemImage: String, _ target: FocusTarget, action: @escaping () -> Void
    ) -> some View {
        TVPlayerButton(
            title: title, systemImage: systemImage, focus: $focusedButton, target: target,
            identifier: target.identifier, isOpen: viewModel.isHUDPresented && target == .menu(viewModel.tvMenu),
            allowsFocus: allowsFocus, action: action
        )
    }
}

extension PlayerViewModel {
    /// Only an episode has a next one to name. A movie's On Deck row says
    /// what else there is. In a shuffle of movies the button leads to the
    /// screen where the viewer can pick another or stop.
    var offersNextEpisodeButton: Bool {
        guard let nextUpEpisode, !isWatchPartyPlayback, !isLiveChannelPlayback else { return false }
        return nextUpEpisode.isEpisode || shuffleState != nil
    }
}
#endif
