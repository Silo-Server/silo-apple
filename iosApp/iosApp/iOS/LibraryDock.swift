#if os(iOS)
import SwiftUI

/// Tracks modal/inline editors (such as the Home row customizer) that keep
/// the iOS 26 tab bar and navigation bar expanded while open.
@Observable
@MainActor
final class TabBarExpansionHost {
    private var expandedHolds = 0

    func holdTabBarExpanded() { expandedHolds += 1 }
    func releaseTabBarExpanded() { expandedHolds = max(expandedHolds - 1, 0) }

    var tabBarMinimizesOnScroll: Bool { expandedHolds == 0 }
}

/// The iPhone Libraries tab's section state: which library page
/// (Recommended, Browse, Collections) is active and the libraries offered in
/// the native toolbar menu.
@Observable
@MainActor
final class LibraryDockModel {
    /// The page on screen. The Libraries tab keeps the truth and mirrors it
    /// here; the toolbar menu asks for changes through `select(_:)`.
    var selectedTab: LibraryPageTab = .recommended
    /// The library has collections (as it last loaded), so the menu offers
    /// that page. Set when a library opens, never while it's on screen.
    var hasCollections = true
    var library: Library?
    /// Every library the switcher menu offers, in the tab's order.
    var libraries: [Library] = []
    /// Bumped on every segment selection, for selection haptics.
    private(set) var feedbackCount = 0

    @ObservationIgnored var onSelect: (LibraryPageTab) -> Void = { _ in }
    @ObservationIgnored var onScrollToTop: (LibraryPageTab) -> Void = { _ in }
    @ObservationIgnored var onPickLibrary: (Int) -> Void = { _ in }

    /// With one library the library switcher section is hidden.
    var canSwitchLibrary: Bool { libraries.count > 1 }
    var allTabs: [LibraryPageTab] { LibraryPageTab.allCases }

    /// Recommended, Browse, Collections: the order the menu shows them.
    var visibleTabs: [LibraryPageTab] {
        Self.visibleTabs(hasCollections: hasCollections)
    }

    /// The sections for a library that has (or lacks) collections.
    nonisolated static func visibleTabs(hasCollections: Bool) -> [LibraryPageTab] {
        [.recommended, .library, .collections].filter { $0 != .collections || hasCollections }
    }

    /// A section was chosen: show its page, or scroll the active page back to top.
    func select(_ tab: LibraryPageTab) {
        feedbackCount += 1
        if tab == selectedTab {
            onScrollToTop(tab)
        } else {
            selectedTab = tab
            onSelect(tab)
        }
    }
}

extension LibraryPageTab {
    var dockIcon: String {
        switch self {
        case .recommended: return "sparkles"
        case .library: return "square.grid.3x3"
        case .collections: return "square.stack.3d.up"
        }
    }

    /// The menu's name for the page; the Library page reads as Browse there.
    var dockTitle: LocalizedStringResource {
        self == .library ? .libraryBrowse : title
    }
}

/// The libraries as menu items: one inline picker per group, so the system
/// draws its own checkmark on the library on screen. Group headings show
/// only when more than one group has libraries.
struct LibraryDockLibraryMenu: View {
    let model: LibraryDockModel

    var body: some View {
        let groups = LibraryDockLibraryGroup.grouped(model.libraries)
        let selection = Binding<Int>(
            get: { model.library?.id ?? -1 },
            set: { model.onPickLibrary($0) }
        )
        ForEach(groups, id: \.group) { entry in
            Section {
                Picker(selection: selection) {
                    ForEach(entry.libraries) { library in
                        Label {
                            Text(verbatim: library.name)
                        } icon: {
                            Image(systemName: library.navigationIcon)
                        }
                        .tag(library.id)
                    }
                } label: {
                    Text(verbatim: entry.group.title)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                if groups.count > 1 {
                    Text(verbatim: entry.group.title)
                }
            }
        }
    }
}

/// What you do with a library: the switcher menu's groups.
private enum LibraryDockLibraryGroup: CaseIterable, Hashable {
    case watch
    case listen
    case read

    /// Libraries of a kind the app does not know yet fall under Watch, so a
    /// library is never dropped from the menu.
    init(library: Library) {
        if library.isAudiobookLibrary || library.isMusicLibrary {
            self = .listen
        } else if library.isBookLibrary {
            self = .read
        } else {
            self = .watch
        }
    }

    var title: String {
        switch self {
        case .watch: return LibraryDockPendingText.watchHeading
        case .listen: return LibraryDockPendingText.listenHeading
        case .read: return LibraryDockPendingText.readHeading
        }
    }

    /// Groups in Watch, Listen, Read order, skipping empty ones. Libraries
    /// keep the tab's order inside each group.
    static func grouped(_ libraries: [Library]) -> [(group: LibraryDockLibraryGroup, libraries: [Library])] {
        let grouped = Dictionary(grouping: libraries, by: LibraryDockLibraryGroup.init(library:))
        return allCases.compactMap { group in
            guard let members = grouped[group], !members.isEmpty else { return nil }
            return (group, members)
        }
    }
}

/// "142 movies" / "18 shows" / "12 books", matching the library's kind or
/// mixed-library scope, and falling back to "142 titles" for other kinds.
func libraryCountLabel(_ count: Int, library: Library, scope: LibraryVideoScope?) -> LocalizedStringResource {
    let text = LocaleFormat.groupedCount(count)
    if library.isAudiobookLibrary { return .libraryCollectionCardBooks(count: count, text) }
    switch scope {
    case .movie: return .libraryCollectionCardMovies(count: count, text)
    case .series: return .libraryCollectionCardShows(count: count, text)
    case nil: break
    }
    if library.isSeriesLibrary { return .libraryCollectionCardShows(count: count, text) }
    if library.isMovieLibrary && !library.isMixedLibrary { return .libraryCollectionCardMovies(count: count, text) }
    return .libraryTitleCount(count: count, text)
}

/// English for the iPhone Libraries menu's new text, until silo-translations
/// carries keys for it. Each line names the key it should become.
enum LibraryDockPendingText {
    static let watchHeading = "Watch" // i18n-ignore: pending key library.switcher.watch
    static let listenHeading = "Listen" // i18n-ignore: pending key library.switcher.listen
    static let readHeading = "Read" // i18n-ignore: pending key library.switcher.read
    static let sectionsLabel = "Sections" // i18n-ignore: pending key library.page.a11ySections
}
#endif
