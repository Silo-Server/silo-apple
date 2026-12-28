/// Tracks a single entry request across delayed scroll and layout callbacks.
/// Returning to the menu cancels the request; only a new selection can rearm it.
struct TVMenuEntryFocusState {
    private var lastRequest = 0
    private(set) var pendingRequest: Int?

    mutating func receive(_ request: Int, menuOwnsFocus: Bool) -> Bool {
        guard request > 0, request != lastRequest else { return false }
        lastRequest = request
        pendingRequest = menuOwnsFocus ? nil : request
        return pendingRequest != nil
    }

    mutating func cancel() {
        pendingRequest = nil
    }

    mutating func consume(_ request: Int) -> Bool {
        guard pendingRequest == request else { return false }
        pendingRequest = nil
        return true
    }
}

#if os(tvOS)
import SwiftUI

/// A row to hold in place, or nil for the top of the page. Each one is a new
/// request, also for the same row.
struct TVHeldRow: Equatable {
    let id: String?
    private let request = UUID()
}

/// Reveal a page's entry controls before forwarding a top-menu focus request.
/// Keep the same scroll view and content state when the user reselects a page.
struct TVMenuEntryScroll: ViewModifier {
    let request: Int
    let isTopMenuFocused: Bool
    /// The page can hold a row in place. The scroll view then keeps the row it
    /// shows at the top there while the heights of new rows are still estimates.
    /// tvOS 26 otherwise lands beside a held row, or unloads it with its focus.
    /// The rows must be its scroll targets, with a `String` for their `id`.
    let holdsRows: Bool
    /// Kept at the top when rows came or went above it.
    let heldRow: TVHeldRow?
    let onReady: (Int) -> Void

    @State private var position: ScrollPosition
    @State private var focusState = TVMenuEntryFocusState()
    @State private var isAtTop = false

    init(
        request: Int, isTopMenuFocused: Bool, holdsRows: Bool = false, heldRow: TVHeldRow? = nil,
        onReady: @escaping (Int) -> Void
    ) {
        self.request = request
        self.isTopMenuFocused = isTopMenuFocused
        self.holdsRows = holdsRows
        self.heldRow = heldRow
        self.onReady = onReady
        _position = State(initialValue: holdsRows
            ? ScrollPosition(idType: String.self, edge: .top) : ScrollPosition(edge: .top))
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position, anchor: holdsRows ? .top : nil)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top <= 1
            } action: { _, atTop in
                isAtTop = atTop
                if atTop { forwardPendingRequest() }
            }
            .onChange(of: isTopMenuFocused) { _, menuOwnsFocus in
                if menuOwnsFocus { focusState.cancel() }
            }
            .onDisappear { focusState.cancel() }
            .onChange(of: request, initial: true) { _, request in
                guard focusState.receive(request, menuOwnsFocus: isTopMenuFocused) else { return }
                withoutAnimation { position.scrollTo(edge: .top) }
                // Already at the top produces no geometry change.
                if isAtTop { forwardPendingRequest() }
            }
            .onChange(of: heldRow) { _, row in
                guard let row else { return }
                withoutAnimation {
                    if let id = row.id { position.scrollTo(id: id, anchor: .top) } else { position.scrollTo(edge: .top) }
                }
            }
    }

    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    private func forwardPendingRequest() {
        guard let pending = focusState.pendingRequest else { return }
        // Wait for the layout that revealed the lazy entry row to commit.
        DispatchQueue.main.async {
            guard isAtTop, focusState.consume(pending) else { return }
            onReady(pending)
        }
    }
}
#endif
