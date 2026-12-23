#if os(tvOS)
import SwiftUI
import UIKit

// MARK: - Primary pill

/// VidHub-style primary play button. White, large, dominant —
/// this is the one element the eye should land on first in the hero.
struct TVPrimaryPillButton: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var stabilizesFocusMotion = false
    var fixedWidth: CGFloat? = nil
    let action: () -> Void
    /// Optional focus binding so the owning detail view can both observe and
    /// claim this button's focus. Combined with `.defaultFocus(…priority:
    /// .userInitiated)` on the scroll container, this is the reliable way to
    /// make Play win initial focus over any geometrically-higher control —
    /// `prefersDefaultFocus(_:in:)` loses to geometry in practice here.
    var focused: FocusState<Bool>.Binding? = nil

    var body: some View {
        Button(action: action) {
            TVPrimaryPillLabel(
                icon: icon,
                title: title,
                subtitle: subtitle,
                stabilizesFocusMotion: stabilizesFocusMotion,
                fitsFixedWidth: fixedWidth != nil
            )
        }
        .buttonStyle(
            TVPillButtonStyle(
                kind: .primary,
                focusTreatment: .compact,
                stabilizesFocusMotion: stabilizesFocusMotion,
                fixedWidth: fixedWidth,
                progress: progress
            )
        )
        .applyOptionalFocus(focused)
    }
}

private struct TVPrimaryPillLabel: View {
    let icon: String
    let title: String
    let subtitle: String?
    let stabilizesFocusMotion: Bool
    /// The pill has a fixed width, so the text must fit the space left
    /// beside the icon: it scales down, then truncates, instead of drawing
    /// past the capsule. Without a fixed width the pill grows to fit.
    let fitsFixedWidth: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 31, weight: .bold))
                .frame(width: 36, height: 36)
            if isFocused || stabilizesFocusMotion {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 29, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(fitsFixedWidth ? 0.7 : 1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: !fitsFixedWidth, vertical: false)
                .transition(
                    stabilizesFocusMotion
                        ? .opacity
                        : .opacity.combined(with: .move(edge: .leading))
                )
            }
        }
        .animation(.easeInOut(duration: 0.18), value: isFocused)
    }
}

private extension View {
    @ViewBuilder
    func applyOptionalFocus(_ binding: FocusState<Bool>.Binding?) -> some View {
        if let binding {
            self.focused(binding)
        } else {
            self
        }
    }
}

// MARK: - Secondary pill

/// Apple-TV-style dark secondary pill. Sits next to `TVPrimaryPillButton`
/// in the hero row. Filled dark squared tile with white icon + label — Apple
/// uses this for "Play Free Episode" alongside a white "Subscribe"
/// button; we use it for "Start Over" alongside a white "Resume …".
struct TVSecondaryPillButton: View {
    let icon: String
    let title: String
    /// Same opt-in as `TVPrimaryPillButton`: no scale on focus, so only the
    /// fill changes and the row never shifts under the pill.
    var stabilizesFocusMotion = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .semibold))
                    .frame(width: 36, height: 36, alignment: .center)
                Text(title)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(
            TVPillButtonStyle(
                kind: .secondary,
                focusTreatment: .compact,
                stabilizesFocusMotion: stabilizesFocusMotion
            )
        )
        .accessibilityLabel(title)
    }
}

// MARK: - Circle menu button

/// Circle-shaped button that opens an app-owned `TVActionPopoverMenu`
/// anchored below it. Same visual footprint as `TVCircleActionButton`.
///
/// This deliberately does not use the system `Menu`: on tvOS that is a
/// context-menu interaction with ~1 s present and ~1.2 s dismiss springs,
/// and it swallows d-pad input until the dismiss completes. The popover
/// closes synchronously and hands focus straight back to this button.
struct TVCircleMenuButton: View {
    let icon: String
    /// Short label revealed while focused ("Version", "More"). Nil keeps the
    /// button a fixed icon-only circle.
    let title: String?
    let accessibilityLabel: String
    let stabilizesFocusMotion: Bool
    /// Header shown inside the popover. Defaults to `title`.
    let menuTitle: String?
    let items: () -> [TVActionPopoverItem]
    let onOpen: (() -> Void)?
    let onSelect: (TVActionPopoverItem) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @State private var isPresented = false
    @State private var presentationId = UUID()
    @State private var isPressed = false
    @State private var focusReturn: Task<Void, Never>?

    init(
        icon: String = "ellipsis",
        title: String? = nil,
        accessibilityLabel: String,
        stabilizesFocusMotion: Bool = false,
        menuTitle: String? = nil,
        items: @escaping () -> [TVActionPopoverItem],
        onOpen: (() -> Void)? = nil,
        onSelect: @escaping (TVActionPopoverItem) -> Void
    ) {
        self.icon = icon
        self.title = title
        self.accessibilityLabel = accessibilityLabel
        self.stabilizesFocusMotion = stabilizesFocusMotion
        self.menuTitle = menuTitle
        self.items = items
        self.onOpen = onOpen
        self.onSelect = onSelect
    }

    var body: some View {
        TVCirclePillSurface(
            icon: icon,
            title: title,
            isFocused: isFocused || isPresented,
            isPressed: isPressed,
            stabilizesFocusMotion: stabilizesFocusMotion
        )
        .accessibilityHidden(true)
        .overlay {
            // The Button is only the focus/press host so the surface owns
            // the pill's geometry. It stays the accessibility element so
            // VoiceOver activation opens the popover.
            Button(action: open) {
                Color.clear
            }
            .buttonStyle(TVCircleFocusHostButtonStyle(isPressed: $isPressed))
            .focused($isFocused)
            .accessibilityLabel(accessibilityLabel)
        }
        // Reading bounds for every closed menu forces the host to resolve
        // the hero's layout during page entry. Publish just the open menu's
        // anchor from a background, keeping the focusable button mounted.
        .background {
            if isPresented {
                Color.clear
                    .anchorPreference(key: TVActionPopoverPreferenceKey.self, value: .bounds) { anchor in
                        [TVActionPopoverRequest(
                            id: presentationId,
                            anchor: anchor,
                            title: menuTitle ?? title ?? accessibilityLabel,
                            items: items(),
                            onSelect: { item in
                                close()
                                onSelect(item)
                            },
                            onClose: close
                        )]
                    }
            }
        }
        .onDisappear {
            focusReturn?.cancel()
            isPresented = false
        }
    }

    private func open() {
        guard isEnabled, !isPresented else { return }
        onOpen?()
        presentationId = UUID()
        isPresented = true
    }

    private func close() {
        guard isPresented else { return }
        isPresented = false
        returnFocus()
    }

    /// The page is disabled while the popover is open and re-enables one
    /// render after the request clears, so a synchronous focus write here
    /// is dropped. Re-assert across a few turns until it sticks.
    private func returnFocus() {
        focusReturn?.cancel()
        focusReturn = Task { @MainActor in
            for attempt in 0..<8 {
                if attempt == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(32))
                }
                if Task.isCancelled || isFocused || isPresented { return }
                isFocused = true
            }
        }
    }
}

// MARK: - Circle button

/// Compact secondary action circle: icon-only at rest so the primary play
/// button dominates, expanding to icon + title while focused. Used for
/// Start Over / Watchlist in the hero row.
struct TVCircleActionButton: View {
    let icon: String
    let iconActive: String?
    let isActive: Bool
    let title: String
    let accessibilityLabel: String
    let stabilizesFocusMotion: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @State private var isPressed = false

    init(
        icon: String,
        iconActive: String? = nil,
        isActive: Bool = false,
        title: String,
        accessibilityLabel: String,
        stabilizesFocusMotion: Bool = false,
        action: @escaping () -> Void
    ) {
        self.icon = icon
        self.iconActive = iconActive
        self.isActive = isActive
        self.title = title
        self.accessibilityLabel = accessibilityLabel
        self.stabilizesFocusMotion = stabilizesFocusMotion
        self.action = action
    }

    private var resolvedIcon: String {
        if isActive, let iconActive { return iconActive }
        return icon
    }

    var body: some View {
        TVCirclePillSurface(
            icon: resolvedIcon,
            title: title,
            isFocused: isFocused,
            isPressed: isPressed,
            stabilizesFocusMotion: stabilizesFocusMotion
        )
        .accessibilityHidden(true)
        .overlay {
            // The Button stays the accessibility element so VoiceOver
            // activation runs `action`; the surface is decorative.
            Button(action: action) {
                Color.clear
            }
            .buttonStyle(TVCircleFocusHostButtonStyle(isPressed: $isPressed))
            .focused($isFocused)
            .accessibilityLabel(accessibilityLabel)
        }
    }
}

/// The visible pill for `TVCircleMenuButton` / `TVCircleActionButton`.
/// Icon-only circle at rest; while focused the title fades in beside the
/// icon and the capsule widens to fit, reflowing the row with it.
///
/// Pure SwiftUI on purpose: the focusable control sits in an overlay so no
/// UIKit-backed host can snap the width. `isFocused` drives an `isExpanded`
/// state written inside `withAnimation`, which puts the width change and
/// the neighbours' reflow into one transaction.
private struct TVCirclePillSurface: View {
    let icon: String
    let title: String?
    let isFocused: Bool
    let isPressed: Bool
    let stabilizesFocusMotion: Bool

    @State private var isExpanded = false

    private var canExpand: Bool {
        guard let title else { return false }
        return !title.isEmpty
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 31, weight: .semibold))
                .frame(width: 38, height: 38, alignment: .center)
                .contentTransition(.symbolEffect(.replace))
            if isExpanded, let title {
                Text(title)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    // Fade in once the capsule has started opening; fade out
                    // fast so no text is visible while it closes. The clip
                    // below is the backstop.
                    .transition(
                        .asymmetric(
                            insertion: .opacity.animation(
                                TVCircleFocusMotion.reveal.delay(0.06)
                            ),
                            removal: .opacity.animation(TVCircleFocusMotion.dismiss)
                        )
                    )
            }
        }
        .padding(.horizontal, isExpanded ? 28 : 0)
        .foregroundColor(isFocused ? .black : .white)
        // A 76×76 capsule is a circle; the title widens it into a pill
        // without changing the row height.
        .frame(minWidth: 76)
        .frame(height: 76)
        .background(
            Capsule().fill(
                isFocused ? .white : Color.white.opacity(0.10)
            )
        )
        .clipShape(Capsule())
        .scaleEffect(scale)
        .shadow(
            color: .black.opacity(isFocused ? 0.34 : 0.0),
            radius: isFocused ? 16 : 0,
            y: isFocused ? 6 : 0
        )
        .animation(TVCircleFocusMotion.resize, value: isFocused)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isPressed)
        .onChange(of: isFocused, initial: true) { _, focused in
            let expanded = focused && canExpand
            guard expanded != isExpanded else { return }
            withAnimation(TVCircleFocusMotion.resize) {
                isExpanded = expanded
            }
        }
    }

    private var scale: CGFloat {
        let base: CGFloat = isFocused && !stabilizesFocusMotion ? 1.1 : 1.0
        return isPressed ? base * 0.95 : base
    }
}

/// Invisible, full-size focus and press host laid over `TVCirclePillSurface`.
/// Suppresses the system focus halo (the surface paints its own) and mirrors
/// the press state out so the surface can react to it.
struct TVCircleFocusHostButtonStyle: ButtonStyle {
    let isPressed: Binding<Bool>?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
            .focusEffectDisabled()
            .onChange(of: configuration.isPressed) { _, pressed in
                isPressed?.wrappedValue = pressed
            }
    }
}

/// One motion vocabulary for the expanding circles so the capsule, the
/// row reflow, and the title all move together.
enum TVCircleFocusMotion {
    /// Capsule width and neighbor reflow. A plain smooth ease; springs read
    /// as wobble on a 10-foot UI.
    static let resize = Animation.smooth(duration: 0.28, extraBounce: 0)
    /// Title arriving with the capsule.
    static let reveal = Animation.easeOut(duration: 0.18)
    /// Title leaving ahead of the capsule shrink.
    static let dismiss = Animation.easeIn(duration: 0.08)
}

// MARK: - Detail action row

/// Focus targets in `TVDetailActionRow`. Each playback selector has its own
/// value so returning to the row can land on the exact control the viewer left.
enum TVDetailAction: Hashable {
    case play
    case startOver
    case edition
    case version
    case audio
    case subtitles
    case watchlist
    case rating
    case more
}

/// Row actions that are mounted but disabled, reported by the playback
/// selectors so the row never offers one as its entry target.
struct TVDisabledDetailActionsKey: PreferenceKey {
    static let defaultValue: Set<TVDetailAction> = []

    static func reduce(value: inout Set<TVDetailAction>, nextValue: () -> Set<TVDetailAction>) {
        value.formUnion(nextValue())
    }
}

/// The action row's focus, handed to each of its controls, including the
/// playback selectors the page builds.
struct TVDetailActionFocus {
    let focusedAction: FocusState<TVDetailAction?>.Binding
    /// The control focus lands on when it enters the page's focus scope.
    let entryAction: TVDetailAction
    /// The page's focus scope.
    let namespace: Namespace.ID
}

extension View {
    /// Binds this control to `action` in the action row's focus, and makes
    /// it the page's default focus while it is the row's entry action. When
    /// a popover closes and the page is enabled again, focus then goes
    /// straight back to the control that opened it instead of flashing Play
    /// for a frame.
    func tvDetailActionFocus(_ action: TVDetailAction, _ focus: TVDetailActionFocus) -> some View {
        focused(focus.focusedAction, equals: action)
            .prefersDefaultFocus(focus.entryAction == action, in: focus.namespace)
    }
}

/// Shared native focus row for movie, episode, season and series detail pages.
/// The only imperative focus work is a bounded page-entry retry for Play;
/// directional movement remains owned by the tvOS focus engine.
struct TVDetailActionRow<PlaybackSelectors: View, MoreMenu: View>: View {
    enum InitialFocusScope: Equatable {
        case page
        case season(key: String?)
    }

    let playTitle: String?
    let playSubtitle: String?
    var playProgress: Double? = nil
    let onPlay: () -> Void
    let onStartOver: (() -> Void)?
    let inWatchlist: Bool
    let onToggleWatchlist: () -> Void
    /// Stable identity for the detail page. A newly opened content page gets
    /// one bounded Play-focus claim; changing seasons within that page does
    /// not steal focus back from the season row.
    let focusResetKey: String
    let initialFocusScope: InitialFocusScope
    let focusNamespace: Namespace.ID
    /// Opt-in treatment used by the redesigned Movie and Series pages. Play
    /// stays a labeled pill and no control scales on focus; secondary circles
    /// still widen to reveal their title, reflowing the row horizontally only.
    var stabilizesFocusMotion = false
    /// Series reserves one compact width across Play/Resume episode labels.
    /// Movies leave this nil so short labels use their natural pill width.
    var primaryButtonWidth: CGFloat? = nil
    /// The Series hero turns the main button into Request Season (or an air
    /// date) while an upcoming or missing episode card has focus, and hides
    /// it when that card offers nothing. A disabled one is drawn dimmed.
    var showsPlayButton = true
    var playIcon = "play.fill"
    /// The gap card's request state while the main button acts for it, so
    /// VoiceOver reads it as the card does (Notify me as a toggle).
    var playGapRequest: (state: EpisodeGapRequestState, season: Int)? = nil
    var isPlayDisabled = false
    /// Off when the main button does something other than play (the
    /// Series hero's Request Season), so the remote's Play/Pause never
    /// triggers it.
    var handlesPlayPauseCommand = true
    var isPlaybackLoading = false
    var allowsInitialPlayFocus = true
    var tracksInitialFocusNavigation = false
    /// The viewer's rating, shown as a star button between Watchlist and
    /// More, with its hint line under the row. Nil leaves both out.
    var rating: TVDetailRating? = nil
    /// Mirrors "the star button is editing" out to the page, which disables
    /// everything below the row meanwhile.
    var isRatingEditing: Binding<Bool>? = nil

    /// Reports focus entering and leaving the row.
    var onFocusChange: ((Bool) -> Void)? = nil
    /// The item Play starts. What its start needs is read while Play has
    /// focus (`PlaybackStartWarmup`); nil where Play starts nothing.
    var playTarget: PlayTarget? = nil
    /// Receives the row's focus; apply `tvDetailActionFocus(_:_:)` to each
    /// selector so the row can restore it.
    @ViewBuilder let playbackSelectors: (TVDetailActionFocus) -> PlaybackSelectors
    @ViewBuilder let moreMenu: () -> MoreMenu

    @Environment(\.resetFocus) private var resetFocus
    @Environment(\.locale) private var locale
    /// Held here, not by the page, because it changes on every Left and
    /// Right in the row. Held above the row, each press re-evaluated or
    /// re-resolved the whole page (hero text, every rail), which made the
    /// row slow to move on older Apple TVs.
    @FocusState private var focusedAction: TVDetailAction?
    @State private var didResetInitialPlayFocus = false
    @State private var initialFocusSeasonKey: String?
    @State private var initialPlayFocusTask: Task<Void, Never>?
    @State private var lastFocusedAction: TVDetailAction = .play
    @State private var disabledActions: Set<TVDetailAction> = []
    @State private var ratingEditor = TVRatingEditor()
    @Environment(\.layoutDirection) private var layoutDirection

    struct PlayTarget: Hashable {
        let contentId: String
        let libraryId: Int?
    }

    private func warmPlayStart(focused: Bool) {
        if focused, let playTarget {
            PlaybackStartWarmup.shared.playFocused(contentId: playTarget.contentId, libraryId: playTarget.libraryId)
        } else {
            PlaybackStartWarmup.shared.playLostFocus()
        }
    }

    var body: some View {
        HStack(spacing: stabilizesFocusMotion ? 18 : 36) {
            if playTitle != nil || stabilizesFocusMotion {
                if showsPlayButton {
                    TVPrimaryPillButton(
                        icon: playIcon,
                        title: playTitle ?? AppLanguage.string(
                            isPlaybackLoading ? .detailEpisodesLoading : .commonPlay,
                            locale: locale
                        ),
                        subtitle: playSubtitle,
                        progress: playProgress,
                        stabilizesFocusMotion: stabilizesFocusMotion,
                        fixedWidth: primaryButtonWidth,
                        action: onPlay
                    )
                    .accessibilityEpisodeGapAction(
                        playGapRequest?.state ?? .none, season: playGapRequest?.season ?? 0, locale: locale
                    )
                    .disabled(playTitle == nil || isPlayDisabled || isEditingRating)
                    .tvDetailActionFocus(.play, actionFocus)
                    .onGeometryChange(for: Bool.self) { proxy in
                        proxy.size.width > 0 && proxy.size.height > 0
                    } action: { isLaidOut in
                        // Series mounts a disabled placeholder while its first
                        // playable episode is still loading. Do not consume
                        // the page's one-shot focus claim until Play is live.
                        guard isLaidOut, playTitle != nil else { return }
                        resetInitialPlayFocus()
                    }
                    .opacity(isPlayDisabled ? 0.45 : 1)
                }

                if let onStartOver {
                    TVCircleActionButton(
                        icon: "backward.end.fill",
                        title: AppLanguage.string(.detailStartOver, locale: locale),
                        accessibilityLabel: AppLanguage.string(.detailStartOver, locale: locale),
                        stabilizesFocusMotion: stabilizesFocusMotion,
                        action: onStartOver
                    )
                    .disabled(isEditingRating)
                    .tvDetailActionFocus(.startOver, actionFocus)
                }

                playbackSelectors(actionFocus)
                    .disabled(isEditingRating)
            }

            TVCircleActionButton(
                icon: "bookmark",
                iconActive: "bookmark.fill",
                isActive: inWatchlist,
                title: AppLanguage.string(
                    !stabilizesFocusMotion && inWatchlist ? .personalWatchlistRemove : .detailWatchlist,
                    locale: locale
                ),
                accessibilityLabel: AppLanguage.string(
                    inWatchlist ? .detailWatchlistRemove : .detailWatchlistAdd,
                    locale: locale
                ),
                stabilizesFocusMotion: stabilizesFocusMotion,
                action: onToggleWatchlist
            )
            .disabled(isEditingRating)
            .tvDetailActionFocus(.watchlist, actionFocus)

            if let rating {
                // While editing, this is the only enabled control on the
                // page, so Left, Right, Up and Down find no focus target and
                // reach the row's move handler below.
                TVRatingActionButton(
                    rating: rating,
                    editor: ratingEditor,
                    onSelect: { selectRating(rating) },
                    onHold: { holdRating(rating) },
                    onCancel: { ratingEditor.cancel() },
                    onAdjust: { ratingEditor.step($0) }
                )
                .tvDetailActionFocus(.rating, actionFocus)
            }

            moreMenu()
                .disabled(isEditingRating)
                .tvDetailActionFocus(.more, actionFocus)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The hint hangs below the row without taking layout space, so the
        // hero and everything under it stay where they are.
        .overlay(alignment: .bottomLeading) {
            if let rating {
                TVRatingHintLine(hint: ratingEditor.hint(isSeries: rating.isSeries))
                    .offset(y: TVRatingHintLine.slotHeight + Self.ratingHintSpacing)
            }
        }
        .focusSection()
        // Entering the row from below lands on the last focused action,
        // else Play, instead of whichever control sits above the season
        // pill or card the focus came from.
        .defaultFocus($focusedAction, entryAction, priority: .userInitiated)
        .onChange(of: focusedAction) { _, action in
            if action == .play { TVFrameHitchMonitor.mark("play focused") }
            warmPlayStart(focused: action == .play)
            if let action { lastFocusedAction = action }
            if action != .rating { ratingEditor.focusLost() }
        }
        .onChange(of: playTarget) { warmPlayStart(focused: focusedAction == .play) }
        .onDisappear { PlaybackStartWarmup.shared.playLostFocus() }
        .onChange(of: focusedAction != nil) { _, focused in
            onFocusChange?(focused)
        }
        .onChange(of: ratingEditor.isEditing) { _, editing in
            isRatingEditing?.wrappedValue = editing
        }
        .onChange(of: rating?.score) { _, score in
            ratingEditor.ratingChanged(to: RatingScore(server: score))
        }
        .task(id: ratingEditor.messageGeneration) {
            guard ratingEditor.message != nil else { return }
            let generation = ratingEditor.messageGeneration
            try? await Task.sleep(for: Self.ratingMessageDuration)
            guard !Task.isCancelled else { return }
            ratingEditor.expireMessage(generation: generation)
        }
        .onPreferenceChange(TVDisabledDetailActionsKey.self) { actions in
            disabledActions = actions
        }
        // Native Up reaches the description or episode tabs when available.
        // Consume unhandled moves at the page boundary. While the star button
        // edits, Left and Right change the draft.
        .onMoveCommand { direction in
            guard ratingEditor.isEditing else { return }
            switch direction {
            case .left: ratingEditor.step(layoutDirection == .rightToLeft ? .up : .down)
            case .right: ratingEditor.step(layoutDirection == .rightToLeft ? .down : .up)
            default: break
            }
        }
        .onPlayPauseCommand {
            if handlesPlayPauseCommand, playTitle != nil, showsPlayButton, !isPlayDisabled,
               !ratingEditor.isEditing { onPlay() }
        }
        .onChange(of: allowsInitialPlayFocus) { _, allowed in
            if !allowed {
                didResetInitialPlayFocus = true
                cancelInitialPlayFocusRetry()
            }
        }
        .task(id: focusResetKey) {
            cancelInitialPlayFocusRetry()
            lastFocusedAction = .play
            didResetInitialPlayFocus = !allowsInitialPlayFocus
            initialFocusSeasonKey = seasonKey
            await Task.yield()
            guard playTitle != nil else { return }
            resetInitialPlayFocus()
        }
        .onChange(of: playTitle, initial: true) { _, title in
            guard title != nil else { return }
            resetInitialPlayFocus()
        }
        .onChange(of: seasonKey, initial: true) { _, seasonKey in
            guard let seasonKey else { return }
            if initialFocusSeasonKey == nil {
                initialFocusSeasonKey = seasonKey
            } else if initialFocusSeasonKey != seasonKey {
                didResetInitialPlayFocus = true
                cancelInitialPlayFocusRetry()
            }
        }
        .onDisappear {
            cancelInitialPlayFocusRetry()
            ratingEditor.focusLost()
        }
    }

    private static var ratingHintSpacing: CGFloat { 12 }
    private static var ratingMessageDuration: Duration { .seconds(3) }

    private var isEditingRating: Bool { ratingEditor.isEditing }

    private var actionFocus: TVDetailActionFocus {
        TVDetailActionFocus(focusedAction: $focusedAction, entryAction: entryAction, namespace: focusNamespace)
    }

    private func selectRating(_ rating: TVDetailRating) {
        let current = RatingScore(server: rating.score)
        guard let write = ratingEditor.select(current: current) else {
            if ratingEditor.message != nil { announceRatingMessage(rating) }
            return
        }
        send(write, rating: rating)
    }

    private func holdRating(_ rating: TVDetailRating) {
        guard let write = ratingEditor.hold(current: RatingScore(server: rating.score)) else { return }
        send(write, rating: rating)
    }

    private func send(_ write: TVRatingEditor.Write, rating: TVDetailRating) {
        switch write {
        case .set(let score): rating.onChange(score)
        case .remove: rating.onChange(nil)
        }
        announceRatingMessage(rating)
    }

    private func announceRatingMessage(_ rating: TVDetailRating) {
        let hint: TVRatingEditor.Hint
        switch ratingEditor.message {
        case .saved: hint = .saved(isSeries: rating.isSeries)
        case .removed: hint = .removed
        case nil: return
        }
        let text = TVRatingHintLine.text(for: hint, locale: locale)
        AccessibilityNotification.Announcement(text).post()
    }

    private var seasonKey: String? {
        guard case .season(let key) = initialFocusScope else { return nil }
        return key
    }

    /// Play stands in for an action that cannot take focus: Start Over once
    /// the episode is no longer in progress, or a selector disabled while a
    /// newly focused episode's versions load. Watchlist, always enabled,
    /// stands in for Play while Series episodes are still loading, and while
    /// Play is hidden or disabled (the Series hero's air date or Requested
    /// for a gap card).
    private var entryAction: TVDetailAction {
        var action = lastFocusedAction
        if action == .startOver, onStartOver == nil { action = .play }
        if action == .rating, rating == nil { action = .play }
        if disabledActions.contains(action) { action = .play }
        if action == .play, playTitle == nil || !showsPlayButton || isPlayDisabled { return .watchlist }
        return action
    }

    private func resetInitialPlayFocus() {
        guard allowsInitialPlayFocus, !didResetInitialPlayFocus else { return }
        if case .season = initialFocusScope {
            guard let seasonKey else { return }
            if initialFocusSeasonKey == nil {
                initialFocusSeasonKey = seasonKey
            }
            guard initialFocusSeasonKey == seasonKey else { return }
        }
        didResetInitialPlayFocus = true

        let focusBinding = $focusedAction
        initialPlayFocusTask = Task { @MainActor in
            for attempt in 0..<3 {
                if Task.isCancelled { return }
                if focusBinding.wrappedValue == .play { return }

                if attempt > 0 {
                    if !tracksInitialFocusNavigation, let focusedNow = focusBinding.wrappedValue,
                       focusedNow != .play {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled { return }
                    if focusBinding.wrappedValue == .play { return }
                    if !tracksInitialFocusNavigation, let focusedNow = focusBinding.wrappedValue,
                       focusedNow != .play {
                        return
                    }
                }
                resetFocus(in: focusNamespace)
                await Task.yield()
                if attempt > 0, !tracksInitialFocusNavigation,
                   let focusedNow = focusBinding.wrappedValue,
                   focusedNow != .play {
                    return
                }
                focusBinding.wrappedValue = .play
            }
        }
    }

    private func cancelInitialPlayFocusRetry() {
        initialPlayFocusTask?.cancel()
        initialPlayFocusTask = nil
    }
}

// MARK: - Pill ButtonStyle

/// Shared ButtonStyle for the hero's pill controls. Owns all focus
/// appearance via `@Environment(\.isFocused)` — critical on tvOS, where
/// using `.buttonStyle(.plain)` with an external `@FocusState` still
/// lets the system paint its default white focus halo around the
/// button's bounds. A custom `ButtonStyle` fully suppresses that.
struct TVPillButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary }
    enum FocusTreatment { case hero, compact }

    let kind: Kind
    let focusTreatment: FocusTreatment
    let stabilizesFocusMotion: Bool
    let fixedWidth: CGFloat?
    /// Drawn focused without holding focus: the player's press capture owns
    /// the remote and sends Select here.
    let isSelectTarget: Bool
    let progress: Double?

    init(
        kind: Kind,
        focusTreatment: FocusTreatment = .hero,
        stabilizesFocusMotion: Bool = false,
        fixedWidth: CGFloat? = nil,
        isSelectTarget: Bool = false,
        progress: Double? = nil
    ) {
        self.kind = kind
        self.focusTreatment = focusTreatment
        self.stabilizesFocusMotion = stabilizesFocusMotion
        self.fixedWidth = fixedWidth
        self.isSelectTarget = isSelectTarget
        self.progress = progress
    }

    func makeBody(configuration: Configuration) -> some View {
        TVPillButtonBody(
            configuration: configuration,
            kind: kind,
            focusTreatment: focusTreatment,
            stabilizesFocusMotion: stabilizesFocusMotion,
            fixedWidth: fixedWidth,
            isSelectTarget: isSelectTarget,
            progress: progress
        )
    }
}

private struct TVPillButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: TVPillButtonStyle.Kind
    let focusTreatment: TVPillButtonStyle.FocusTreatment
    let stabilizesFocusMotion: Bool
    let fixedWidth: CGFloat?
    let isSelectTarget: Bool
    let progress: Double?

    @Environment(\.isFocused) private var hasFocus

    private var isFocused: Bool { hasFocus || isSelectTarget }

    var body: some View {
        configuration.label
            .foregroundColor(foreground)
            .padding(.horizontal, horizontalPadding)
            .frame(width: fixedWidth, height: 76)
            .background {
                PlaybackButtonBackground(
                    progress: progress, base: background,
                    shade: isFocused ? .black.opacity(0.23) : .white.opacity(0.20)
                )
                .clipShape(Capsule())
            }
            .scaleEffect(scale)
            .shadow(
                color: .black.opacity(shadowOpacity),
                radius: shadowRadius,
                y: shadowY
            )
            .focusEffectDisabled()
            .animation(.easeInOut(duration: 0.18), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var foreground: Color { isFocused ? .black : .white }

    private var horizontalPadding: CGFloat {
        switch kind {
        case .primary:
            if stabilizesFocusMotion { return 22 }
            return isFocused ? 70 : 20
        case .secondary:
            return stabilizesFocusMotion ? 20 : 40
        }
    }

    private var background: Color {
        switch kind {
        case .primary:
            return isFocused ? .white : Color.white.opacity(0.10)
        case .secondary:
            return isFocused ? .white : Color.black.opacity(0.52)
        }
    }

    private var scale: CGFloat {
        let base: CGFloat = isFocused && !stabilizesFocusMotion ? focusedScale : 1.0
        return configuration.isPressed ? base * 0.98 : base
    }

    private var focusedScale: CGFloat {
        if focusTreatment == .compact { return 1.025 }
        return kind == .primary ? 1.085 : 1.06
    }

    private var shadowOpacity: Double {
        if focusTreatment == .compact {
            return isFocused ? 0.24 : 0.14
        }
        switch kind {
        case .primary: return isFocused ? 0.42 : 0.20
        case .secondary: return isFocused ? 0.36 : 0.18
        }
    }

    private var shadowRadius: CGFloat {
        if focusTreatment == .compact {
            return isFocused ? 10 : 4
        }
        switch kind {
        case .primary: return isFocused ? 24 : 6
        case .secondary: return isFocused ? 20 : 4
        }
    }

    private var shadowY: CGFloat {
        if focusTreatment == .compact {
            return isFocused ? 4 : 2
        }
        return isFocused ? 10 : 2
    }

}

#endif
