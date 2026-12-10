#if os(iOS)
import SwiftUI

/// The pages of the iPhone For You tab, in the dock's order.
enum ForYouPage: String, CaseIterable, Identifiable, PageDockSegment {
    case forYou
    case watchlist
    case favorites

    var id: String { rawValue }

    var dockIcon: String {
        switch self {
        case .forYou: return "sparkles"
        case .watchlist: return "bookmark"
        case .favorites: return "heart"
        }
    }

    var dockTitle: LocalizedStringResource {
        switch self {
        case .forYou: return .topBarForYou
        case .watchlist: return .personalWatchlistTitle
        case .favorites: return .personalFavoritesTitle
        }
    }

    /// Toolbar SF Symbol for each For You page. Uses `rectangle.grid.1x2` for
    /// Recommendations so the menu trigger stays distinct from the For You
    /// tab's `sparkles` glyph when both share the vertical edge rail, matching
    /// Libraries' Recommended section icon.
    var toolbarIcon: String {
        switch self {
        case .forYou: return "rectangle.grid.1x2"
        case .watchlist: return "bookmark"
        case .favorites: return "heart"
        }
    }

    /// The header's title for the page.
    var headerTitle: LocalizedStringResource {
        self == .forYou ? .forYouRecommendations : dockTitle
    }
}

/// The iPhone For You tab's dock: which page is on screen, and the type
/// (All, Movies, TV Shows, Audiobooks) every page is narrowed to. The tab
/// owns it. The type opens on All, then on the one used last.
@Observable
@MainActor
final class ForYouDockModel: PageDockModel {
    private(set) var selectedTab: ForYouPage = .forYou
    var mediaFilter: PersonalMediaFilter {
        didSet { defaults.set(mediaFilter.rawValue, forKey: Self.mediaFilterKey) }
    }
    private(set) var feedbackCount = 0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let navPreferences = AppNavPreferences.shared
    private static let mediaFilterKey = "forYou.mediaFilter"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mediaFilter = defaults.string(forKey: Self.mediaFilterKey)
            .flatMap(PersonalMediaFilter.init(rawValue:)) ?? .all
    }

    /// The types the menu offers: Audiobooks only while audiobooks are
    /// turned on.
    var availableFilters: [PersonalMediaFilter] {
        PersonalMediaFilter.available(showAudiobooks: navPreferences.showAudiobooks)
    }

    /// The type the pages are narrowed to: the one picked, or All when it
    /// is Audiobooks and audiobooks have since been turned off. The pick is
    /// kept, so turning audiobooks back on restores it.
    var activeFilter: PersonalMediaFilter {
        mediaFilter.resolved(showAudiobooks: navPreferences.showAudiobooks)
    }

    @ObservationIgnored var onScrollToTop: (ForYouPage) -> Void = { _ in }

    var visibleTabs: [ForYouPage] { ForYouPage.allCases }
    var allTabs: [ForYouPage] { ForYouPage.allCases }
    var leadingButtonIsInteractive: Bool { true }

    func select(_ tab: ForYouPage) {
        feedbackCount += 1
        if tab == selectedTab {
            onScrollToTop(tab)
        } else {
            selectedTab = tab
        }
    }

    func commitDrag(to tab: ForYouPage) {
        guard tab != selectedTab else { return }
        selectedTab = tab
    }

    func leadingButton(style: PageDockStyle) -> ForYouDockTypeButton {
        ForYouDockTypeButton(model: self, style: style)
    }
}

/// The dock's leading button: a system menu of All, Movies, TV Shows and
/// (with audiobooks on) Audiobooks, with a checkmark on the type showing.
/// Its glyph is that type's.
struct ForYouDockTypeButton: View {
    @Bindable var model: ForYouDockModel
    let style: PageDockStyle

    var body: some View {
        Menu {
            Picker(selection: Binding(get: { model.activeFilter }, set: { model.mediaFilter = $0 })) {
                ForEach(model.availableFilters) { filter in
                    Label {
                        Text(filter.label)
                    } icon: {
                        Image(systemName: filter.systemImage)
                    }
                    .tag(filter)
                }
            } label: {
                Text(.personalMediaType)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            PageDockGlyph(systemName: model.activeFilter.systemImage, style: style)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.personalMediaType))
        .accessibilityValue(Text(model.activeFilter.label))
        .accessibilityShowsLargeContentViewer {
            Label {
                Text(model.activeFilter.label)
            } icon: {
                Image(systemName: model.activeFilter.systemImage)
            }
        }
    }
}

/// The iPhone For You tab: recommendations, the watchlist and favorites as
/// three pages under the native navigation bar. Regular iPhones switch pages
/// and media type from the bottom `PageDock`, while iPhone Duo uses the native
/// dynamic toolbar menu matching Libraries and Calendar. Every page shown so
/// far stays alive, so each keeps its scroll position.
struct ForYouDockedView: View {
    let viewModel: RecommendationsViewModel

    @State private var dock = ForYouDockModel()
    @State private var mountedPages: Set<ForYouPage> = [.forYou]
    @State private var pageChromeStates: [ForYouPage: PageChromeScrollState] = Dictionary(
        uniqueKeysWithValues: ForYouPage.allCases.map { ($0, PageChromeScrollState()) }
    )
    @State private var scrollClaimLinks: [ForYouPage: LibraryPageScrollClaimLink] = Dictionary(
        uniqueKeysWithValues: ForYouPage.allCases.map { ($0, LibraryPageScrollClaimLink()) }
    )
    @State private var scrollToTopRequests: [ForYouPage: Int] = [:]
    /// Bumped when a saved list is switched to, so it reads again.
    @State private var reloadRequests: [ForYouPage: Int] = [:]
    /// How many titles each saved list is showing, for the header.
    @State private var listCounts: [ForYouPage: Int] = [:]
    @State private var isDockVisible = false

    @Environment(AppRouter.self) private var router
    @Environment(PageDockHost.self) private var dockHost: PageDockHost?
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var selectedPage: ForYouPage { dock.selectedTab }

    private var usesToolbarSectionMenu: Bool {
        SiloRootToolbarLayout.usesDuoToolbarMenus(
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
            verticalToolbarEdge: verticalToolbarEdge,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
    }

    private var hostsBottomDock: Bool {
        isDockVisible && !usesToolbarSectionMenu
    }

    /// The tab bar hosts the dock in its bottom accessory slot on iOS 26.1+
    /// on regular iPhones while nothing is playing; otherwise the dock floats
    /// inside the page above the tab bar.
    private var dockIsInSlot: Bool {
        guard hostsBottomDock, PageDockHost.slotIsAvailable,
              let dockHost, dockHost.dock === dock else { return false }
        return !NowPlayingShelf.hasActiveAccessory(control: siloControl, audio: audioStore)
    }

    var body: some View {
        pages
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selectedPage)
            .siloRootLeadingTitle(selectedPage.headerTitle, subtitle: caption)
            .siloToolbarColorSchemeDark()
            .siloRootToolbar(showsLeadingAction: usesToolbarSectionMenu) {
                forYouSectionsToolbarMenu
            }
            // Exactly one bottom dock shows on regular iPhones: in the tab
            // bar's accessory slot, or floating here. iPhone Duo uses the
            // dynamic toolbar menu instead.
            .floatingPageDock(dock, isShown: hostsBottomDock && !dockIsInSlot)
            .onAppear {
                dock.onScrollToTop = { page in
                    scrollToTopRequests[page, default: 0] += 1
                }
                isDockVisible = true
                if !usesToolbarSectionMenu {
                    dockHost?.present(dock)
                }
            }
            .onDisappear {
                isDockVisible = false
                dockHost?.withdraw(dock)
            }
            .onChange(of: hostsBottomDock) { _, shouldHost in
                if shouldHost {
                    dockHost?.present(dock)
                } else {
                    dockHost?.withdraw(dock)
                }
            }
            .onChange(of: selectedPage) {
                // A list already built reads again when it is switched to;
                // one not yet built reads as it appears.
                if selectedPage != .forYou, mountedPages.contains(selectedPage) {
                    reloadRequests[selectedPage, default: 0] += 1
                }
                mountedPages.insert(selectedPage)
            }
            .onChange(of: visibleSections.isEmpty) { _, isEmpty in
                // The empty state has no scroll view to report an offset,
                // so the last one would keep the title faded out.
                if isEmpty { pageChromeStates[.forYou]?.update(0) }
            }
    }

    /// Native dynamic toolbar menu for switching For You pages (For You,
    /// Watchlist, Favorites) and narrowing them by media type (All, Movies,
    /// TV Shows, Audiobooks). Grouped into the primary toolbar action pill
    /// just like Libraries and Calendar so it adapts across horizontal top
    /// bars and Duo vertical side rails without overflowing Closed Duo.
    private var forYouSectionsToolbarMenu: some View {
        Menu {
            Section {
                Picker(selection: Binding(
                    get: { selectedPage },
                    set: { dock.select($0) }
                )) {
                    ForEach(dock.visibleTabs) { page in
                        Label {
                            Text(page.dockTitle)
                        } icon: {
                            Image(systemName: page.toolbarIcon)
                        }
                        .tag(page)
                    }
                } label: {
                    Text(.topBarForYou)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                Picker(selection: Binding(
                    get: { dock.activeFilter },
                    set: { dock.mediaFilter = $0 }
                )) {
                    ForEach(dock.availableFilters) { filter in
                        Label {
                            Text(filter.label)
                        } icon: {
                            Image(systemName: filter.systemImage)
                        }
                        .tag(filter)
                    }
                } label: {
                    Text(.personalMediaType)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text(.personalMediaType)
            }
        } label: {
            Label {
                Text(selectedPage.dockTitle)
            } icon: {
                Image(systemName: selectedPage.toolbarIcon)
            }
        }
        .menuOrder(.fixed)
    }

    // MARK: Pages

    /// Only the selected page is visible and reachable. It comes first:
    /// the tab bar minimises with the first scroll view it finds in the tab.
    private var pages: some View {
        let ordered = [selectedPage] + ForYouPage.allCases.filter { $0 != selectedPage }
        return ZStack {
            ForEach(ordered) { page in
                if page == selectedPage || mountedPages.contains(page) {
                    let isSelected = page == selectedPage
                    let claimLink = scrollClaimLinks[page, default: LibraryPageScrollClaimLink()]
                    content(for: page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .environment(\.libraryPageScrollClaimLink, claimLink)
                        .background(LibraryPageScrollClaim(isActive: isSelected, link: claimLink))
                        .environment(pageChromeStates[page] ?? PageChromeScrollState())
                        .environment(\.libraryPageScrollToTopRequest, scrollToTopRequests[page, default: 0])
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                        .zIndex(isSelected ? 1 : 0)
                }
            }
        }
    }

    @ViewBuilder
    private func content(for page: ForYouPage) -> some View {
        switch page {
        case .forYou:
            recommendations
        case .watchlist:
            WatchlistView(showsNavigationTitle: false, dockPage: dockPage(for: page))
        case .favorites:
            FavoritesView(showsNavigationTitle: false, dockPage: dockPage(for: page))
        }
    }

    private func dockPage(for page: ForYouPage) -> PersonalListDockPage {
        PersonalListDockPage(
            filter: dock.activeFilter,
            reloadRequest: reloadRequests[page, default: 0],
            onCount: { count in
                if listCounts[page] != count { listCounts[page] = count }
            }
        )
    }

    // MARK: Recommendations

    /// The recommendation rows narrowed to the dock's type; a row left
    /// with nothing is dropped.
    private var visibleSections: [ResolvedSection] {
        let filter = dock.activeFilter
        guard filter != .all else { return viewModel.sections }
        return viewModel.sections.compactMap { section in
            let kept = section.items.filter { filter.includes(type: $0.type) }
            return kept.isEmpty ? nil : section.replacingItems(kept)
        }
    }

    @ViewBuilder
    private var recommendations: some View {
        let sections = visibleSections
        if !sections.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: SiloTheme.largePadding) {
                    ForEach(sections) { section in
                        SectionRow(
                            section: section,
                            onItemTap: { destinationContentId, item in
                                router.navigate(
                                    to: .itemDetail(
                                        destinationContentId: destinationContentId,
                                        sectionItem: item
                                    )
                                )
                            }
                        )
                    }
                }
                .padding(.top, SiloTheme.smallPadding)
                .padding(.bottom, SiloTheme.largePadding)
            }
            .siloScrollEdgeEffect()
            .reportsPageChromeScroll()
            .scrollsToTopOnLibraryDockRequest()
        } else if !viewModel.sections.isEmpty {
            // Recommendations exist, none of the dock's type.
            EmptyStateView(
                icon: dock.activeFilter.systemImage,
                title: AppLanguage.string(.forYouEmpty, locale: locale)
            )
        } else if let error = viewModel.error {
            ErrorView(state: error, onRetry: { Task { await viewModel.loadRecommendations() } })
        } else if viewModel.isLoading {
            Color.clear
        } else {
            EmptyStateView(
                icon: "sparkles",
                title: AppLanguage.string(.forYouEmpty, locale: locale),
                subtitle: AppLanguage.string(.forYouEmptyBody, locale: locale)
            )
        }
    }

    /// "Movies" when Recommendations is narrowed to one media type, or
    /// "9 movies" for what a saved list is showing once loaded.
    private var caption: LocalizedStringResource? {
        if selectedPage == .forYou {
            return dock.activeFilter == .all ? nil : dock.activeFilter.label
        }
        guard let count = listCounts[selectedPage] else { return nil }
        return dock.activeFilter.countLabel(count)
    }
}
#endif
