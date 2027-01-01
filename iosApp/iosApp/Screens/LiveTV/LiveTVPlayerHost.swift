#if os(iOS)
import SwiftUI

/// Holds the channel player above every tab. Closing the full player leaves
/// the channel in the small one by the tab bar, and it goes on while the
/// viewer looks at the rest of the app or leaves it.
struct LiveTVPlayerHost: ViewModifier {
    let router: AppRouter
    @State private var store = LiveTVStore.shared
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    /// The viewer asked for the small window, to go on using the app beside it.
    @State private var windowIsWanted = false
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.scenePhase) private var scenePhase

    private var windowOwner: AnyObject { store.stream.scheduled?.model ?? store.stream }

    func body(content: Content) -> some View {
        @Bindable var stream = store.stream
        content
            .fullScreenCover(isPresented: $stream.expanded) {
                LiveTVStreamView(store: store)
                    .tint(.siloOnSurface)
                    .onAppear { stream.coverPresented = true }
                    .onDisappear { stream.coverPresented = false }
            }
            .onChange(of: LiveTVFeatureStore.shared.supportsLive) { _, enabled in
                if !enabled && stream.channel?.isLive == true { stream.reset() }
            }
            .onChange(of: LiveTVFeatureStore.shared.isKnownUnavailable) { _, unavailable in
                if unavailable { stream.reset() }
            }
            .onChange(of: stream.channel?.id) { _, id in store.watchChannel(id) }
            .onChange(of: stream.channel == nil) { _, closed in
                guard !closed else { return }
                if audioStore.player.isPlaying { audioStore.player.pause() }
                AirPlayPlayback.shared.stop()
            }
            .onChange(of: stream.scheduled?.model.remoteDismissToken) { _, token in
                if token != nil { stream.stop() }
            }
            // One thing plays at a time. An audiobook closes the channel itself.
            .onChange(of: router.presentedPlayer?.id) { _, id in
                if id != nil { stream.stop() }
            }
            .onChange(of: store.fullGuideRequests) { _, _ in
                if router.presentedItemDetail != nil { router.dismissItemDetail() }
                router.popToRoot(for: .app(.liveTV))
                router.switchTab(to: .liveTV)
            }
            .onChange(of: pictureInPicture.controlStartToken) { _, _ in
                guard pictureInPicture.ownsEngagedSession(windowOwner) else { return }
                windowIsWanted = true
                stream.expanded = false
            }
            .onChange(of: pictureInPicture.isEngaged) { _, engaged in
                if !engaged { windowIsWanted = false }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    stream.appLeft()
                case .active:
                    stream.appReturned()
                    if !windowIsWanted || stream.expanded {
                        pictureInPicture.stopForReturnToPresentedPlayer(owner: windowOwner)
                    }
                default: break
                }
            }
    }
}

/// The small player by the tab bar.
struct LiveTVMiniPlayer: View {
    var style: NowPlayingBarStyle = .card
    @State private var store = LiveTVStore.shared
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    @Environment(\.locale) private var locale
    @Environment(\.nowPlayingAccessoryIsInline) private var isInline
    private var stream: LiveTVStreamPlayer { store.stream }

    var body: some View {
        if let channel = stream.channel {
            HStack(spacing: 4) {
                Button { stream.expanded = true } label: {
                    HStack(spacing: 10) {
                        Color.black
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .frame(height: isInline ? 34 : 46)
                            .overlay {
                                // The window still lifts off the layer in the
                                // full player. Taking it now shows there.
                                if !stream.expanded, !pictureInPicture.isLeavingPlayer { LiveTVVideo(stream: stream) }
                                if stream.status?.busy == true { ProgressView().tint(.white) }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                if stream.phase == .playing && !stream.behindLive {
                                    Circle().fill(.red).frame(width: 7, height: 7)
                                        .accessibilityLabel(Text(.tvPlayerLive))
                                }
                                Text(verbatim: channel.displayName).font(.subheadline.weight(.semibold))
                            }
                            if !isInline { subtitle(channel).font(.footnote).foregroundStyle(.secondary) }
                        }
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityHint(Text(.tvMenuWatch))
                if stream.phase == .failed, stream.status?.canRetry == true {
                    control("arrow.clockwise", label: .commonTryAgain, action: stream.retry)
                } else if stream.paused || (stream.canSeek && stream.phase == .playing) {
                    control(stream.paused ? "play.fill" : "pause.fill",
                            label: stream.paused ? .playerControlsPlay : .playerControlsPause, action: stream.togglePause)
                }
                control("xmark", label: .playerAudioClose, action: { stream.stop() })
            }
            .buttonStyle(.plain)
            // The tab bar gives this one line of fixed height.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .padding(.horizontal, 12)
            .padding(.vertical, isInline ? 4 : 8)
            .modifier(NowPlayingBarChrome(style: style))
            .padding(.horizontal, style == .card ? 16 : 0)
            .padding(.bottom, style == .card ? 8 : 0)
        }
    }

    @ViewBuilder private func subtitle(_ channel: LiveTVChannel) -> some View {
        if let message = stream.notice ?? stream.status {
            Text(message.title)
        } else if stream.paused {
            Text(.playerStatsPhasePaused)
        } else if let title = store.nowAndNext(for: channel.id).now?.gridTitle(locale: locale) {
            Text(verbatim: title)
        }
    }

    private func control(_ symbol: String, label: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
    }
}
#endif
