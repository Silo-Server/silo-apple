import SwiftUI

extension View {
    /// First-run screens draw over the shared backdrop, so the navigation
    /// container must not paint its own background or bar. Passing
    /// `showsNavigationBar: true` on iOS keeps the native transparent bar
    /// active so Back and action items automatically sit in iPhone Duo's
    /// vertical sidebar (Folded Duo and Open Duo landscape) and in the top bar
    /// on regular iPhone, Open Duo portrait, and iPad.
    func marqueeTransparentNavigation(showsNavigationBar: Bool = false) -> some View {
        #if os(iOS)
        self
            .containerBackground(.clear, for: .navigation)
            .toolbar(showsNavigationBar ? .visible : .hidden, for: .navigationBar)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    #if os(iOS)
    /// Keeps `inset` free for the keyboard at the bottom, and never asks for
    /// more height than there is. The keyboard can take more than half of it,
    /// as on an iPad on its side or a half-open iPhone Duo. A page that grew
    /// to fit would change both heights the keyboard is measured from, and so
    /// the inset again, without end.
    func marqueeKeyboardRoom(_ inset: CGFloat) -> some View {
        padding(.bottom, inset)
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    /// Shifts a centered column inside the safe area back onto the physical
    /// display's horizontal center when an asymmetric vertical bar / status
    /// column inset (Open iPhone Duo landscape) would otherwise push it off to
    /// one side. Compact widths (regular iPhone and Folded Duo) stay centered
    /// within the safe area so content never encroaches on the status column.
    func marqueeDisplayCentered(
        maxContentWidth: CGFloat,
        horizontalPadding: CGFloat = 24
    ) -> some View {
        modifier(MarqueeDisplayCenteredModifier(
            maxContentWidth: maxContentWidth,
            horizontalPadding: horizontalPadding
        ))
    }
    #endif
}

#if os(iOS)
/// Pure geometry rules for centering first-run / onboarding screens on the
/// physical display across regular iPhone, iPad, and every iPhone Duo pose.
enum MarqueeDisplayCentering {
    /// Horizontal shift (in logical leading-to-trailing safe-area coordinates)
    /// that centers a column of `maxContentWidth` (+ `horizontalPadding` each
    /// side) on the physical display while keeping it clear of asymmetric safe
    /// areas (such as iPhone Duo's vertical sidebar).
    static func horizontalShift(
        safeWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        maxContentWidth: CGFloat,
        horizontalPadding: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?
    ) -> CGFloat {
        guard horizontalSizeClass == .regular, safeWidth > 0 else { return 0 }
        let idealShift = (trailingInset - leadingInset) / 2
        guard abs(idealShift) >= 0.5 else { return 0 }
        let outerWidth = min(safeWidth, maxContentWidth + horizontalPadding * 2)
        let slack = max(0, (safeWidth - outerWidth) / 2)
        return min(max(idealShift, -slack), slack)
    }

    /// Regular-width displays (Open iPhone Duo and iPad) center `MarqueeStage`
    /// vertically when no keyboard is up so forms sit in the middle of the
    /// screen rather than hugging the bottom edge. Compact phones keep bottom
    /// anchoring for one-handed thumb reach.
    static func centersVertically(
        horizontalSizeClass: UserInterfaceSizeClass?,
        keyboardInset: CGFloat
    ) -> Bool {
        horizontalSizeClass == .regular && keyboardInset < 1
    }

    /// Top inset for custom floating top chrome (such as a brand wordmark) on
    /// Duo poses where the status bar moves to the side (`topSafeArea == 0`),
    /// keeping it clear of the display corner radius.
    static func floatingTopPadding(topSafeArea: CGFloat) -> CGFloat {
        topSafeArea < 1 ? 18 : 6
    }

    /// Scroll anchor for `MarqueeStage`: bottom while the keyboard is up so
    /// the active field and primary action stay in view, top otherwise so tall
    /// forms never clip their headline off-screen (short forms still sit at
    /// the bottom or vertical center via their surrounding spacers).
    static func scrollAnchor(keyboardInset: CGFloat) -> UnitPoint {
        keyboardInset > 0 ? .bottom : .top
    }
}

/// Tracks the keyboard overlap between a full-height view (`.ignoresSafeArea(.keyboard)`)
/// and a keyboard-avoiding sibling without spiking or latching stale heights when
/// rotation or a Duo fold/unfold updates the two geometry observers in separate passes.
struct MarqueeKeyboardTracking: Equatable {
    var fullSize: CGSize = .zero
    var roomSize: CGSize = .zero
    var syncedFullSize: CGSize = .zero
    var inset: CGFloat = 0

    enum Action: Equatable {
        case none
        case setInset(CGFloat, animated: Bool)
        case scheduleCollapse
        case cancelCollapse
    }

    mutating func update(fullSize: CGSize? = nil, roomSize: CGSize? = nil) -> Action {
        if let fullSize { self.fullSize = fullSize }
        if let roomSize { self.roomSize = roomSize }

        guard self.fullSize.width > 0, self.fullSize.height > 0,
              self.roomSize.width > 0, self.roomSize.height > 0 else {
            return .none
        }

        // During rotation or a fold/unfold, the two siblings report new bounds
        // in separate updates. Wait until both widths match so a portrait
        // fullHeight is never subtracted from a landscape roomHeight.
        guard abs(self.fullSize.width - self.roomSize.width) < 1 else {
            return .none
        }

        let overlap = max(0, (self.fullSize.height - self.roomSize.height).rounded())
        let containerResized = syncedFullSize != .zero
            && (abs(self.fullSize.width - syncedFullSize.width) >= 1
                || abs(self.fullSize.height - syncedFullSize.height) >= 1)
        syncedFullSize = self.fullSize

        if containerResized {
            guard abs(overlap - inset) >= 1 else { return .cancelCollapse }
            inset = overlap
            return .setInset(overlap, animated: false)
        }

        if overlap > inset {
            inset = overlap
            return .setInset(overlap, animated: true)
        } else if overlap == 0, inset > 0 {
            return .scheduleCollapse
        } else if overlap > 0 {
            return .cancelCollapse
        }
        return .none
    }

    mutating func commitCollapse() {
        inset = 0
    }
}

private struct MarqueeDisplayCenteredModifier: ViewModifier {
    let maxContentWidth: CGFloat
    let horizontalPadding: CGFloat

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var horizontalShift: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity)
            .padding(.leading, max(0, horizontalShift * 2))
            .padding(.trailing, max(0, -horizontalShift * 2))
            .onGeometryChange(for: CGFloat.self) { proxy in
                MarqueeDisplayCentering.horizontalShift(
                    safeWidth: proxy.size.width,
                    leadingInset: proxy.safeAreaInsets.leading,
                    trailingInset: proxy.safeAreaInsets.trailing,
                    maxContentWidth: maxContentWidth,
                    horizontalPadding: horizontalPadding,
                    horizontalSizeClass: horizontalSizeClass
                )
            } action: { shift in
                if abs(shift - horizontalShift) >= 0.5 {
                    horizontalShift = shift
                }
            }
    }
}
#endif

#if !os(tvOS)

// MARK: - Stage (iPhone, iPad, Mac)

/// A first-run screen: transparent over the shared backdrop, a scrim for
/// legibility, and content anchored to the bottom on compact phones or centered
/// on the physical display on wide regular screens (Open iPhone Duo and iPad).
/// The column scrolls, so large text sizes push the title up instead of
/// clipping controls.
struct MarqueeStage<TopBar: View, Content: View>: View {
    var scrim: MarqueeScrimStyle = .bottom
    var frostStart: CGFloat? = 0.42
    var maxWidth: CGFloat = 440
    /// Screens without text fields keep their layout while another screen's
    /// keyboard slides away.
    var avoidsKeyboard: Bool = true
    /// What the back button does. When set, swiping right anywhere on the
    /// page does the same on iPhone and iPad.
    var onBack: (() -> Void)?
    @ViewBuilder var topBar: () -> TopBar
    @ViewBuilder var content: () -> Content

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// Room kept for the keyboard. It only grows while the keyboard is up and
    /// shrinks once the keyboard has stayed away briefly; see `keyboardChanged`.
    @State private var keyboardInset: CGFloat = 0
    @State private var keyboardTracking = MarqueeKeyboardTracking()
    @State private var topSafeArea: CGFloat = 0
    @State private var hasHorizontalFold = false
    @State private var collapse: Task<Void, Never>?

    private var centersVertically: Bool {
        !hasHorizontalFold
            && MarqueeDisplayCentering.centersVertically(
                horizontalSizeClass: horizontalSizeClass,
                keyboardInset: keyboardInset
            )
    }

    private var effectiveScrim: MarqueeScrimStyle {
        if centersVertically, scrim == .bottom { return .bottomDeep }
        return scrim
    }

    private var effectiveFrostStart: CGFloat? {
        guard centersVertically else { return frostStart }
        return frostStart.map { min($0, 0.24) }
    }
    #endif

    private var hasCustomTopBar: Bool {
        TopBar.self != EmptyView.self
    }

    var body: some View {
        stage
            #if os(iOS)
            .background { MarqueeScrim(style: effectiveScrim, frostStart: effectiveFrostStart) }
            #else
            .background { MarqueeScrim(style: scrim, frostStart: frostStart) }
            #endif
            .preferredColorScheme(.dark)
    }

    #if os(iOS)
    // The column ignores the keyboard and keeps its own room for it
    // (`keyboardChanged`) instead of following the system's avoidance frame
    // by frame. An empty sibling still avoids the keyboard; the difference in
    // height is how far the keyboard overlaps.
    private var stage: some View {
        ZStack {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: {
                    keyboardChanged(roomSize: $0)
                }
            column
                .marqueeKeyboardRoom(keyboardInset)
                .onGeometryChange(for: CGSize.self) { $0.size } action: {
                    keyboardChanged(fullSize: $0)
                }
                .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { top in
                    if abs(top - topSafeArea) >= 0.5 { topSafeArea = top }
                }
                .onGeometryChange(for: Bool.self) { proxy in
                    #if canImport(SwiftUICore, _version: 8.0.85)
                    if #available(iOS 27.1, *) {
                        return proxy.reservedRegions(kind: .division).contains { region in
                            region.isActive && region.frame.width > region.frame.height
                        }
                    }
                    #endif
                    return false
                } action: { hasHorizontalFold = $0 }
                .ignoresSafeArea(.keyboard)
                // Only the column slides; the scrim stays put over the backdrop.
                .marqueeSwipeBack(onBack)
        }
    }
    #else
    private var stage: some View { column }
    #endif

    // The top bar sits above the scroll area rather than floating over it, so
    // a tall column (keyboard up, large text) scrolls out of view instead of
    // sliding under the wordmark or back button.
    private var column: some View {
        VStack(spacing: 0) {
            if hasCustomTopBar {
                topBar()
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    #if os(iOS)
                    .padding(.top, MarqueeDisplayCentering.floatingTopPadding(topSafeArea: topSafeArea))
                    #else
                    .padding(.top, 6)
                    #endif
                    .padding(.bottom, 8)
            }

            GeometryReader { geo in
                #if os(iOS)
                let centered = centersVertically
                let scrollAnchor = MarqueeDisplayCentering.scrollAnchor(keyboardInset: keyboardInset)
                let topPadding: CGFloat = centered
                    ? 24
                    : MarqueeDisplayCentering.floatingTopPadding(topSafeArea: topSafeArea)
                #else
                let centered = false
                let scrollAnchor: UnitPoint = .bottom
                let topPadding: CGFloat = 0
                #endif
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer(minLength: 0)
                        content()
                        if centered {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(maxWidth: maxWidth)
                    .padding(.horizontal, 24)
                    .padding(.top, topPadding)
                    .padding(.bottom, centered ? 24 : 20)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geo.size.height, alignment: centered ? .center : .bottom)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(scrollAnchor)
                // Keep the bottom (the primary action) in view while the
                // keyboard is up; otherwise start at the top so tall forms
                // never clip their headline while short forms stay positioned
                // by their spacers above (and below when centered).
                .defaultScrollAnchor(scrollAnchor, for: .sizeChanges)
                .scrollIndicators(.hidden)
                #if os(iOS)
                .marqueeDisplayCentered(maxContentWidth: maxWidth, horizontalPadding: 24)
                #endif
            }
        }
    }

    #if os(iOS)
    /// Moving focus between a text field and a secure field changes the
    /// keyboard: the secure keyboard drops the dictation row, and a
    /// third-party keyboard is swapped for the system one (iOS never allows
    /// them in password fields), sometimes passing through no keyboard at
    /// all. Following each change drops the form and jumps it back. So the
    /// room only grows while the keyboard is up, and shrinks once the
    /// keyboard has stayed away briefly.
    private func keyboardChanged(fullSize: CGSize? = nil, roomSize: CGSize? = nil) {
        guard avoidsKeyboard else { return }
        switch keyboardTracking.update(fullSize: fullSize, roomSize: roomSize) {
        case .none:
            break
        case .setInset(let overlap, let animated):
            collapse?.cancel()
            collapse = nil
            if animated {
                withAnimation(.easeOut(duration: 0.25)) { keyboardInset = overlap }
            } else {
                keyboardInset = overlap
            }
        case .scheduleCollapse:
            guard collapse == nil else { return }
            collapse = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                keyboardTracking.commitCollapse()
                withAnimation(.easeOut(duration: 0.25)) { keyboardInset = 0 }
                collapse = nil
            }
        case .cancelCollapse:
            collapse?.cancel()
            collapse = nil
        }
    }
    #endif
}

#if os(iOS)
// MARK: - Swipe back

extension View {
    /// Swipe right (left in a right-to-left language) from anywhere on the
    /// page to go back, alongside the back
    /// button. The page follows the finger and either slides away or springs
    /// back. A horizontal drag is needed to start, so vertical scrolling,
    /// taps and text editing are unaffected. VoiceOver's escape gesture
    /// (two-finger Z) does the same. Nil turns the gesture off; the modifier
    /// stays installed so toggling it keeps the page's identity (fields keep
    /// their focus and state).
    func marqueeSwipeBack(_ action: (() -> Void)?) -> some View {
        modifier(MarqueeSwipeBack(action: action))
    }
}

private struct MarqueeSwipeBack: ViewModifier {
    let action: (() -> Void)?

    @State private var offset: CGFloat = 0
    @State private var width: CGFloat = 1
    @State private var pastThreshold = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The pan reports physical points while `.offset(x:)` mirrors, so in
    /// RTL the swipe is leftward and its values flip.
    @Environment(\.layoutDirection) private var layoutDirection

    private var backSign: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    func body(content: Content) -> some View {
        content
            .offset(x: reduceMotion ? 0 : offset)
            .opacity(fade)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max($0, 1) }
            // Gaps between controls count too, not only drawn content.
            .contentShape(.rect)
            .gesture(BackSwipeRecognizer(
                isEnabled: action != nil,
                backSign: backSign,
                changed: { changed($0 * backSign) },
                ended: { ended(translation: $0 * backSign, velocity: $1 * backSign, cancelled: $2) }
            ))
            .sensoryFeedback(.impact(weight: .light), trigger: pastThreshold) { _, isPast in isPast }
            .accessibilityAction(.escape) { action?() }
    }

    private var progress: CGFloat { min(max(offset / width, 0), 1) }
    private var fade: Double { 1 - 0.6 * Double(progress) }
    private var threshold: CGFloat { width * 0.3 }

    private func changed(_ translation: CGFloat) {
        offset = max(0, translation)
        pastThreshold = offset > threshold
    }

    /// A short flick counts as well as a long drag; flicking back left
    /// cancels either.
    private func ended(translation: CGFloat, velocity: CGFloat, cancelled: Bool) {
        pastThreshold = false
        let commits = !cancelled && velocity > -150 && (translation > threshold || velocity > 700)
        guard commits, let action else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) { offset = 0 }
            return
        }
        // The page slides off while the previous one fades in behind it.
        withAnimation(.easeOut(duration: 0.22)) { offset = width }
        action()
        // Normally the page is gone by now; if it stays, bring it back.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) { offset = 0 }
        }
    }
}

/// A one-finger pan that only begins when the finger moves mostly toward
/// back (rightward; leftward when `backSign` is -1). It recognizes alongside
/// scroll views so a slightly diagonal swipe still works on pages that scroll.
private struct BackSwipeRecognizer: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let backSign: CGFloat
    let changed: (CGFloat) -> Void
    let ended: (_ translation: CGFloat, _ velocity: CGFloat, _ cancelled: Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.isEnabled = isEnabled
        context.coordinator.backSign = backSign
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
        context.coordinator.backSign = backSign
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translation = recognizer.translation(in: recognizer.view).x
        let velocity = recognizer.velocity(in: recognizer.view).x
        switch recognizer.state {
        case .began, .changed: changed(translation)
        case .ended: ended(translation, velocity, false)
        case .cancelled, .failed: ended(translation, velocity, true)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var backSign: CGFloat = 1

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            let back = velocity.x * backSign
            return back > 0 && back > abs(velocity.y) * 1.5
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            other.view is UIScrollView
        }
    }
}
#endif

extension MarqueeStage where TopBar == EmptyView {
    init(
        scrim: MarqueeScrimStyle = .bottom,
        frostStart: CGFloat? = 0.42,
        maxWidth: CGFloat = 440,
        avoidsKeyboard: Bool = true,
        onBack: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.scrim = scrim
        self.frostStart = frostStart
        self.maxWidth = maxWidth
        self.avoidsKeyboard = avoidsKeyboard
        self.onBack = onBack
        self.topBar = { EmptyView() }
        self.content = content
    }
}

/// Back button on the left, an accessory (server chip) on the right.
struct MarqueeTopBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack {
            leading()
            Spacer(minLength: 12)
            trailing()
        }
        .frame(minHeight: 44)
    }
}

#else

// MARK: - TV layout

/// Apple TV first-run screen: backdrop full-bleed under a leading scrim, copy on
/// the left at 88 pt, and the action card on the right in glass. Each side is
/// its own focus section.
struct MarqueeTVScreen<Copy: View, Card: View, Accessory: View>: View {
    var scrim: MarqueeScrimStyle = .leading
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var copy: () -> Copy
    @ViewBuilder var card: () -> Card

    var body: some View {
        ZStack {
            MarqueeScrim(style: scrim)
            VStack(spacing: 0) {
                HStack {
                    SiloWordmarkView(width: 150)
                    Spacer(minLength: 0)
                    accessory()
                }
                .frame(height: 64)

                HStack(alignment: .center, spacing: 80) {
                    VStack(alignment: .leading, spacing: 0) {
                        copy()
                    }
                    .frame(width: 900, alignment: .leading)
                    .focusSection()

                    Spacer(minLength: 0)

                    card()
                        .focusSection()
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 90)
            .padding(.vertical, 60)
        }
        .ignoresSafeArea()
    }
}

extension MarqueeTVScreen where Accessory == EmptyView {
    init(
        scrim: MarqueeScrimStyle = .leading,
        @ViewBuilder copy: @escaping () -> Copy,
        @ViewBuilder card: @escaping () -> Card
    ) {
        self.scrim = scrim
        self.accessory = { EmptyView() }
        self.copy = copy
        self.card = card
    }
}

/// The right-hand glass card on TV screens.
struct MarqueeTVCard<Content: View>: View {
    var width: CGFloat = 640
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) { content() }
            .multilineTextAlignment(.center)
            .padding(52)
            .frame(width: width)
            .background {
                RoundedRectangle(cornerRadius: 40, style: .continuous)
                    .fill(Color(white: 0.12).opacity(0.72))
                    .overlay(
                        RoundedRectangle(cornerRadius: 40, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .siloGlass(in: RoundedRectangle(cornerRadius: 40, style: .continuous))
            }
            .shadow(color: .black.opacity(0.55), radius: 40, y: 24)
    }
}

/// Small status capsule ("Looking for a phone or tablet…").
struct MarqueeTVStatusChip: View {
    let text: String
    var showsSpinner: Bool = false
    var systemImage: String?

    var body: some View {
        HStack(spacing: 14) {
            if showsSpinner {
                ProgressView().scaleEffect(0.8)
            } else if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
        }
        .font(.system(size: 22, weight: .medium))
        .foregroundStyle(Color.siloOnSurface.opacity(0.62))
        .padding(.horizontal, 22)
        .frame(height: 52)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.08))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        )
    }
}

#endif
