#if os(tvOS)
import SwiftUI
import UIKit

/// Shows a `TVActionPopoverMenu` beside the focused control, in a view
/// controller of its own.
///
/// The separate controller is what keeps focus steady. While it is up the
/// focus engine only looks inside it, so the page underneath stays enabled
/// and is not rebuilt. When it goes, the engine puts focus back on the exact
/// control that opened the menu, one frame later. Nothing here writes focus.
///
/// Drawing the menu over a disabled page needs a repair after every close:
/// the menu's rows go first, the page is enabled an update later, and
/// whatever the engine picks in between shows as a jump. The system's
/// `.contextMenu` restores the right control, but only after a dismiss
/// animation of about a second with nothing focused.
///
/// A long press opens the menu while Select is still down. Moving focus then
/// loses track of the press: its release can reach the card behind the menu
/// as a click, or never arrive, and the next press does nothing. So the menu
/// is only drawn at first, over the window, and takes focus on the release.
@MainActor
final class TVActionMenuPresenter: NSObject, UIGestureRecognizerDelegate {
    static let shared = TVActionMenuPresenter()

    /// The open menu's content. `items` can change while it is up, such as
    /// when collections finish loading.
    @Observable
    @MainActor
    final class Menu {
        let id: UUID
        /// The opening control's frame in the window.
        let anchor: CGRect
        fileprivate(set) var items: [TVActionPopoverItem]
        /// False while the menu is only drawn, waiting for Select's release.
        fileprivate(set) var hasFocus = false
        let onSelect: (TVActionPopoverItem) -> Void
        @ObservationIgnored fileprivate let onFocusReturned: () -> Void

        fileprivate init(
            id: UUID,
            anchor: CGRect,
            items: [TVActionPopoverItem],
            onSelect: @escaping (TVActionPopoverItem) -> Void,
            onFocusReturned: @escaping () -> Void
        ) {
            self.id = id
            self.anchor = anchor
            self.items = items
            self.onSelect = onSelect
            self.onFocusReturned = onFocusReturned
        }
    }

    private var menu: Menu?
    private var controller: UIViewController?
    private var focusReturnObserver: NSObjectProtocol?
    private var isSelectHeld = false
    private weak var watchedWindow: UIWindow?
    /// True from the moment a menu closes until focus is back on the control
    /// that opened it, so a row can tell that landing from a new arrival.
    private(set) var isReturningFocus = false
    /// True while a menu has focus for the control that opened it.
    var holdsFocus: Bool { menu != nil || isReturningFocus }

    /// Opens a menu beside the focused control. Returns false, and calls
    /// nothing, when one is already open or the window can't present.
    ///
    /// `onFocusReturned` runs once focus is back on the page. Until then the
    /// opening control should keep drawing itself focused, so its highlight
    /// never blinks.
    func present(
        id: UUID,
        items: [TVActionPopoverItem],
        locale: Locale,
        layoutDirection: LayoutDirection,
        onSelect: @escaping (TVActionPopoverItem) -> Void,
        onFocusReturned: @escaping () -> Void
    ) -> Bool {
        open(id: id, items: items, locale: locale, onSelect: onSelect, onFocusReturned: onFocusReturned) { menu in
            TVActionMenuScreen(
                menu: menu,
                layoutDirection: layoutDirection,
                onSelect: { [weak self] item in self?.close(id, then: { menu.onSelect(item) }) },
                onClose: { [weak self] in self?.close(id) }
            )
        }
    }

    /// Opens a panel of the caller's own in the same way. It takes focus only
    /// once `Menu.hasFocus` is true, and is closed with `close`.
    func presentPanel(
        id: UUID,
        locale: Locale,
        layoutDirection: LayoutDirection,
        onFocusReturned: @escaping () -> Void,
        @ViewBuilder panel: (Menu) -> some View
    ) -> Bool {
        open(id: id, items: [], locale: locale, onSelect: { _ in }, onFocusReturned: onFocusReturned) { menu in
            panel(menu).environment(\.layoutDirection, layoutDirection)
        }
    }

    private func open(
        id: UUID,
        items: [TVActionPopoverItem],
        locale: Locale,
        onSelect: @escaping (TVActionPopoverItem) -> Void,
        onFocusReturned: @escaping () -> Void,
        @ViewBuilder screen: (Menu) -> some View
    ) -> Bool {
        // The screen under an open menu can go away and take the menu along.
        if let controller, controller.viewIfLoaded?.window == nil {
            menu = nil
            self.controller = nil
        }
        guard menu == nil,
              let anchor = TVFocusSystemProbe.focusedItemFrame(),
              let presenting = TVFocusSystemProbe.topViewController(),
              let window = presenting.view.window,
              !presenting.isBeingPresented, !presenting.isBeingDismissed else { return false }

        let menu = Menu(
            id: id, anchor: anchor, items: items, onSelect: onSelect, onFocusReturned: onFocusReturned
        )
        let controller = TVOverlayHostingController(
            rootView: screen(menu).environment(\.locale, locale)
        )
        controller.onClosed = { [weak self, weak controller] in
            guard let self, let controller, self.controller === controller, menu.hasFocus else { return }
            self.menu = nil
            self.controller = nil
            menu.onFocusReturned()
        }
        self.menu = menu
        self.controller = controller
        if isSelectHeld {
            controller.view.frame = window.bounds
            controller.view.isUserInteractionEnabled = false
            window.addSubview(controller.view)
        } else {
            menu.hasFocus = true
            presenting.present(controller, animated: false)
        }
        return true
    }

    /// Follows Select on the key window, so a menu knows whether the press
    /// that opened it is still down. Called as cards appear: a recognizer
    /// added in the middle of a press never sees it end.
    func watchSelect() {
        guard let window = TVFocusSystemProbe.keyWindow, window !== watchedWindow else { return }
        watchedWindow = window
        let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(selectChanged))
        recognizer.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
        // Shorter than the menu's own hold, so it is always tracking by then.
        recognizer.minimumPressDuration = TVCardMenu.holdDuration / 2
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        window.addGestureRecognizer(recognizer)
    }

    @objc private func selectChanged(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            isSelectHeld = true
        case .ended, .cancelled, .failed:
            isSelectHeld = false
            giveFocusToDrawnMenu()
        default:
            break
        }
    }

    /// Only watches: the button under the press keeps working as usual.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

    private func giveFocusToDrawnMenu() {
        guard let menu, !menu.hasFocus, let controller else { return }
        guard let presenting = TVFocusSystemProbe.topViewController(),
              !presenting.isBeingPresented, !presenting.isBeingDismissed else {
            close(menu.id)
            return
        }
        controller.view.removeFromSuperview()
        controller.view.isUserInteractionEnabled = true
        menu.hasFocus = true
        presenting.present(controller, animated: false)
    }

    func update(_ id: UUID, items: [TVActionPopoverItem]) {
        guard let menu, menu.id == id, menu.items != items else { return }
        menu.items = items
    }

    /// `action` runs after the menu's controller is gone, so it is free to
    /// present or navigate.
    func close(_ id: UUID, then action: (() -> Void)? = nil) {
        guard let menu, menu.id == id, let controller else { return }
        self.menu = nil
        self.controller = nil
        guard menu.hasFocus else {
            // Focus never left the page.
            controller.view.removeFromSuperview()
            menu.onFocusReturned()
            return
        }
        isReturningFocus = true
        controller.dismiss(animated: false) { [self] in
            whenPageHasFocus {
                menu.onFocusReturned()
                self.isReturningFocus = false
            }
            action?()
        }
    }

    /// Waits for the engine's own update: it lands a frame after the
    /// dismissal, or later when the main thread is busy.
    private func whenPageHasFocus(_ action: @escaping () -> Void) {
        // SwiftUI hears of the update a little after the engine makes it.
        // Overlap the two, or the opening control dims for a frame between
        // its menu highlight and its focus highlight.
        let action = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: action) }
        if let focusReturnObserver { NotificationCenter.default.removeObserver(focusReturnObserver) }
        focusReturnObserver = nil
        if TVFocusSystemProbe.focusedItem() != nil {
            action()
            return
        }
        focusReturnObserver = NotificationCenter.default.addObserver(
            forName: UIFocusSystem.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let observer = self.focusReturnObserver,
                      TVFocusSystemProbe.focusedItem() != nil else { return }
                NotificationCenter.default.removeObserver(observer)
                self.focusReturnObserver = nil
                action()
            }
        }
    }
}

/// Places the menu beside its anchor, clear of the screen edges.
private struct TVActionMenuScreen: View {
    let menu: TVActionMenuPresenter.Menu
    let layoutDirection: LayoutDirection
    let onSelect: (TVActionPopoverItem) -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Zero until the first layout. The menu then sits level with its
    /// anchor, which is already right for a short one.
    @State private var panelHeight: CGFloat = 0
    @State private var isShown = false

    var body: some View {
        GeometryReader { geometry in
            let placement = TVActionMenuPlacement(
                anchor: menu.anchor, panelHeight: panelHeight, in: geometry.size
            )
            TVActionPopoverMenu(
                items: menu.items,
                maxHeight: placement.maxHeight,
                hasFocus: menu.hasFocus,
                onSelect: onSelect,
                onClose: onClose
            )
            .environment(\.layoutDirection, layoutDirection)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
            .scaleEffect(isShown || reduceMotion ? 1 : 0.96, anchor: placement.opensLeft ? .topTrailing : .topLeading)
            // Never fully clear: the engine must be able to focus the first
            // row as soon as the controller is up.
            .opacity(isShown ? 1 : 0.02)
            // Layout padding, never `.offset`: tvOS resolves focus from
            // layout frames.
            .padding(.leading, placement.x)
            .padding(.top, placement.y)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .ignoresSafeArea()
        // The anchor is a window frame, so place from the left in every
        // language; the menu itself still reads right to left.
        .environment(\.layoutDirection, .leftToRight)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeOpenDuration)) {
                isShown = true
            }
        }
    }
}

struct TVActionMenuPlacement: Equatable {
    let x: CGFloat
    let y: CGFloat
    let maxHeight: CGFloat
    let opensLeft: Bool

    static let anchorGap: CGFloat = 16
    static let screenInset: CGFloat = 48

    /// Beside the control on its right, or its left near the right edge.
    /// Level with the control's top, moved up only as far as the menu needs
    /// to clear the bottom of the screen.
    init(anchor: CGRect, panelHeight: CGFloat, in size: CGSize) {
        let width = TVActionPopoverMenu.width
        let right = anchor.maxX + Self.anchorGap
        let left = anchor.minX - Self.anchorGap - width
        if right + width <= size.width - Self.screenInset {
            x = right
            opensLeft = false
        } else if left >= Self.screenInset {
            x = left
            opensLeft = true
        } else {
            x = max(Self.screenInset, size.width - Self.screenInset - width)
            opensLeft = false
        }

        maxHeight = max(0, size.height - Self.screenInset * 2)
        let bottomLimit = size.height - Self.screenInset - min(panelHeight, maxHeight)
        y = max(Self.screenInset, min(anchor.minY, bottomLimit))
    }
}

// MARK: - Long-press menu

/// One row of a card's long-press menu.
struct TVCardMenuAction {
    let title: String
    let systemImage: String
    var isSelected = false
    var isDestructive = false
    let action: () -> Void
}

extension EnvironmentValues {
    /// True on a control whose long-press menu is open. Focus is in the menu
    /// then, so the control's button style keeps drawing it focused.
    @Entry var isTVMenuOpen = false
}

extension View {
    /// Holding Select on this button opens a menu beside it. Use this in
    /// place of `.contextMenu`, which leaves the screen with nothing focused
    /// for about a second after every choice.
    ///
    /// `actions` is read when the menu opens. With none, holding does nothing.
    /// Keep the modifier attached either way: adding or removing it gives the
    /// focused button a new identity, which drops its focus.
    ///
    /// The button and its style read `isTVMenuOpen`. Pass `isOpen` when the
    /// card also draws focus outside them, such as in its caption.
    func tvCardMenu(
        isOpen: Binding<Bool>? = nil,
        _ actions: @escaping () -> [TVCardMenuAction]
    ) -> some View {
        modifier(TVCardMenuModifier(onOpenChange: { isOpen?.wrappedValue = $0 }) { id, locale, layoutDirection, onFocusReturned in
            let actions = actions()
            return !actions.isEmpty && TVCardMenu.present(
                actions, id: id, locale: locale, layoutDirection: layoutDirection, onFocusReturned: onFocusReturned
            )
        })
    }

    /// Holding Select on this button opens a panel over the screen, under the
    /// rules of `tvCardMenu`. The panel gets the menu, whose `hasFocus` says
    /// when it can take focus, and a way to close itself and then do something.
    func tvCardPanel(
        onOpenChange: @escaping (Bool) -> Void,
        @ViewBuilder panel: @escaping (TVActionMenuPresenter.Menu, _ close: @escaping ((() -> Void)?) -> Void) -> some View
    ) -> some View {
        modifier(TVCardMenuModifier(onOpenChange: onOpenChange) { id, locale, layoutDirection, onFocusReturned in
            TVActionMenuPresenter.shared.presentPanel(
                id: id, locale: locale, layoutDirection: layoutDirection, onFocusReturned: onFocusReturned
            ) { menu in
                panel(menu) { action in TVActionMenuPresenter.shared.close(id, then: action) }
            }
        })
    }
}

/// The long-press menu of a card, whatever the card is made of.
@MainActor
enum TVCardMenu {
    static let holdDuration: TimeInterval = 0.5

    /// Opens beside the focused card. False when a menu is already open.
    static func present(
        _ actions: [TVCardMenuAction],
        id: UUID,
        locale: Locale,
        layoutDirection: LayoutDirection,
        onFocusReturned: @escaping () -> Void
    ) -> Bool {
        TVActionMenuPresenter.shared.present(
            id: id,
            items: actions.enumerated().map { index, action in
                TVActionPopoverItem(
                    id: String(index),
                    title: action.title,
                    systemImage: action.systemImage,
                    isSelected: action.isSelected,
                    isDestructive: action.isDestructive
                )
            },
            locale: locale,
            layoutDirection: layoutDirection,
            onSelect: { item in
                if let index = Int(item.id) { actions[index].action() }
            },
            onFocusReturned: onFocusReturned
        )
    }
}

private struct TVCardMenuModifier: ViewModifier {
    let onOpenChange: (Bool) -> Void
    /// Opens it, and says whether it did.
    let present: (UUID, Locale, LayoutDirection, _ onFocusReturned: @escaping () -> Void) -> Bool

    @State private var isOpen = false
    @State private var menuId = UUID()
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .environment(\.isTVMenuOpen, isOpen)
            // High priority, so letting go of Select after a hold doesn't
            // also click the button. `onLongPressGesture` never fires on a
            // tvOS button.
            .highPriorityGesture(LongPressGesture(minimumDuration: TVCardMenu.holdDuration).onEnded { _ in open() })
            .onAppear { TVActionMenuPresenter.shared.watchSelect() }
            .accessibilityAction(named: Text(.detailMoreOptions), open)
            .onDisappear {
                TVActionMenuPresenter.shared.close(menuId)
                setOpen(false)
            }
    }

    private func setOpen(_ isOpen: Bool) {
        guard self.isOpen != isOpen else { return }
        self.isOpen = isOpen
        onOpenChange(isOpen)
    }

    private func open() {
        let id = UUID()
        guard present(id, locale, layoutDirection, { setOpen(false) }) else { return }
        menuId = id
        setOpen(true)
    }
}
#endif
