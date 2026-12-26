import SwiftUI

extension EnvironmentValues {
    /// False for a page that its container keeps mounted but hides.
    @Entry var isPageShown = true
}

/// Runs an error page's own retry once when the server is back.
///
/// A page in a background tab or under a pushed one does so when it is on
/// screen again: `task` ends as the page leaves and starts over as it returns.
struct RetryAfterOutage: ViewModifier {
    let isWanted: Bool
    let retry: (() -> Void)?

    /// Its `count` goes up as the server comes back while a profile is in use.
    @Environment(RecoveryRefresh.self) private var recovery: RecoveryRefresh?
    @Environment(\.isPageShown) private var isShown
    /// The last recovery this page has dealt with. At first that is the one
    /// before its error. A retry that fails builds the page anew, so what has
    /// to outlast it is in `RecoveryRefresh`.
    @State private var handled: Int?
    @State private var place = PagePlace()

    func body(content: Content) -> some View {
        content
            .background(PagePlaceReader(place: place).accessibilityHidden(true))
            .task(id: isShown ? recovery?.count : nil) {
                guard let recovery else { return }
                let recoveries = recovery.count
                if handled == nil { handled = recovery.explainsNewError(onShownPage: isShown) ? recoveries - 1 : recoveries }
                guard isShown, isWanted, let retry, recoveries != handled else { return }
                // A sheet or the player can cover the page, and nothing tells
                // it when they close.
                while !place.isInFront || !ConnectionMonitor.shared.isServerReachable {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
                handled = recoveries
                recovery.notePageRetried()
                retry()
            }
    }
}

/// Where a page is, asked at the moment it matters.
@MainActor
final class PagePlace {
    #if os(macOS)
    fileprivate(set) weak var view: NSView?

    var isInFront: Bool {
        guard let window = view?.window else { return false }
        return window.occlusionState.contains(.visible) && window.attachedSheet == nil
    }
    #else
    fileprivate(set) weak var view: UIView?

    /// On screen, with nothing presented over it.
    var isInFront: Bool {
        guard let view, view.window?.windowScene?.activationState == .foregroundActive,
              let page = sequence(first: view as UIResponder, next: \.next)
                .first(where: { $0 is UIViewController }) as? UIViewController else { return false }
        return sequence(first: page, next: { $0.parent ?? $0.presentingViewController }).allSatisfy { container in
            var cover = container.presentedViewController
            // An active search field is presented over the page it belongs to.
            if let search = cover as? UISearchController { cover = search.presentedViewController }
            // The page can be in what is presented: a sheet, or on Apple TV
            // the search field's own controller.
            guard let cover, !cover.isBeingDismissed else { return true }
            return view.isDescendant(of: cover.view)
        }
    }
    #endif
}

#if os(macOS)
private struct PagePlaceReader: NSViewRepresentable {
    let place: PagePlace

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        place.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct PagePlaceReader: UIViewRepresentable {
    let place: PagePlace

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        place.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
