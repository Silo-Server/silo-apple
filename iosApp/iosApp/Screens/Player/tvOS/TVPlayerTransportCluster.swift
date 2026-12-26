#if os(tvOS)
import SwiftUI

/// Transport and playback menus share a single native focus row.
struct TVPlayerTransportCluster: View {
    let viewModel: PlayerViewModel
    let onOpenHUD: (TVPlayerMenu) -> Void
    let onDismiss: () -> Void
    /// False while the scrubber's timeline-scrub mode is active — pulls every
    /// button out of the focus graph so a Down press/swipe on the puck finds
    /// no target and focus stays on the scrub.
    var allowsFocus: Bool = true
    /// Set while the player shows a TV channel: the row then carries the
    /// channel's own controls.
    var channelSession: LiveChannelSession? = nil
    var onShowChannels: () -> Void = {}
    var onShowGuide: () -> Void = {}

    @FocusState.Binding var focusedButton: FocusTarget?

    enum FocusTarget: Hashable {
        case skipBack, playPause, skipForward, nextUp, menu(TVPlayerMenu), dismiss
        case goLive, channelDown, channelUp, channels, guide

        @MainActor
        func isAvailable(in player: PlayerViewModel) -> Bool {
            switch self {
            case .goLive: liveChannelIsBehind(player)
            case .channelDown, .channelUp:
                player.liveChannelSession.map { LiveTVStore.shared.canStep(from: $0.channelId) } == true
            case .channels, .guide: player.isLiveChannelPlayback
            case .nextUp: player.canShowNextUpScreen
            case .menu(let menu): TVPlayerMenu.controls(for: player).contains(menu)
            default: true
            }
        }

        /// The same names as the iPhone player's buttons.
        var identifier: String {
            switch self {
            case .skipBack: "player.skip-back"
            case .playPause: "player.play-pause"
            case .skipForward: "player.skip-forward"
            case .nextUp: "player.next"
            case .menu(let menu): "player.\(menu)"
            case .dismiss: "player.close"
            case .goLive: "player.go-live"
            case .channelDown: "player.channel-down"
            case .channelUp: "player.channel-up"
            case .channels: "player.channels"
            case .guide: "player.guide"
            }
        }
    }

    @State private var lastButton: FocusTarget = .playPause

    var body: some View {
        HStack(spacing: 14) {
            primaryRow
            Spacer(minLength: 24)
            secondaryRow
        }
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
        .onMoveCommand { direction in
            switch direction {
            case .down where allowsFocus:
                onOpenHUD(.info)
            default:
                break
            }
        }
    }

    private var primaryRow: some View {
        HStack(spacing: 10) {
            iconButton(
                systemName: SeekIntervalLabel.symbolName(.backward, seconds: viewModel.skipIntervals.backward),
                focus: .skipBack,
                accessibilityLabel: Text(SeekIntervalLabel.accessibilityLabel(.backward, seconds: viewModel.skipIntervals.backward))
            ) { viewModel.skipBackward() }

            iconButton(
                systemName: viewModel.offersPause ? "pause.fill" : "play.fill",
                focus: .playPause,
                accessibilityLabel: Text(viewModel.offersPause ? LocalizedStringResource.playerAudioPause : .playerAudioPlay),
                isPrimary: true
            ) { viewModel.togglePlayPause() }

            iconButton(
                systemName: SeekIntervalLabel.symbolName(.forward, seconds: viewModel.skipIntervals.forward),
                focus: .skipForward,
                accessibilityLabel: Text(SeekIntervalLabel.accessibilityLabel(.forward, seconds: viewModel.skipIntervals.forward))
            ) { viewModel.skipForward() }
        }
    }

    private var secondaryRow: some View {
        HStack(spacing: 10) {
            if let channelSession {
                // Offered only while the viewer is behind the channel: at
                // the live point there is nowhere to go.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if liveChannelIsBehind(viewModel, at: context.date) {
                        labeledButton(
                            systemName: "dot.radiowaves.left.and.right",
                            title: .tvPlayerGoLive,
                            focus: .goLive
                        ) {
                            viewModel.goToLiveChannelPoint()
                        }
                    }
                }
                if LiveTVStore.shared.canStep(from: channelSession.channelId) {
                    iconButton(
                        systemName: "chevron.up", focus: .channelDown,
                        accessibilityLabel: Text(.tvPlayerChannelDown)
                    ) { LiveTVStore.shared.stepChannel(-1) }
                    iconButton(
                        systemName: "chevron.down", focus: .channelUp,
                        accessibilityLabel: Text(.tvPlayerChannelUp)
                    ) { LiveTVStore.shared.stepChannel(1) }
                }
                labeledButton(
                    systemName: "tablecells",
                    title: .tvGuideGuide,
                    focus: .guide,
                    action: onShowGuide
                )
                // The browser can search beyond a single channel or a partial lineup.
                labeledButton(
                    systemName: "list.bullet",
                    title: .tvPlayerChannels,
                    focus: .channels,
                    action: onShowChannels
                )
            }
            if viewModel.canShowNextUpScreen {
                iconButton(
                    systemName: "forward.end.fill",
                    focus: .nextUp,
                    accessibilityLabel: Text(.playerControlsNextUp),
                    action: viewModel.showNextUpNow
                )
            }
            ForEach(TVPlayerMenu.controls(for: viewModel), id: \.self) { menu in
                // Catch Up goes by another name when the server writes no recaps.
                let companion = menu == .catchUp ? viewModel.companionButton : nil
                labeledButton(
                    systemName: companion?.symbol ?? menu.symbol,
                    title: companion?.title ?? menu.title,
                    focus: .menu(menu),
                    action: { onOpenHUD(menu) }
                )
            }
            iconButton(
                systemName: "xmark",
                focus: .dismiss,
                accessibilityLabel: Text(.playerAudioClose),
                action: onDismiss
            )
        }
    }

    // Uniform sizes on both rows keep the buttons reading as a single
    // transport group. Focus is signaled by filling the circle white — no
    // scale transform so the buttons never cross the bounds of their
    // circular hit target.
    private static let buttonSize: CGFloat = 66
    private static let primarySymbolSize: CGFloat = 30
    private static let secondarySymbolSize: CGFloat = 25

    @ViewBuilder
    private func iconButton(
        systemName: String,
        focus: FocusTarget,
        accessibilityLabel: Text,
        isPrimary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedButton == focus
        let symbolSize: CGFloat = isPrimary ? Self.primarySymbolSize : Self.secondarySymbolSize

        // Bare `.focusable(true)` rather than a Button: tvOS's built-in
        // ButtonStyles render a full-bounds focused surface under the
        // button that renders as an oversized halo — we want just the
        // colored disc. `onTapGesture` delivers Select-press semantics.
        Image(systemName: systemName)
            .font(.system(size: symbolSize, weight: .semibold))
            .foregroundStyle(isFocused ? Color.black : Color.white)
            .frame(width: Self.buttonSize, height: Self.buttonSize)
            .background(
                Circle().fill(isFocused ? Color.white : Color.black.opacity(0.35))
            )
            .overlay(
                Circle().stroke(
                    Color.white.opacity(isFocused ? 0 : 0.22),
                    lineWidth: 1
                )
            )
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .contentShape(Circle())
            .focusable(allowsFocus)
            .focused($focusedButton, equals: focus)
            .onTapGesture(perform: action)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier(focus.identifier)
    }

    private static let labelTextSize: CGFloat = 24

    /// A capsule the height of the discs with the icon and its visible name,
    /// built and focused like `iconButton`. VoiceOver reads the visible name.
    @ViewBuilder
    private func labeledButton(
        systemName: String,
        title: LocalizedStringResource,
        focus: FocusTarget,
        action: @escaping () -> Void
    ) -> some View {
        let isFocused = focusedButton == focus && !viewModel.isHUDPresented
        let isOpen = viewModel.isHUDPresented && focus == .menu(viewModel.tvMenu)

        HStack(spacing: channelSession == nil ? 10 : 7) {
            Image(systemName: systemName)
                .font(.system(size: Self.secondarySymbolSize, weight: .semibold))
            Text(title)
                .font(.system(size: Self.labelTextSize, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
        .padding(.horizontal, channelSession == nil ? 19 : 14)
        .frame(height: Self.buttonSize)
        .background(
            Capsule().fill(isFocused ? Color.white : isOpen ? Color.white.opacity(0.22) : Color.black.opacity(0.35))
        )
        .overlay(
            Capsule().stroke(
                Color.white.opacity(isFocused ? 0 : 0.22),
                lineWidth: 1
            )
        )
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        .contentShape(Capsule())
        .focusable(allowsFocus)
        .focused($focusedButton, equals: focus)
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(focus.identifier)
    }
}
#endif
