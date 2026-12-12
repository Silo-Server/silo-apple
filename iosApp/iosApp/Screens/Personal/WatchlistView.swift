import SwiftUI

struct WatchlistView: View {
    var showsNavigationTitle = true
    var usesTVTopMenu = false
    var focusRequest = 0
    var isTopMenuFocused = false
    var onTopMenuFocusRequest: (() -> Void)?
    var dockPage: PersonalListDockPage?

    var body: some View {
        SavedListView(
            kind: .watchlist,
            showsNavigationTitle: showsNavigationTitle,
            usesTVTopMenu: usesTVTopMenu,
            focusRequest: focusRequest,
            isTopMenuFocused: isTopMenuFocused,
            onTopMenuFocusRequest: onTopMenuFocusRequest,
            dockPage: dockPage
        )
    }
}
