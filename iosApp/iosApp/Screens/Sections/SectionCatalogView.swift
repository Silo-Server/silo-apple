import SwiftUI

/// Every card of one Home or library row, opened from the row's title or its
/// trailing Explore all card. Rows show at most `SectionRowLimit.cards`.
struct SectionCatalogView: View {
    let target: SectionCatalogTarget
    /// Set when the page is the root of the iOS detail card.
    var onClose: (() -> Void)? = nil

    @State private var viewModel = SectionCatalogViewModel()
    @Environment(AppRouter.self) private var router
    /// The app language, so a switch re-renders the title.
    @Environment(\.locale) private var locale

    private var libraryId: Int? {
        if case .library(let id) = target.scope { return id }
        return nil
    }

    var body: some View {
        Group {
            if !viewModel.items.isEmpty {
                content
            } else if viewModel.isUnavailable {
                placeholder(
                    icon: "rectangle.stack.badge.minus",
                    title: .rowPageUnavailable,
                    subtitle: .rowPageUnavailableBody
                )
            } else if let error = viewModel.error {
                ErrorView(state: error, onRetry: { Task { await load(reset: true) } })
            } else if viewModel.isLoading {
                Color.clear
                #if os(tvOS)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .tvPageFocusOwner(focusRequest: 1, isTopMenuFocused: false,
                                      accessibilityLabel: AppLanguage.string(.rowPageLoading(target.displayTitle(in: locale)), locale: locale),
                                      onMoveUp: nil)
                #endif
            } else {
                placeholder(
                    icon: "square.stack.3d.up.fill",
                    title: .rowPageEmpty,
                    subtitle: .rowPageEmptyBody
                )
            }
        }
        .siloPageBackground()
        .environment(\.browseLibraryId, libraryId)
        .navigationTitle(target.displayTitle(in: locale))
        .siloNavigationTitleDisplayMode(.large)
        #if os(iOS)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(Text(.rowPageClose))
                }
            }
        }
        .modifier(SectionCatalogDuoLandscapeChrome(
            title: target.displayTitle(in: locale),
            onClose: onClose
        ))
        #endif
        .task(id: target) {
            // Coming back from a card's detail page keeps the pages read.
            await viewModel.open(target)
        }
        .refreshable {
            await load(reset: true)
        }
    }

    private var content: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: SiloTheme.padding) {
                if let countLabel {
                    Text(countLabel)
                        .font(.siloCaption)
                        .foregroundColor(.siloSecondaryText)
                }

                CatalogGrid(
                    items: viewModel.items,
                    isLoading: viewModel.isLoading,
                    hasMore: viewModel.hasMore,
                    forcesThreeColumnsOnPhone: true,
                    onItemTap: { item in
                        router.navigate(to: .itemDetail(browseItem: item, libraryId: libraryId))
                    },
                    onLoadMore: {
                        Task { await load(reset: false) }
                    }
                )
            }
            .padding(.horizontal, SiloTheme.padding)
            .padding(.top, SiloTheme.smallPadding)
            .padding(.bottom, SiloTheme.largePadding)
        }
    }

    /// Shown once the whole row is loaded or the server knows its size.
    private var countLabel: LocalizedStringResource? {
        let count = viewModel.totalItems ?? (viewModel.hasMore ? nil : viewModel.items.count)
        return count.map { LocalizedStringResource.rowPageItemCount(count: $0, $0.formatted(.number.locale(locale))) }
    }

    @ViewBuilder
    private func placeholder(icon: String, title: LocalizedStringResource, subtitle: LocalizedStringResource) -> some View {
        let titleText = AppLanguage.string(title, locale: locale)
        let state = EmptyStateView(icon: icon, title: titleText, subtitle: AppLanguage.string(subtitle, locale: locale))
        #if os(tvOS)
        // A pushed page with nothing focusable would leave Menu/Back dead.
        state.tvPageFocusOwner(focusRequest: 1, isTopMenuFocused: false, accessibilityLabel: titleText, onMoveUp: nil)
        #else
        state
        #endif
    }

    private func load(reset: Bool) async {
        await viewModel.load(target, reset: reset)
    }
}

#if os(iOS)
/// The open iPhone Duo in landscape reports the strip under the time as a
/// trailing safe area, where the navigation bar puts Close and Back, and the
/// grid stops short of it. There the page draws its own row instead: Close
/// or Back on the leading side with the title beside it, in the band beside
/// the time, and the grid runs the full width below it, as the library grid
/// does. Every other window keeps the navigation bar.
private struct SectionCatalogDuoLandscapeChrome: ViewModifier {
    let title: String
    let onClose: (() -> Void)?

    @Environment(\.systemStatusBand) private var band
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layoutDirection
    /// Fades in glass behind the row once the grid scrolls under it.
    @State private var scrollState = PageChromeScrollState()

    func body(content: Content) -> some View {
        // Always the same structure, so the grid keeps its scroll position
        // when turning the device adds or removes the row.
        let isActive = band?.isLandscape == true
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                guard isActive else { return 0 }
                let offset = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                return min(offset, PageChromeGlass.fadeEnd)
            } action: { _, offset in
                scrollState.update(offset)
            }
            // The time is on the physical right in both layout directions.
            .ignoresSafeArea(
                .container,
                edges: isActive ? (layoutDirection == .rightToLeft ? .leading : .trailing) : []
            )
            .safeAreaInset(edge: .top, spacing: 0) {
                if isActive {
                    header
                }
            }
            .toolbar(isActive ? .hidden : .automatic, for: .navigationBar)
            .keepsBackSwipeWithHiddenBar(isEnabled: isActive && onClose == nil)
            .systemStatusBandPage(isEnabled: isActive)
    }

    private var header: some View {
        HStack(spacing: SiloTheme.smallPadding) {
            SidebarToggleButton()
            if let onClose {
                circleButton(systemName: "xmark", label: .rowPageClose, action: onClose)
            } else if isPresented {
                circleButton(systemName: "chevron.backward", label: .commonBack) { dismiss() }
            }
            Text(verbatim: title)
                .rootPageTitleFont()
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .frame(minHeight: SystemStatusBand.rowHeight)
        .systemStatusBandHeaderRow()
        .padding(.horizontal, SiloTheme.padding)
        .padding(.top, SystemStatusBand.rowTopPadding)
        .padding(.bottom, SiloTheme.smallPadding)
        .background(PageChromeGlass(scrollState: scrollState))
    }

    private func circleButton(
        systemName: String,
        label: LocalizedStringResource,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
                .siloGlass(in: Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }
}
#endif
