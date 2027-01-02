import SwiftUI

extension LiveChannelSession.Phase {
    /// The card shown while the channel has no picture; nil while it plays.
    var card: (title: LocalizedStringResource, detail: LocalizedStringResource?, busy: Bool)? {
        switch self {
        case .playing:
            return nil
        case .tuning:
            return (.tvPlayerTuning, nil, true)
        case .nothingPlaying(let between):
            return (.tvPlayerNothingPlayingTitle, between ? .tvPlayerNothingPlayingBetween : .tvPlayerNothingPlayingBody, false)
        case .unreachable:
            return (.tvPlayerUnreachableTitle, .tvPlayerUnreachableBody, true)
        case .channelGone:
            return (.tvPlayerChannelGoneTitle, .tvPlayerChannelGoneBody, false)
        case .startFailed(transient: true, _):
            // The connection or the server, not the program: it is tried again.
            return (.tvPlayerUnreachableTitle, .tvPlayerUnreachableBody, true)
        case .startFailed(transient: false, _):
            return (.tvPlayerStartFailedTitle, .tvPlayerStartFailedNextProgram, false)
        }
    }

    /// Why the program doesn't play, above the card's own detail.
    var reason: String? {
        guard case .startFailed(_, let reason) = self else { return nil }
        return reason
    }

    /// Nothing plays before the next program does.
    var waitsForNextProgram: Bool {
        switch self {
        case .nothingPlaying, .startFailed(transient: false, _): true
        default: false
        }
    }

    #if os(iOS) || os(tvOS)
    var message: LiveTVMessage? {
        card.map { LiveTVMessage(title: $0.title, reason: reason, detail: $0.detail, busy: $0.busy) }
    }
    #endif
}

/// The zone a channel's clock times are written in: the profile's, as in
/// the guide. A library title keeps the device's.
@MainActor
func playerClockZone(_ viewModel: PlayerViewModel) -> TimeZone {
    viewModel.isLiveChannelPlayback ? LiveTVStore.shared.displayTimeZone : .current
}

// The phone's player for a channel draws its own controls (`LiveTVStreamView`).
#if !os(iOS)
/// A calm full-screen card for the moments a channel has no picture, with
/// the channel controls, so the viewer is never stuck on it.
struct LiveChannelCard: View {
    let channel: LiveTVChannel?
    let phase: LiveChannelSession.Phase
    let onGuide: () -> Void
    let onChannels: () -> Void
    /// Changes the channel by this many places. Nil when there is no other.
    let onStep: ((Int) -> Void)?
    var channelsPresented = false
    @Environment(\.locale) private var locale

    private var upNext: LiveTVOnNowCard.UpNext? {
        channel.flatMap { LiveTVStore.shared.awaited(on: $0.id, in: phase, locale: locale) }
    }

    #if os(tvOS)
    private enum Control: Hashable { case guide, down, up, channels }
    @FocusState private var focused: Control?

    /// Too long to sit through: the card offers the guide first.
    private static let longWait: TimeInterval = 10 * 60
    private var isLongWait: Bool {
        upNext.map { $0.start.timeIntervalSince(LiveTVStore.shared.serverNow) > Self.longWait } ?? false
    }

    /// What the viewer picked, while it is on its way.
    private var program: String? {
        guard phase == .tuning, let channel else { return nil }
        let title = LiveTVStore.shared.nowAndNext(for: channel.id).now?.gridTitle(locale: locale)
        return title == channel.name ? nil : title
    }
    #endif

    var body: some View {
        if let card = phase.card {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: Self.spacing) {
                    if card.busy {
                        ProgressView()
                            .tint(.white)
                            .accessibilityHidden(true)
                    }
                    if let channel, !channel.name.isEmpty {
                        HStack(spacing: Self.tileSize * 0.3) {
                            LiveTVChannelTile(channel: channel, size: Self.tileSize)
                            Text(verbatim: channel.displayName)
                                .font(Self.captionFont)
                                .foregroundStyle(Color.white.opacity(0.7))
                        }
                    }
                    #if os(tvOS)
                    if let program {
                        Text(verbatim: program)
                            .font(Self.titleFont)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        Text(card.title)
                            .font(Self.bodyFont)
                            .foregroundStyle(Color.white.opacity(0.75))
                    } else {
                        title(card.title)
                    }
                    #else
                    title(card.title)
                    #endif
                    if let reason = phase.reason {
                        Text(verbatim: reason)
                            .font(Self.bodyFont)
                            .foregroundStyle(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                    }
                    // The time says more than "soon".
                    if let detail = card.detail, upNext == nil || phase != .nothingPlaying(between: true) {
                        Text(detail)
                            .font(Self.bodyFont)
                            .foregroundStyle(Color.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                    }
                    if let upNext {
                        Text(verbatim: LiveTVStore.shared.format(locale: locale)
                            .upNext(upNext, now: LiveTVStore.shared.serverNow))
                            .font(Self.bodyFont)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    controls
                        .padding(.top, 8)
                }
                .padding(Self.padding)
                .frame(maxWidth: Self.maxWidth)
                .accessibilityElement(children: .contain)
            }
            .transition(.opacity)
        }
    }

    private func title(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(Self.titleFont)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
    }

    private var controls: some View {
        HStack(spacing: Self.spacing) {
            #if os(tvOS)
            // The same order as the player's own row.
            stepButtons
            #endif
            Button(action: onGuide) {
                Label { Text(.tvGuideGuide) } icon: { Image(systemName: "tablecells") }
            }
            #if os(tvOS)
            .focused($focused, equals: .guide)
            #endif
            Button(action: onChannels) {
                Label { Text(.tvPlayerChannels) } icon: { Image(systemName: "list.bullet") }
            }
            #if os(tvOS)
            .focused($focused, equals: .channels)
            #endif
            #if !os(tvOS)
            stepButtons
            #endif
        }
        #if os(tvOS)
        // The system style fills a button with the app's near-white tint and
        // draws its label in it too.
        .buttonStyle(TVBrowseControlPillStyle())
        .fixedSize(horizontal: false, vertical: true)
        .focusSection()
        // Nothing sits above or below the row, so the channel keys work here
        // as they do over the picture.
        .onMoveCommand { direction in
            if direction == .down { onStep?(1) } else if direction == .up { onStep?(-1) }
        }
        // The card is the screen's only focus owner while it shows.
        .defaultFocus($focused, isLongWait ? .guide : .channels, priority: .userInitiated)
        // The card opens while the channel tunes. Once the wait turns out to be
        // long, the button it landed on hands over, unless the viewer moved.
        .onChange(of: isLongWait) { _, long in
            if long, focused == .channels, !channelsPresented { focused = .guide }
        }
        .onChange(of: channelsPresented) { _, open in
            // The row is still disabled in this update, and tvOS then picks its
            // first button itself, which changes the channel.
            if !open { DispatchQueue.main.async { focused = .channels } }
        }
        .modifier(LiveTVRowLanding(focus: $focused, entry: isLongWait ? .guide : .channels))
        #else
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(.white)
        .controlSize(.large)
        #endif
    }

    private func stepIcon(_ name: String) -> some View {
        Image(systemName: name)
            #if os(tvOS)
            // As tall as the buttons with a name.
            .frame(maxHeight: .infinity)
            #endif
    }

    @ViewBuilder
    private var stepButtons: some View {
        if let onStep {
            Button { onStep(-1) } label: { stepIcon("chevron.up") }
                .accessibilityLabel(Text(.tvPlayerChannelDown))
                #if os(tvOS)
                .focused($focused, equals: .down)
                #endif
            Button { onStep(1) } label: { stepIcon("chevron.down") }
                .accessibilityLabel(Text(.tvPlayerChannelUp))
                #if os(tvOS)
                .focused($focused, equals: .up)
                #endif
        }
    }

    #if os(tvOS)
    private static let spacing: CGFloat = 28
    private static let tileSize: CGFloat = 52
    private static let padding: CGFloat = 80
    private static let maxWidth: CGFloat = 1450
    private static let captionFont = Font.siloCaption
    private static let titleFont = Font.siloHeadline
    private static let bodyFont = Font.siloBody
    #else
    private static let spacing: CGFloat = 14
    private static let tileSize: CGFloat = 30
    private static let padding: CGFloat = 28
    private static let maxWidth: CGFloat = 480
    private static let captionFont = Font.subheadline.weight(.semibold)
    private static let titleFont = Font.title3.weight(.semibold)
    private static let bodyFont = Font.subheadline
    #endif
}

#if os(tvOS)
/// tvOS enters a row that appears together with the player at its first
/// button, whatever was asked for before. That is Previous channel, and Select
/// there would leave the channel the viewer has just picked. This moves the
/// first landing to `entry`. Nil leaves the row to its own claim.
struct LiveTVRowLanding<Control: Hashable>: ViewModifier {
    let focus: FocusState<Control?>.Binding
    let entry: Control?
    @State private var awaitsLanding = true

    func body(content: Content) -> some View {
        content.onChange(of: focus.wrappedValue) { _, landed in
            guard awaitsLanding, let entry, let landed else { return }
            awaitsLanding = false
            if landed != entry { focus.wrappedValue = entry }
        }
    }
}
#endif

extension LiveChannelCard {
    init(
        session: LiveChannelSession, onGuide: @escaping () -> Void, onChannels: @escaping () -> Void,
        channelsPresented: Bool = false, showsPicture: Bool = true
    ) {
        #if os(tvOS)
        let onStep: ((Int) -> Void)? = LiveTVStore.shared.canStep(from: session.channelId)
            ? { LiveTVStore.shared.stepChannel($0) } : nil
        #else
        let onStep: ((Int) -> Void)? = session.canChangeChannel
            ? { $0 > 0 ? session.channelUp() : session.channelDown() } : nil
        #endif
        self.init(
            channel: session.channel, phase: session.phase.displayed(showsPicture: showsPicture),
            onGuide: onGuide, onChannels: onChannels, onStep: onStep, channelsPresented: channelsPresented
        )
    }
}

/// The channel's own line in the player: Live or "Go to live", what is on
/// next, and the channel controls.
struct LiveChannelStatus: View {
    let viewModel: PlayerViewModel
    let session: LiveChannelSession
    let store: LiveTVStore
    @Environment(\.locale) private var locale

    var body: some View {
        // The player reports only when its own position moves. While it is
        // paused the channel still moves on, so the clock keeps this current.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let behind = liveChannelIsBehind(viewModel, at: context.date)
            HStack(spacing: 10) {
                if behind {
                    #if !os(tvOS)
                    Text(.tvPlayerGoLive)
                        .font(Self.font)
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, Self.badgePadding)
                        .padding(.vertical, Self.badgePadding / 3)
                        .background(Capsule().fill(Color.white))
                    #endif
                } else {
                    HStack(spacing: 6) {
                        Circle().fill(Color.red).frame(width: Self.dot, height: Self.dot)
                        Text(.tvPlayerLive)
                            .font(Self.font)
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, Self.badgePadding)
                    .padding(.vertical, Self.badgePadding / 3)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                if let next = store.nowAndNext(for: session.channelId).next,
                   let title = next.gridTitle(locale: locale) {
                    Text(.tvPlayerNext(AppLanguage.isolated(title)))
                        .font(Self.font)
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
        }
    }

    #if os(tvOS)
    private static let font = Font.system(size: 24, weight: .semibold)
    private static let badgePadding: CGFloat = 18
    private static let dot: CGFloat = 12
    #else
    private static let font = Font.footnote.weight(.semibold)
    private static let badgePadding: CGFloat = 10
    private static let dot: CGFloat = 7
    #endif
}
#endif

/// Whether the player is behind the channel, for a control that offers
/// "Go to live".
@MainActor
func liveChannelIsBehind(_ viewModel: PlayerViewModel, at now: Date = Date()) -> Bool {
    guard let play = viewModel.liveChannelPlay, !viewModel.isStartingPlayback else { return false }
    return LiveChannelSeek.isBehindLive(position: viewModel.currentTime, tune: play.tune, now: now)
}

#if os(tvOS)
/// Before live by at least a short skip, from the place being picked if there is one.
@MainActor
func liveChannelCanSkipForward(_ viewModel: PlayerViewModel, at now: Date = Date()) -> Bool {
    guard let play = viewModel.liveChannelPlay, !viewModel.isStartingPlayback else { return false }
    return LiveChannelSeek.canSkipForward(position: viewModel.timelinePosition, tune: play.tune, now: now)
}
#endif

#if os(macOS)
/// The channel's row in the Mac player controls: Live or "Go to live", what
/// is on next, and channel down, up and the list.
struct LiveChannelControlStrip: View {
    let viewModel: PlayerViewModel
    let session: LiveChannelSession
    let onShowChannels: () -> Void
    let onShowDetails: (LiveTVProgramSelection) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 10) {
            if let channel = session.channel {
                LiveTVChannelTile(channel: channel, size: 26)
            }
            // "Go to live" is a button only while there is somewhere to go.
            // At the live point the badge is a label, not a control that
            // does nothing.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let status = LiveChannelStatus(viewModel: viewModel, session: session, store: .shared)
                if liveChannelIsBehind(viewModel, at: context.date) {
                    Button {
                        viewModel.goToLiveChannelPoint()
                    } label: {
                        status
                    }
                    .buttonStyle(.plain)
                } else {
                    status
                }
            }

            Spacer(minLength: 8)

            if session.canChangeChannel {
                stripButton("chevron.up", label: .tvPlayerChannelDown) { session.channelDown() }
                stripButton("chevron.down", label: .tvPlayerChannelUp) { session.channelUp() }
            }
            if LiveTVProgramSelection.onNow(session.channel, store: .shared) != nil {
                stripButton("info.circle", label: .tvMenuDetails) {
                    // Another program can have started since the strip was drawn.
                    if let program = LiveTVProgramSelection.onNow(session.channel, store: .shared) { onShowDetails(program) }
                }
            }
            Button {
                LiveTVStore.shared.requestFullGuide(channelID: session.channelId)
                dismiss()
            } label: {
                Label { Text(.tvGuideGuide) } icon: { Image(systemName: "tablecells") }
            }
            Button(action: onShowChannels) {
                Label { Text(.tvPlayerChannels) } icon: { Image(systemName: "list.bullet") }
            }
        }
    }

    private func stripButton(
        _ systemName: String, label: LocalizedStringResource, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }
}
#endif
