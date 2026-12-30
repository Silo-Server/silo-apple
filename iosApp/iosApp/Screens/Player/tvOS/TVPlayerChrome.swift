#if os(tvOS)
import SwiftUI

/// Where everything stands in the Apple TV player, for films, episodes and
/// both kinds of channel. All of it is measured from the edge of the screen.
enum TVPlayerMetrics {
    static let margin: CGFloat = 80
    static let top: CGFloat = 60
    static let buttonHeight: CGFloat = 66
    /// What shows of the rows under the buttons, and their room while one has focus.
    static let shelfPeek: CGFloat = 118
    static let shelfOpen: CGFloat = 376
    static let rowHeight: CGFloat = 350
    static let shelfSpacing: CGFloat = 18
    /// The bottom of the button row while no row has focus.
    static let buttonsBottom = shelfPeek + shelfSpacing
    /// The bottom of a menu, which stands over the timeline.
    static let menuBottom: CGFloat = 326
    /// What subtitles rise above.
    static let dockHeight: CGFloat = 310
    static let openDockHeight: CGFloat = 570
}

/// Everything around the picture: what plays at the top, and the timeline, the
/// buttons and the rows at the bottom.
struct TVPlayerChrome<Identity: View, Corner: View, Timeline: View, Buttons: View, Shelf: View>: View {
    /// Only the timeline shows, after a skip over the picture.
    var isTimelineOnly = false
    /// A row under the buttons has focus.
    var isShelfOpen = false
    /// A menu stands over the timeline.
    var isMenuOpen = false
    @ViewBuilder let identity: Identity
    /// The clock and what stands under it.
    @ViewBuilder let corner: Corner
    @ViewBuilder let timeline: Timeline
    @ViewBuilder let buttons: Buttons
    @ViewBuilder let shelf: Shelf

    var body: some View {
        ZStack(alignment: .bottom) {
            shade
            if !isTimelineOnly {
                HStack(alignment: .top, spacing: 60) {
                    identity
                        .frame(maxWidth: 1080, alignment: .leading)
                        .opacity(isMenuOpen ? 0 : 1)
                    Spacer(minLength: 0)
                    corner
                }
                .shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                .padding(.horizontal, TVPlayerMetrics.margin)
                .padding(.top, TVPlayerMetrics.top)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            VStack(alignment: .leading, spacing: 0) {
                timeline
                    .padding(.horizontal, TVPlayerMetrics.margin)
                // Empty after a skip, but the timeline keeps its place.
                ZStack(alignment: .leading) { Color.clear; buttons }
                    .frame(height: 70)
                    .padding(.top, 16)
                    .padding(.horizontal, TVPlayerMetrics.margin)
                    .opacity(isTimelineOnly ? 0 : 1)
                    .accessibilityHidden(isTimelineOnly)
                ZStack(alignment: .top) { Color.clear; shelf }
                    .frame(height: isShelfOpen ? TVPlayerMetrics.shelfOpen : TVPlayerMetrics.shelfPeek, alignment: .top)
                    .clipped()
                    .padding(.top, TVPlayerMetrics.shelfSpacing)
                    // Not fully clear: tvOS would take focus off the row that opened Info.
                    .opacity(isTimelineOnly ? 0 : isMenuOpen ? (isShelfOpen ? 0.02 : 0) : 1)
                    .accessibilityHidden(isTimelineOnly || isMenuOpen)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.24), value: isShelfOpen)
    }

    private var shade: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color: .clear, location: isShelfOpen ? 0.24 : 0.45),
                .init(color: .black.opacity(isShelfOpen ? 0.86 : 0.78), location: isShelfOpen ? 0.62 : 0.88)
            ], startPoint: .top, endPoint: .bottom)
            if !isTimelineOnly {
                LinearGradient(stops: [
                    .init(color: .black.opacity(0.66), location: 0), .init(color: .clear, location: 0.26)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The time of day, and when what plays ends.
struct TVPlayerClock<Extra: View>: View {
    let timeZone: TimeZone
    let ends: (Date) -> Date?
    @ViewBuilder let extra: Extra
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = Date()
                VStack(alignment: .trailing, spacing: 8) {
                    Text(verbatim: time(now)).font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                    if let end = ends(now) {
                        Text(.playerScrubberEndsAt(time(end)))
                            .font(.system(size: 27, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            extra
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }

    private func time(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }
}

/// How long the sleep timer still runs.
struct TVPlayerSleepCapsule: View {
    let timer: SleepTimer

    var body: some View {
        if timer.isActive {
            Label(PlayerTimeFormatter.formatCountdown(timer.remainingSeconds), systemImage: "moon.fill")
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .padding(.vertical, 11)
                .siloPlayerGlass(in: Capsule())
        }
    }
}

/// Says why the picture stands still once the controls are hidden.
struct TVPlayerPausedCapsule: View {
    var body: some View {
        Label(AppLanguage.string(.playerStatsPhasePaused), systemImage: "pause.fill")
            .font(.system(size: 25, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .siloPlayerGlass(in: Capsule())
            .padding(.horizontal, TVPlayerMetrics.margin)
            .padding(.top, TVPlayerMetrics.top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

/// A button of the player's row: a capsule with its icon and name. A bare
/// focusable view, because a button style of tvOS draws a surface of its own.
struct TVPlayerButton<Focus: Hashable>: View {
    let title: LocalizedStringResource
    let systemImage: String
    let focus: FocusState<Focus?>.Binding
    let target: Focus
    var identifier: String?
    /// Its menu is open.
    var isOpen = false
    /// Drawn as the target of Select while the picture has the remote.
    var isLit = false
    /// Stands out from the picture, for a button that comes by itself.
    var isProminent = false
    var allowsFocus = true
    let action: () -> Void

    var body: some View {
        let focused = isLit || (focus.wrappedValue == target && !isOpen)
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 25, weight: .semibold))
                // Pause and Play take the same room.
                .frame(width: 32)
            Text(title).font(.system(size: 25, weight: .semibold)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(focused ? Color.black : .white)
        .padding(.horizontal, 24)
        .frame(height: TVPlayerMetrics.buttonHeight)
        .background(Capsule().fill(
            focused ? Color.white : isOpen ? .white.opacity(0.26) : .black.opacity(isProminent ? 0.8 : 0.42)
        ))
        .overlay(Capsule().stroke(.white.opacity(focused ? 0 : isProminent ? 0.6 : 0.2), lineWidth: 1.5))
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: focused)
        .contentShape(Capsule())
        .focusable(allowsFocus)
        .focused(focus, equals: target)
        .onTapGesture(perform: action)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(identifier ?? "")
        .background {
            GeometryReader { proxy in
                Color.clear.onChange(of: isOpen) { _, open in
                    if open { TVPlayerMenuAnchor.shared.x = proxy.frame(in: .global).minX }
                }
            }
        }
    }
}

/// Where the button of the open menu starts. The menu and the dialogs opened
/// from it are view controllers of their own, which preferences don't reach.
@MainActor
@Observable
final class TVPlayerMenuAnchor {
    static let shared = TVPlayerMenuAnchor()
    var x: CGFloat = TVPlayerMetrics.margin
}
#endif
