#if os(iOS)
import SwiftUI

/// The bar for an engaged TV control session: the title and "Playing on
/// <TV>" while the TV plays, "Connected to <TV>" while it has nothing on, and
/// "Reconnecting… to <TV>" while the link is down. Tapping it opens the full
/// remote.
struct SiloControlMiniBar: View {
    let controller: SiloControlClient
    var style: NowPlayingBarStyle = .card
    @State private var artwork = SiloControlArtworkResolver()
    /// `.inline` is the minimized-tab-bar slot — collapse to a single line so the
    /// bar fits the compact pill without truncating.
    @Environment(\.nowPlayingAccessoryIsInline) private var isInline

    private var targetName: String {
        controller.engagedTargetName ?? "Silo TV"
    }

    /// The TV is reachable and playing: only then is there a title to show
    /// and a player for Play/Pause to reach.
    private var isPlayingTitle: Bool {
        !controller.isReconnecting && controller.hasRemotePlayback
    }

    /// True while a launch/switch is in flight or the TV player is still
    /// loading its first frame.
    private var isStartingOrSwitching: Bool {
        guard !controller.isReconnecting else { return false }
        if controller.pendingLaunch != nil { return true }
        guard let state = controller.state, controller.hasRemotePlayback else { return false }
        return state.isStarting
    }

    private var displayedContentId: String? {
        if let pending = controller.pendingLaunch { return pending.contentId }
        return controller.state.flatMap { $0.channel == nil ? $0.contentId : nil }
    }

    /// The channel on the TV, as far as this phone's profile can see it.
    private var displayedChannel: LiveTVChannel? {
        controller.pendingLaunch.map(\.channel) ?? controller.channelInfo.item?.channel
    }

    private var channelTileSize: CGFloat {
        if isInline { return 28 }
        return style == .accessory ? 36 : 44
    }

    private var displayedTilePosterSlot: SiloControlArtworkSlot? {
        if let pending = controller.pendingLaunch {
            if let slot = pending.tilePosterSlot ?? pending.posterSlot { return slot }
            guard let contentId = pending.contentId,
                  !contentId.isEmpty,
                  artwork.artworkContentId == contentId else {
                return nil
            }
            return artwork.tilePosterSlot
        }
        guard let stateId = controller.state?.contentId,
              !stateId.isEmpty,
              artwork.artworkContentId == stateId else {
            return nil
        }
        return artwork.tilePosterSlot
    }

    var body: some View {
        Button { controller.showRemoteControl() } label: {
            HStack(spacing: 12) {
                if let displayedChannel {
                    LiveTVChannelTile(channel: displayedChannel, size: channelTileSize)
                } else {
                    NowPlayingPosterThumb(slot: displayedTilePosterSlot, style: style)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Group {
                        if controller.isReconnecting {
                            Text(.castReconnecting)
                        } else if let pending = controller.pendingLaunch {
                            if let title = pending.title, !title.isEmpty {
                                Text(verbatim: title)
                            } else {
                                Text(.commonLoading)
                            }
                        } else if isPlayingTitle, let title = controller.state?.title, !title.isEmpty {
                            Text(verbatim: title)
                        } else if isInline {
                            // The one-line slot has no second line to name the TV.
                            Text(.castRemoteConnectedTo(targetName))
                        } else {
                            Text(.castMiniBarConnected)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    if !isInline {
                        miniBarSubtitle
                            .font(.caption)
                            .foregroundStyle(isStartingOrSwitching ? Color.siloPrimary : Color.siloSecondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if SiloRemoteDevices.shared.hasActivePlayback, !controller.isReconnecting, !isStartingOrSwitching {
                    Button { SiloRemotePickerPresenter.present(session: controller.state?.sessionId) } label: {
                        Image(systemName: SiloRemoteRoomsButton.symbol)
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 40, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.remoteDevicesTitle))
                    .accessibilityIdentifier("minibar.rooms")
                }
                if controller.isReconnecting {
                    ProgressView()
                        .frame(width: 24, height: 24)
                    Button {
                        controller.cancelReconnect()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.remoteMiniBarStopReconnecting))
                } else if isStartingOrSwitching {
                    SiloControlLoadingRing(
                        diameter: 20,
                        lineWidth: 2.5,
                        color: Color.siloPrimary,
                        trackColor: Color.siloPrimary.opacity(0.22)
                    )
                    .frame(width: 32, height: 32)
                } else if isPlayingTitle, controller.state?.channel?.canPause != false {
                    Button {
                        controller.togglePlayPauseOptimistic()
                    } label: {
                        Image(systemName: controller.clock.isPlaying() ? "pause.fill" : "play.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(controller.clock.isPlaying() ? Text(.playerAudioPause) : Text(.playerAudioPlay))
                } else {
                    // Nothing to pause on an idle TV; the glyph says the bar
                    // opens the remote.
                    Image(systemName: "appletvremote.gen4.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.siloSecondaryText)
                        .frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, style == .accessory ? 4 : 8)
            .modifier(NowPlayingBarChrome(style: style))
            .foregroundStyle(Color.siloOnSurface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, style == .card ? 12 : 0)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .task(id: displayedContentId) {
            await artwork.resolve(contentId: displayedContentId)
        }
    }

    @ViewBuilder
    private var miniBarSubtitle: some View {
        if isStartingOrSwitching {
            if controller.pendingLaunch?.phase == .connecting {
                Text(.castRemoteConnectingTo(targetName))
            } else {
                let status: LocalizedStringResource = {
                    if let pending = controller.pendingLaunch {
                        if pending.isSwitching { return .playerHudQualitySwitching }
                        if pending.hasSeenTargetLoading { return .commonLoading }
                        return .downloadsActiveRowStarting
                    }
                    return .commonLoading
                }()
                HStack(spacing: 4) {
                    Text(status)
                    Text(verbatim: "·")
                    Text(verbatim: targetName)
                }
            }
        } else if isPlayingTitle {
            Text(.castPlayingOn(SiloRemoteDevices.shared.roomNames(playing: controller.state?.sessionId) ?? targetName))
        } else {
            Text(.castMiniBarToTv(targetName))
        }
    }
}
#endif
