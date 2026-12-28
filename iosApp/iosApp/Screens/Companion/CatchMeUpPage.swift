#if os(iOS)
import SwiftUI

/// Catch Me Up on an iPhone or iPad title page: what its menus offer and the
/// sheet they open. The page keeps one of these.
@MainActor
@Observable
final class CatchMeUpPage {
    let offers = CatchMeUpOffers()
    fileprivate(set) var model: CatchMeUpModel?
    /// The page's Play for the title the sheet is about.
    @ObservationIgnored fileprivate var play: (() -> Void)?
    @ObservationIgnored fileprivate var playsOnDismiss = false
    /// The title the page would play now.
    @ObservationIgnored fileprivate var title: CatchMeUpOffers.Title?

    func open(_ subject: CatchMeUpSubject, play: @escaping () -> Void) {
        let model = CatchMeUpModel(subject: subject)
        self.play = play
        playsOnDismiss = false
        self.model = model
        // The menu was built before the page learned the file.
        model.playSettled(on: title)
        model.open()
    }
}

extension View {
    /// Presents the sheet, and reads whether More offers `title`.
    func catchMeUpSheet(_ page: CatchMeUpPage, title: CatchMeUpOffers.Title?) -> some View {
        modifier(CatchMeUpSheetModifier(page: page, title: title))
    }
}

private struct CatchMeUpSheetModifier: ViewModifier {
    let page: CatchMeUpPage
    let title: CatchMeUpOffers.Title?

    @Environment(AppRouter.self) private var router
    /// The detail card keeps its shape while the sheet is over it, as it does
    /// for Add to Collection.
    @State private var holdsRefit = false

    func body(content: Content) -> some View {
        content
            .catchMeUpOffers(page.offers, panel: page.model, title: title)
            .onChange(of: title, initial: true) { _, title in
                page.title = title
                page.model?.playSettled(on: title)
            }
            .onChange(of: page.model != nil) { _, isOpen in
                guard isOpen, !holdsRefit else { return }
                holdsRefit = true
                router.itemDetailDeferredRefitCount += 1
            }
            .onDisappear(perform: releaseRefit)
            .sheet(item: Binding(get: { page.model }, set: { page.model = $0 }), onDismiss: {
                releaseRefit()
                // The page's Play may raise its own prompt, which can't show
                // while the sheet is still up.
                if page.playsOnDismiss { page.play?() } else { router.refitItemDetail() }
                page.play = nil
                page.playsOnDismiss = false
            }) { model in
                PhoneCatchMeUpSheet(model: model) {
                    page.playsOnDismiss = true
                    page.model = nil
                }
            }
    }

    private func releaseRefit() {
        guard holdsRefit else { return }
        holdsRefit = false
        router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
    }
}

/// The Catch Me Up row of a menu.
struct CatchMeUpMenuButton: View {
    let action: () -> Void

    var body: some View {
        Button(.watchCompanionCatchMeUpAction, systemImage: "sparkles", action: action)
            .accessibilityIdentifier("detail.catch-me-up")
    }
}

extension EnvironmentValues {
    /// Set by a series page so its episode cards can offer Catch Me Up: the
    /// action for an episode, or nil when its menu has no such row.
    @Entry var catchMeUpEpisode: ((EpisodeListItem) -> (() -> Void)?)?
}
#endif
