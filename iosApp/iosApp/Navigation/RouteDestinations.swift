import SwiftUI

/// The page for a route pushed on a signed-in navigation stack.
///
/// Detail pages, catalogs, personal lists, requests, settings and account
/// pages look the same on every stack (the iPhone, iPad and Mac shell, the
/// Apple TV shell, and the iPhone title card), so they are built once here.
/// Routes whose page depends on the host (search, the player, offline and
/// tvOS-only pages) fall through to `hostDestination`, which also decides
/// what an unknown route shows.
struct RouteDestinationView<HostDestination: View>: View {
    let route: Route
    let hostDestination: () -> HostDestination

    init(_ route: Route, @ViewBuilder hostDestination: @escaping () -> HostDestination) {
        self.route = route
        self.hostDestination = hostDestination
    }

    var body: some View {
        switch route {
        case .itemDetail(let contentId, let tvSeed, let libraryId, let context):
            ItemDetailView(contentId: contentId, libraryId: libraryId, tvSeed: tvSeed, resumeContext: context)
        case .personDetail(let personId):
            PersonDetailView(personId: personId)
        case .sectionCatalog(let target):
            SectionCatalogView(target: target)
        case .boxSet(let id, let libraryId):
            BoxSetDetailView(id: id, libraryId: libraryId)
        case .libraryCollection(let libraryId, let collectionId, let title, let kind, let mediaScope):
            LibraryCollectionDetailView(
                libraryId: libraryId,
                collectionId: collectionId,
                title: title,
                kind: kind,
                mediaScope: mediaScope
            )
        case .collectionDetail(let id, let title):
            CollectionDetailView(collectionId: id, title: title)
        case .favorites:
            FavoritesView()
        case .watchlist:
            WatchlistView()
        case .history:
            HistoryView()
        case .collections:
            CollectionsView()
        case .requestDetail(let mediaType, let tmdbId):
            RequestDetailView(mediaType: mediaType, tmdbId: tmdbId)
        #if !os(tvOS)
        case .issues(let id):
            IssueDestination(id: id)
        #endif
        case .myRequests:
            MyRequestsView()
        case .settings:
            // Apple TV's `SettingsView` is `TVSettingsView`.
            SettingsView()
        case .serverList:
            ServerListView()
        case .accounts:
            #if os(tvOS)
            TVAccountsSettingsView()
            #else
            AccountsSettingsView()
            #endif
        #if os(tvOS)
        case .notInterested:
            TVNotInterestedView()
        #endif
        case .changeAccount:
            #if os(tvOS)
            TVChangeAccountView()
            #else
            ChangeAccountView()
            #endif
        #if os(iOS) || os(tvOS)
        case .watchParty:
            WatchPartyHubView(session: .shared)
        #endif
        default:
            hostDestination()
        }
    }
}

/// The page shown for a route a stack cannot open, which only a bug reaches.
struct UnknownRouteView: View {
    var body: some View {
        EmptyStateView(icon: "questionmark.circle", title: AppLanguage.string(.shellRouteUnknown), subtitle: nil)
            .siloPageBackground()
    }
}
