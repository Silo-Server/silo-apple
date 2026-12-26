import Foundation

extension Route {
    var itemDetailContentId: String? {
        if case .itemDetail(let contentId, _, _, _) = self { contentId } else { nil }
    }

    var diagnosticsTarget: String {
        switch self {
        case .serverSetup:
            return "serverSetup"
        case .serverNeedsSetup:
            return "serverNeedsSetup"
        case .search:
            return "search"
        case .libraryCollection:
            return "libraryCollection"
        case .itemDetail:
            return "itemDetail"
        case .personDetail:
            return "personDetail"
        case .sectionCatalog:
            return "sectionCatalog"
        case .boxSet:
            return "boxSet"
        #if os(tvOS)
        case .tvDetailPlayer:
            return "player"
        #endif
        case .player:
            return "player"
        case .playerWithFile:
            return "playerWithFile"
        case .favorites:
            return "favorites"
        case .watchlist:
            return "watchlist"
        case .history:
            return "history"
        case .collections:
            return "collections"
        case .collectionDetail:
            return "collectionDetail"
        case .settings:
            return "settings"
        case .serverList:
            return "serverList"
        case .accounts:
            return "accounts"
        #if os(tvOS)
        case .notInterested:
            return "notInterested"
        #endif
        case .changeAccount:
            return "changeAccount"
        case .watchParty:
            return "watchParty"
        #if !os(tvOS)
        case .issues: return "issues"
        #endif
        case .calendar:
            return "calendar"
        case .liveTV:
            return "liveTV"
        case .liveChannel:
            return "liveChannel"
        case .requestsHub:
            return "requestsHub"
        case .requestDetail:
            return "requestDetail"
        case .myRequests:
            return "myRequests"
        case .requestDiscoverRow:
            return "requestDiscoverRow"
        case .offlinePlayer:
            return "offlinePlayer"
        case .offlineSeriesBrowse:
            return "offlineSeriesBrowse"
        case .offlineDownloadDetail:
            return "offlineDownloadDetail"
        case .autoDownloads:
            return "autoDownloads"
        }
    }
}

#if os(iOS)
extension Route {
    /// Pages pushed inside an open detail card rather than behind it.
    var opensInsideItemDetail: Bool {
        switch self {
        case .personDetail, .libraryCollection, .collectionDetail, .issues: true
        default: false
        }
    }
}
#endif
