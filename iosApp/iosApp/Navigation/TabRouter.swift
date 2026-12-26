import SwiftUI

/// Tabs of the iPhone, iPad and Mac shell. Apple TV builds its own bar from
/// `TVRootDestination`.
enum AppTab: String, CaseIterable, Identifiable {
    case home = "Home"
    case search = "Search"
    case libraries = "Libraries"
    case recommendations = "For You"
    case calendar = "Calendar"
    case downloads = "Downloads"
    /// macOS sidebar row only, shown while the server has Requests enabled.
    case requests = "Requests"
    /// Shown for a profile with access to the guide on this server.
    case liveTV = "Live TV"

    var id: String { rawValue }

    /// The tab's label on the iPhone tab bar and the iPad and Mac sidebars,
    /// in the app language. The raw value stays an English identifier.
    var title: String {
        switch self {
        case .home: return AppLanguage.string(.tabHome)
        case .search: return AppLanguage.string(.tabSearch)
        case .libraries: return AppLanguage.string(.shellTabLibraries)
        case .recommendations: return AppLanguage.string(.topBarForYou)
        case .calendar: return AppLanguage.string(.topBarCalendar)
        case .downloads: return AppLanguage.string(.tabDownloads)
        case .requests: return AppLanguage.string(.menuRequests)
        case .liveTV: return AppLanguage.string(.tvTitle)
        }
    }

    /// Tabs every shell shows. Search is not one of them: the phone and
    /// tablet shell opens it from a magnifying glass on Home, Libraries and
    /// Browse, so a tab would duplicate the entry point. Settings opens from
    /// the top bar's profile menu (`TabTopBarActions`).
    static var visibleCases: [AppTab] {
        // Downloads is appended dynamically by `MainTabView` only when the
        // server advertises the capability, so it stays hidden when the
        // feature is off rather than showing an empty tab.
        [.home, .libraries, .recommendations, .calendar]
    }

    /// SF Symbol name for the unselected state.
    var icon: String {
        switch self {
        case .home: return "house"
        case .libraries: return "rectangle.stack"
        case .search: return "magnifyingglass"
        case .recommendations: return "sparkles"
        case .calendar: return "calendar"
        case .downloads: return "arrow.down.circle"
        case .requests: return "paperplane"
        case .liveTV: return "tv"
        }
    }

    /// SF Symbol name for the selected (filled) state.
    var selectedIcon: String {
        switch self {
        case .home: return "house.fill"
        case .libraries: return "rectangle.stack.fill"
        case .search: return "magnifyingglass"
        case .recommendations: return "sparkles"
        case .calendar: return "calendar"
        case .downloads: return "arrow.down.circle.fill"
        case .requests: return "paperplane.fill"
        case .liveTV: return "tv.fill"
        }
    }
}
