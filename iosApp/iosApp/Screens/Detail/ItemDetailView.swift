import SwiftUI

/// Movie, Series, and book details. Episode and season links resolve to
/// their Series, and an edition's own address to its book, in the same
/// presentation, retaining the requested selection.
struct ItemDetailView: View {
    let contentId: String
    var libraryId: Int? = nil
    var tvSeed: TVItemDetailRouteSeed? = nil
    var onClose: (() -> Void)? = nil
    var resumeContext: SeriesDetailContext? = nil
    /// Reports the season and episode chosen on a series page.
    var onSeriesSelection: ((SeriesDetailContext) -> Void)? = nil
    /// The audiobook a book's page opens on.
    var editionId: String? = nil
    /// Reports the audiobook chosen on a book page.
    var onEditionSelection: ((BookDetailContext) -> Void)? = nil

    @State private var resolvedSeries: SeriesDetailContext?
    @State private var resolvedBook: BookDetailContext?
    @State private var resolvedSourceID: String?
    #if os(iOS)
    @Environment(AppRouter.self) private var router: AppRouter?
    #endif

    private var seriesContext: SeriesDetailContext? {
        resolvedSourceID == contentId ? resolvedSeries : nil
    }

    private var bookContext: BookDetailContext? {
        resolvedSourceID == contentId ? resolvedBook : nil
    }

    var body: some View {
        let destinationID = seriesContext?.seriesContentId ?? bookContext?.bookContentId ?? contentId
        let context = seriesContext ?? resumeContext
        // Only the original leaf may redirect. Malformed parent metadata must
        // show a recoverable error rather than cycle between catalog entries.
        let resolve: ((SeriesDetailContext) -> Void)? = seriesContext == nil ? { context in
            resolvedSourceID = contentId
            resolvedSeries = context
        } : nil
        // An edition leads to its book once. When the book is gone, its page
        // says so rather than going back and forth.
        let resolveBook: ((BookDetailContext) -> Void)? = bookContext == nil ? { context in
            resolvedSourceID = contentId
            resolvedBook = context
        } : nil
        let editionId = bookContext?.editionContentId ?? self.editionId
        #if os(tvOS)
        TVItemDetailView(
            contentId: destinationID, libraryId: libraryId,
            seed: seriesContext == nil ? tvSeed : nil,
            navigationContext: context, onResolveSeries: resolve,
            editionId: editionId, onResolveBook: resolveBook
        )
        .id(CacheKey.itemDetail(destinationID, libraryId: libraryId))
        .environment(\.browseLibraryId, libraryId)
        #else
        ItemDetailPhoneContent(
            contentId: destinationID, libraryId: libraryId, onClose: onClose,
            resumeContext: context, onResolveSeries: resolve, onSeriesSelection: onSeriesSelection,
            editionId: editionId, onResolveBook: resolveBook, onEditionSelection: onEditionSelection
        )
        .id(CacheKey.itemDetail(destinationID, libraryId: libraryId))
        .environment(\.browseLibraryId, libraryId)
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .metadataItemDidChange)) { note in
            // A deep link can still be recorded as a leaf while displaying its series.
            guard let context = seriesContext, let change = note.object as? MetadataItemChangeEvent,
                  let newID = change.replacement(for: context.seriesContentId, library: libraryId) else { return }
            router?.applyMetadataChange(.init(contentId: contentId, replacedByContentId: newID,
                                               seriesId: context.seriesContentId, libraryId: change.libraryId))
        }
        #endif
        #endif
    }
}

#if os(iOS)
/// Identifiable box so a one-shot `SiloControlPlaybackRequest` can drive a
/// `.sheet(item:)`. `id` keys off `contentId` so re-presenting for the
/// same item is idempotent.
private struct ControlRequestBox: Identifiable {
    let request: SiloControlPlaybackRequest
    var id: String { request.contentId }
    init(_ request: SiloControlPlaybackRequest) { self.request = request }
}

/// What the detail page's Remote button does when tapped.
enum DetailRemoteControlAction: Equatable {
    /// Cast the page's item to a TV.
    case playOnTV
    /// Show what plays and the TVs to control.
    case pickTV

    /// An engaged TV already takes the page's Play button, which asks
    /// before replacing what the TV has on. Its Remote button therefore
    /// shows what plays and never sends the page's item.
    ///
    /// With no TV engaged, a fetched movie or episode leaf casts itself; its
    /// primary item maps to a single playback request. Series, season and
    /// audiobook containers have no single item to cast. A card seed has no
    /// files or tracks, so until the fetched detail replaces it the page
    /// acts as if it had none.
    static func forTap(detail: ItemDetail?, isProvisional: Bool, remotePlaybackEngaged: Bool) -> Self {
        if remotePlaybackEngaged { return .pickTV }
        if let detail, !isProvisional,
           !detail.isBookPage, detail.type != "season", detail.type != "series" {
            return .playOnTV
        }
        return .pickTV
    }
}

/// Scroll offsets (as folded by `phoneDetailScrollTracking`) over which the
/// floating chrome's soft top edge and the compact title fade in. The soft
/// edge blurs and dims scrolled content, such as the season chips, as it
/// nears the floating buttons and the status bar, so it never reads as
/// tappable under them. The buttons keep their own glass throughout.
struct PhoneDetailScrollGlassTiming: Equatable {
    var strip: ClosedRange<CGFloat>
    var title: ClosedRange<CGFloat>

    /// Compact (phone-width) hero: tall artwork with the title on its lower
    /// edge, so the chrome waits until the artwork has mostly scrolled away.
    static let compact = PhoneDetailScrollGlassTiming(
        strip: 200...360,
        title: 400...480
    )

    /// Expanded (regular-width iPad) hero: the title block starts near the
    /// top of a shorter editorial header and leaves sooner. 150 is the
    /// earliest offset the folded tracking reports.
    static let expanded = PhoneDetailScrollGlassTiming(
        strip: 150...250,
        title: 250...330
    )

    /// Centred-column hero on Duo and iPad: shorter artwork than
    /// the compact hero, with the title on its lower edge.
    static let centered = PhoneDetailScrollGlassTiming(
        strip: 200...300,
        title: 300...370
    )

    static func forHero(isExpanded: Bool) -> Self {
        isExpanded ? .expanded : .compact
    }
}

/// Static top-control layout. Scroll progress is read only by the tiny opacity
/// leaves below, so changing chrome never rebuilds buttons or their actions.
/// Shared with the request detail card, which has no trailing control.
struct PhoneDetailTopChrome: View {
    let title: String
    /// False leaves the buttons floating with no soft edge or title.
    let isScrollGlassEnabled: Bool
    let scrollState: PhoneDetailScrollState
    let leadingSystemName: String?
    let leadingAccessibilityLabel: String?
    let onLeadingTap: () -> Void
    let trailingSystemName: String?
    let onTrailingTap: (() -> Void)?
    /// The trailing button is a solid disc while a TV is engaged.
    var control: SiloControlClient? = nil
    /// Replaces the buttons' usual inset (18pt from the sides, 9pt from the
    /// top) with one distance from both, to sit them in a split page's sidebar.
    var cornerInset: CGFloat? = nil
    /// On a split detail page (Open iPhone Duo landscape / wide iPad), keeps
    /// Close and Remote paired inside the top of the leading glass sidebar
    /// instead of stranding Remote across the backdrop on the far trailing edge.
    var pairsTrailingInSplitSidebar: Bool = false
    /// Leaves Remote out of the native toolbar because the page's open Duo
    /// landscape rail (`DetailDuoToolbarRail`) carries it, grouped with Rate
    /// and More.
    var omitsTrailingToolbarItem: Bool = false
    /// Resolved split sidebar width (accounting for active book-posture vertical
    /// folds). When nil, falls back to `PhoneDetailHeroLayout.splitSidebarWidth`.
    var splitSidebarWidth: CGFloat? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.locale) private var locale
    /// The chrome spans the detail page, so its width is the hero's width.
    @State private var pageWidth: CGFloat = 0
    /// The status bar's height, which the soft edge covers above the buttons.
    @State private var topSafeAreaInset: CGFloat = 0
    @Environment(\.detailPageWidthHint) private var pageWidthHint
    @Environment(\.detailIsPadVideo) private var isPadVideo
    @Environment(\.detailUsesDuoPortraitArtwork) private var usesDuoPortraitArtwork
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(iOS)
    @State private var statusColumn: StatusColumnLayout?
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    #endif

    /// Follows the hero's own compact/expanded choice, so the soft edge and
    /// the title arrive as that hero's title scrolls away.
    private var scrollGlass: PhoneDetailScrollGlassTiming? {
        guard isScrollGlassEnabled, !isBesideStatusColumn else { return nil }
        if !pairsTrailingInSplitSidebar, PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: PhoneDetailHeroLayout.isPhoneIdiom,
            isPadVideo: isPadVideo,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        ) {
            return usesDuoPortraitArtwork ? .compact : .centered
        }
        return .forHero(isExpanded: PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: layoutWidth,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        ))
    }

    /// The measured width, else the presenter's hint until it is measured.
    private var layoutWidth: CGFloat {
        pageWidth > 0 ? pageWidth : pageWidthHint
    }

    var body: some View {
        ZStack(alignment: .top) {
            PhoneDetailTopGlass(
                timing: scrollGlass,
                topSafeAreaInset: topSafeAreaInset,
                scrollState: scrollState
            )

            PhoneDetailScrollTitle(
                title: title,
                timing: scrollGlass,
                scrollState: scrollState,
                topInset: cornerInset == nil ? buttonsTopInset : 9,
                horizontalInset: 96
            )

            if pairsTrailingInSplitSidebar {
                HStack(spacing: 0) {
                    HStack {
                        if let leadingSystemName {
                            Button(action: onLeadingTap) {
                                controlIcon(
                                    systemName: leadingSystemName,
                                    size: leadingSystemName == "chevron.backward" ? 17 : 16
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(leadingAccessibilityLabel ?? AppLanguage.string(.commonBack, locale: locale))
                        }

                        Spacer(minLength: 12)

                        trailingButton
                    }
                    .padding(.horizontal, PhoneDetailHeroLayout.splitSidebarButtonInset)
                    .frame(width: splitSidebarWidth ?? PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: layoutWidth))
                    .padding(.leading, PhoneDetailHeroLayout.splitSidebarMargin)
                    .padding(.top, cornerInset ?? PhoneDetailHeroLayout.splitCloseButtonInset)

                    Spacer(minLength: 0)
                }
            }
        }
        // Span the page even when there is nothing to draw. Beside the status
        // column the edge and title are hidden. An empty stack would not reach
        // the column, so they would show again, and the layout never settles.
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            // As in `PhoneDetailHero`: a width matching the hint the first
            // layout used changes nothing.
            guard width.isFinite, abs(width - layoutWidth) > 1 else { return }
            pageWidth = width
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { inset in
            topSafeAreaInset = inset
        }
        #if os(iOS)
        .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets)
        } action: { column in
            statusColumn = column
        }
        // Use the native transparent navigation bar on every non-split detail
        // presentation (compact iPhone, iPhone Duo, iPad Portrait) so Close,
        // nested Back, Remote, and edge-swipe-back all run natively through
        // SwiftUI/UIKit. Split pages keep Close + Remote inside their leading
        // glass sidebar card.
        .toolbar(usesNativeBarNavigation ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            if usesNativeBarNavigation {
                if leadingSystemName == "xmark" {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: onLeadingTap) {
                            Label(
                                leadingAccessibilityLabel ?? AppLanguage.string(.rowPageClose, locale: locale),
                                systemImage: "xmark"
                            )
                        }
                        .accessibilityLabel(leadingAccessibilityLabel ?? AppLanguage.string(.rowPageClose, locale: locale))
                    }
                }
                if trailingSystemName != nil, !omitsTrailingToolbarItem {
                    ToolbarItem(placement: .primaryAction) {
                        statusColumnToolbarTrailingButton
                    }
                }
            }
        }
        #endif
        .zIndex(20)
    }

    private var buttonsTopInset: CGFloat {
        cornerInset ?? 9
    }

    private var usesNativeBarNavigation: Bool {
        #if os(iOS)
        !pairsTrailingInSplitSidebar
        #else
        false
        #endif
    }

    /// Beside the iPhone Duo's vertical bar edge no soft edge runs across the
    /// top: it would end at the column in a hard edge.
    private var isBesideStatusColumn: Bool {
        #if os(iOS)
        verticalToolbarEdge != nil || statusColumn != nil
        #else
        false
        #endif
    }

    @ViewBuilder
    private var trailingButton: some View {
        if let trailingSystemName, let control, let onTrailingTap {
            Button(action: onTrailingTap) {
                controlIcon(systemName: trailingSystemName, size: 16, isActive: control.remotePlaybackEngaged)
            }
            .buttonStyle(.plain)
            .siloControlAccessibility(control)
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var statusColumnToolbarTrailingButton: some View {
        if let trailingSystemName, let control, let onTrailingTap {
            DetailRemoteToolbarButton(control: DetailRemoteControl(
                systemName: trailingSystemName, controller: control, onTap: onTrailingTap
            ))
        }
    }
    #endif

    /// `isActive` swaps the glass for a solid disc with a dark glyph, the
    /// same inverted look the top bar's Remote button takes while a TV is
    /// engaged.
    private func controlIcon(systemName: String, size: CGFloat, isActive: Bool = false) -> some View {
        ZStack {
            if isActive {
                Circle().fill(Color.white)
            } else {
                PhoneDetailStaticControlGlass()
                    .equatable()
            }

            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(isActive ? Color.black : Color.white)
        }
        .frame(
            width: SiloTheme.topBarIconHitSize,
            height: SiloTheme.topBarIconHitSize
        )
        .contentShape(Circle())
    }
}

/// Dynamic opacity around a stable glass subtree. The expensive native glass
/// node is equatable and retained while only its compositor alpha changes.
private struct PhoneDetailTopGlass: View {
    let timing: PhoneDetailScrollGlassTiming?
    let topSafeAreaInset: CGFloat
    let scrollState: PhoneDetailScrollState

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    var body: some View {
        if let timing {
            PhoneDetailStaticSoftEdge(
                topSafeAreaInset: topSafeAreaInset,
                reduceTransparency: reduceTransparency
            )
                .equatable()
                .opacity(phoneDetailSmoothProgress(scrollState.offset, over: timing.strip))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The page blurred and dimmed from the top of the screen, through the status
/// bar and the buttons' row, fading out below them with no edge of its own.
private struct PhoneDetailStaticSoftEdge: View, Equatable {
    /// The layer is drawn this far above the chrome, up to the screen's top.
    let topSafeAreaInset: CGFloat
    let reduceTransparency: Bool

    /// The buttons' row: their 9pt top inset, the buttons, and 9pt below.
    private static let rowHeight: CGFloat = SiloTheme.topBarIconHitSize + 18
    /// How far below the buttons' row the blur and dim reach before they
    /// have faded out completely.
    private static let fadeTail: CGFloat = 56
    /// The fade starts this far into the buttons' row, so it has run a long
    /// way by the row's lower edge and no line shows there.
    private static let fadeStart: CGFloat = 14

    private var height: CGFloat {
        topSafeAreaInset + Self.rowHeight + Self.fadeTail
    }

    private var fade: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: (topSafeAreaInset + Self.fadeStart) / height),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        SiloSoftEdgeSurface(reduceTransparency: reduceTransparency)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .mask(fade)
            // Fixed geometry, not `ignoresSafeArea`: that moved a fixed-height
            // layer up without growing it, which cut the fade off in a line.
            .offset(y: -topSafeAreaInset)
            .frame(height: Self.rowHeight, alignment: .top)
    }
}

private struct PhoneDetailScrollTitle: View {
    let title: String
    let timing: PhoneDetailScrollGlassTiming?
    let scrollState: PhoneDetailScrollState
    /// Level with the floating buttons.
    let topInset: CGFloat
    let horizontalInset: CGFloat

    @ViewBuilder
    var body: some View {
        if let timing {
            let progress = phoneDetailSmoothProgress(scrollState.offset, over: timing.title)
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .padding(.horizontal, horizontalInset)
                .frame(
                    maxWidth: .infinity,
                    minHeight: SiloTheme.topBarIconHitSize,
                    alignment: .center
                )
                .padding(.top, topInset)
                .opacity(progress)
                .allowsHitTesting(false)
                .accessibilityHidden(progress < 0.5)
        }
    }
}

private struct PhoneDetailStaticControlGlass: View, Equatable {
    var body: some View {
        Color.clear
            .frame(
                width: SiloTheme.topBarIconHitSize,
                height: SiloTheme.topBarIconHitSize
            )
            .siloGlass(in: Circle(), interactive: true)
    }
}

private func phoneDetailSmoothProgress(
    _ value: CGFloat,
    over range: ClosedRange<CGFloat>
) -> CGFloat {
    let progress = min(max((value - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
    return progress * progress * (3 - (2 * progress))
}

/// The detail page's Remote control in a native toolbar.
struct DetailRemoteControl {
    let systemName: String
    let controller: SiloControlClient
    let onTap: () -> Void

    @MainActor var isEngaged: Bool { controller.remotePlaybackEngaged }
}

extension EnvironmentValues {
    /// Set on the open Duo landscape canvas, so the page's toolbar rail
    /// carries Remote next to Rate and More.
    @Entry var detailDuoRemoteControl: DetailRemoteControl? = nil
}

/// Remote as a native toolbar item.
struct DetailRemoteToolbarButton: View {
    let control: DetailRemoteControl

    var body: some View {
        Button(action: control.onTap) {
            Label(.detailRemoteControl, systemImage: control.systemName)
        }
        .siloControlAccessibility(control.controller)
    }
}
#endif

#if !os(tvOS)
/// A play tap paused on the downloaded-vs-stream choice. Created only when
/// the target item has a playable offline copy; carries the original
/// streaming parameters so "Stream" resumes exactly the tap that was
/// interrupted.
private struct OfflinePlayChoice {
    let downloadId: String
    /// Leaf id (episode id / movie content id) offline progress is keyed by.
    let leafContentId: String
    /// e.g. "Play Downloaded (10 Mbps · 2.1 GB)"
    let downloadedLabel: String
    let request: DetailPlayRequest
}

/// Retain the chosen file, tracks and position through source selection and retry alerts.
private struct DetailPlayRequest {
    let contentId: String
    let start: DetailVersionSelection.PageStart
    let pinsVersion: Bool
    let startFromBeginning: Bool
}

private struct ItemDetailPhoneContent: View {
    let contentId: String
    let libraryId: Int?
    var onClose: (() -> Void)? = nil
    var resumeContext: SeriesDetailContext? = nil

    let onResolveSeries: ((SeriesDetailContext) -> Void)?
    let onSeriesSelection: ((SeriesDetailContext) -> Void)?
    let onResolveBook: ((BookDetailContext) -> Void)?
    let onEditionSelection: ((BookDetailContext) -> Void)?

    init(
        contentId: String, libraryId: Int?, onClose: (() -> Void)?, resumeContext: SeriesDetailContext?,
        onResolveSeries: ((SeriesDetailContext) -> Void)?, onSeriesSelection: ((SeriesDetailContext) -> Void)?,
        editionId: String?, onResolveBook: ((BookDetailContext) -> Void)?,
        onEditionSelection: ((BookDetailContext) -> Void)?
    ) {
        self.contentId = contentId
        self.libraryId = libraryId
        self.onClose = onClose
        self.resumeContext = resumeContext
        self.onResolveSeries = onResolveSeries
        self.onSeriesSelection = onSeriesSelection
        self.onResolveBook = onResolveBook
        self.onEditionSelection = onEditionSelection
        // Paint cached content on the first frame, so a warm visit pushes a
        // filled page rather than an empty one that fills in from `.task`.
        let viewModel = ItemDetailViewModel(libraryId: libraryId)
        viewModel.initialResumeSeasonNumber = resumeContext?.seasonNumber
        viewModel.selectedEditionId = editionId
        viewModel.hydrateFromCache(contentId: contentId)
        #if DEBUG
        DetailLoadTrace.mark(.viewInit)
        #endif
        _viewModel = State(initialValue: viewModel)
        _selectedSeriesEpisodeId = State(initialValue: resumeContext?.episodeContentId)
        // As `loadNextUpWatchDetail` will set it for the episode a cached
        // series opens on, so the first frame draws what that load leaves
        // and the page is not built twice before it appears.
        _isLoadingNextUpWatchDetail = State(initialValue: Self.initialNextUpIsLoading(
            viewModel: viewModel, episodeContentId: resumeContext?.episodeContentId, libraryId: libraryId
        ))
    }

    /// Mirrors `playbackEpisode(for:)` and `loadNextUpWatchDetail(for:)`.
    private static func initialNextUpIsLoading(
        viewModel: ItemDetailViewModel,
        episodeContentId: String?,
        libraryId: Int?
    ) -> Bool {
        guard viewModel.detail?.type == "series" else { return false }
        let episodes = viewModel.episodes
        let episode = episodeContentId.flatMap { episodes.row(for: $0) }
            ?? episodes.preferredResumeEpisode()
        guard let episode else { return false }
        let cached: WatchDetail? = ResponseCache.shared.get(
            CacheKey.itemWatchDetail(episode.contentId, libraryId: libraryId)
        )
        return cached == nil
    }

    @State private var viewModel: ItemDetailViewModel
    /// Season and episode routes resolve to their series, so this is the
    /// page theme music looks up the selected season's own set on.
    private var isSeriesPage: Bool { viewModel.detail.map { SiloMediaType.isSeries($0.type) } ?? false }
    /// The title's selector picks; the edition is nil until one is picked,
    /// so the page opens on the last-played cut.
    @State private var selection = DetailPlaybackSelection()
    /// The selected episode's selector picks on a series page.
    @State private var nextUpSelection = DetailPlaybackSelection()
    /// Set when the viewer picks Auto on this visit; the next load reads the
    /// cleared preference from the server.
    @State private var didClearSubtitleOverride = false

    @State private var nextUpWatchDetail: WatchDetail?
    /// Set when the viewer picks Auto for the selected episode, until the
    /// next episode load.
    @State private var didClearNextUpSubtitleOverride = false
    /// Keeps the playback selector's footprint occupied while a newly focused
    /// episode is resolving its files and tracks. The series page renders a
    /// same-size skeleton from this state instead of collapsing the stack.
    @State private var isLoadingNextUpWatchDetail = false
    /// Series pages select episodes in place. Nil means the normal next-up
    /// episode is active; tapping a card pins that episode without pushing a
    /// second detail route.
    @State private var selectedSeriesEpisodeId: String?
    @State private var hasStartedDetailLoad = false
    @State private var isPageVisible = false
    /// Set when this page starts playback, so it only acts on its own return.
    @State private var awaitsPlaybackReturn = false
    /// `PlayerCleanupBarrier` generation of the player this page presented,
    /// so the reload after it closes waits for that player's final write.
    @State private var playerCleanupGeneration: Int?
    @State private var offlinePlayChoice: OfflinePlayChoice?
    @State private var unreachablePlayRequest: DetailPlayRequest?
    @State private var detailScrollState = PhoneDetailScrollState()
    /// The movie or series rating control's open row, draft and Undo toast.
    @State private var ratingController = PhoneRatingController()
    #if os(iOS)
    /// The layout reports when the native toolbar should carry the page actions.
    @State private var isDuoLandscapeCanvas = false
    /// Resolved sidebar width for split chrome (accounts for active book folds).
    @State private var splitSidebarWidth: CGFloat?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var usesDuoPortraitArtwork: Bool {
        guard supportsScrollGlassChrome, viewModel.detail?.isBookPage == false else { return false }
        return PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: PhoneDetailHeroLayout.isPhoneIdiom,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
    }

    private var isPadVideo: Bool {
        guard let detail = viewModel.detail, !detail.isBookPage else { return false }
        return PhoneDetailHeroLayout.isPadVideo(
            itemType: detail.type,
            idiom: UIDevice.current.userInterfaceIdiom,
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac
        )
    }

    /// Keep the iPad navigation bar visible as the window resizes, including
    /// the frame before the landscape canvas reports its preference.
    private var usesSplitSidebar: Bool {
        splitSidebarWidth != nil && !isPadVideo && !isDuoLandscapeCanvas
    }
    #endif
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.locale) private var locale
    #if os(iOS)
    /// The iPhone Duo's status column beside the page, where the TV remote
    /// covers the window and the Remote button moves into the column.
    @State private var statusColumn: StatusColumnLayout?
    private var isBesideStatusColumn: Bool { statusColumn != nil }
    @Environment(SiloControlClient.self) private var siloControl
    @State private var controlRequestBox: ControlRequestBox?
    /// The cast button's in-flight watch-state read. A second tap replaces it.
    @State private var controlResumeLookupTask: Task<Void, Never>?
    @State private var isShowingControlPicker = false
    /// Set when the user picks a TV from the play picker so the remote sheet
    /// opens immediately after the picker sheet finishes dismissing while
    /// connect + handoff are already running in parallel.
    @State private var shouldOpenRemoteAfterPickerDismiss = false

    private var seriesSelection: SeriesDetailContext? {
        guard viewModel.detail?.type == "series" else { return nil }
        return SeriesDetailContext(
            seriesContentId: contentId,
            episodeContentId: selectedSeriesEpisodeId,
            seasonNumber: viewModel.reloadSeasonNumber
        )
    }

    /// The remote itself is presented by the detail's sheet or the root
    /// view, whichever is on top (`ItemDetailRemotePlaybackPresentation`).
    private var isShowingControl: Bool {
        controlRequestBox != nil || isShowingControlPicker || siloControl.isShowingRemoteControl
            || SiloRemoteDevices.shared.showsPicker
    }
    #endif
    @Environment(AppRouter.self) private var router
    @Environment(AudioPlaybackStore.self) private var audioStore

    var body: some View {
        Group {
            // A card seed whose detail failed to load gives way to the error:
            // nothing on it can play until the detail arrives.
            if let error = viewModel.error, viewModel.detail == nil || viewModel.isDetailProvisional {
                ErrorView(state: error, onRetry: { Task { await viewModel.loadDetail(contentId: contentId) } })
            } else if let detail = viewModel.detail {
                content(for: detail)
                    #if os(iOS)
                    .environment(\.detailUsesDuoLandscapeCanvas, isDuoLandscapeCanvas)
                    .environment(\.detailDuoRemoteControl, isDuoLandscapeCanvas ? remoteControl : nil)
                    #endif
                    #if DEBUG
                    .onAppear { DetailLoadTrace.mark(.contentAppear) }
                    #endif
            } else {
                Color.clear
            }
        }
        #if os(iOS)
        // Read on the Group, so the error and loading states, which have no
        // page layout, put it back to false.
        .onPreferenceChange(DetailUsesDuoLandscapeCanvasKey.self) { isDuoLandscapeCanvas = $0 }
        // A rating draft opened in one layout's control is settled before the
        // other layout's control replaces it.
        .onChange(of: isDuoLandscapeCanvas) { _, _ in ratingController.commit() }
        #endif
        #if os(macOS)
        // The Mac's pages share one charcoal canvas, so a loading detail
        // page must not flash black. The page shows its own title, and the
        // toolbar would otherwise fall back to the window's name.
        .siloPageBackground()
        .toolbar(removing: .title)
        #else
        .siloBackground()
        #endif
        #if os(iOS)
        // Detail chrome and selector checks stay monochrome over per-title
        // artwork; the app accent blue looked unrelated to this visual system.
        .tint(.white)
        #endif
        .siloNavigationTitleDisplayMode(.inline)
        .siloNavigationBarBackgroundHidden()
        .descriptionTranslation(viewModel)
        .phoneRatingPage(ratingController, savedScore: RatingScore(server: viewModel.userRating)) { score in
            Task { await viewModel.setRating(score) }
        }
        .onChange(of: viewModel.detail?.contentId) { _, _ in
            // A draft belongs to the title it was started on.
            ratingController.cancel()
        }
        .themeMusic(
            viewModel.detail?.themes,
            seasonContentId: isSeriesPage ? viewModel.themeSeasonContentId : nil,
            // A series page waits for its seasons, so a season that owns a
            // theme never opens on a burst of the series' one.
            isLoading: viewModel.detail == nil || viewModel.isDetailProvisional
                || (isSeriesPage && viewModel.seasons.isEmpty
                    && viewModel.isLoadingSeriesHierarchy)
        )
        .onChange(of: PlaybackConnection.shared.tier) { previousTier, _ in
            reconcileTracksAfterConnectionChange(previousTier: previousTier)
        }
        #if !os(tvOS)
        .task(id: contentId) { await DownloadManager.shared.ensureCapability() }
        #endif
        .task(id: contentId) {
            // Returning from the player restarts this task. Keep the episode
            // and season the page was showing instead of the entry context.
            let isReturning = hasStartedDetailLoad
            hasStartedDetailLoad = true
            didClearSubtitleOverride = false
            selection.versionFileId = nil
            selection.editionId = nil
            selection.audioTrackIndex = nil
            // A subtitle picked in the selector on this visit, Off included,
            // stays when the viewer returns from the player, as on tvOS.
            // `reseedSubtitleOverride` drops it only if the reloaded version
            // no longer has that track.
            if !isReturning || !selection.subtitleWasManuallySelected {
                selection.subtitleTrackIndex = nil
                selection.subtitleWasManuallySelected = false
                selection.subtitleFileId = nil
            }
            if isReturning {
                if let playback = takePlaybackReturn() {
                    await applySeriesPlaybackReturn(playback)
                }
            } else {
                selectedSeriesEpisodeId = resumeContext?.episodeContentId
                viewModel.initialResumeSeasonNumber = resumeContext?.seasonNumber
            }
            detailScrollState.reset()
            // Seed from the painted detail so the selector doesn't show
            // "Auto" while the page reloads, then again from the fresh one.
            seedSubtitleOverrideIfNeeded()
            if let cleanupGeneration = playerCleanupGeneration {
                // Reloading before the closed player's last progress write
                // lands would show the progress and watched state from before it.
                await PlayerCleanupBarrier.waitForCleanup(of: cleanupGeneration)
                // Hidden again before the write landed; the next return waits.
                guard !Task.isCancelled else { return }
                if playerCleanupGeneration == cleanupGeneration {
                    playerCleanupGeneration = nil
                }
            }
            if isReturning {
                // Read after the wait, so a Series return that arrived during
                // it keeps the season it chose.
                viewModel.initialResumeSeasonNumber = viewModel.reloadSeasonNumber
                    ?? viewModel.initialResumeSeasonNumber
            }
            await viewModel.loadDetail(contentId: contentId)
            // A video this page plays comes from the server, so a direct
            // path can be ready by the time Play is pressed. Audiobooks play
            // on the regular path and wake nothing.
            if viewModel.detail?.isBookPage == false { DirectConnections.shared.noteDetailOpened() }
            reseedSubtitleOverride()
        }
        .onAppear {
            #if DEBUG
            DetailLoadTrace.mark(.pageAppear)
            #endif
            isPageVisible = true
            // Coming back from the player (or an extra) resumes a poll that
            // `onDisappear` cancelled — without re-POSTing, since the server
            // already spent the item's weekly slot.
            viewModel.resumeTrailerFetchIfNeeded()
        }
        .onDisappear {
            isPageVisible = false
            #if os(iOS)
            controlResumeLookupTask?.cancel()
            controlResumeLookupTask = nil
            #endif
            viewModel.cancelDetailLoading()
            // The trailer poll isn't owned by `.task`, so it would otherwise
            // keep running (and retaining the view model) after the route
            // pops.
            viewModel.stopTrailerFetch()
            viewModel.stopEpisodePagePrefetch()
        }
        .onChange(of: router.presentedPlayer?.id) { oldValue, newValue in
            // A full-screen player hides this page, and the `.task` above
            // reloads it when it reappears. Reload here only when the page
            // stayed on screen under the player.
            guard oldValue != nil, newValue == nil, let cleanupGeneration = playerCleanupGeneration,
                  isPageVisible else { return }
            playerCleanupGeneration = nil
            Task {
                await PlayerCleanupBarrier.waitForCleanup(of: cleanupGeneration)
                viewModel.initialResumeSeasonNumber = viewModel.reloadSeasonNumber
                    ?? viewModel.initialResumeSeasonNumber
                await viewModel.loadDetail(contentId: contentId)
                // A track picked inside the player persisted server-side and
                // re-seeds the selector, unless the viewer picked one in the
                // selector on this visit; that pick stays, as on tvOS.
                reseedSubtitleOverride()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .seriesPlaybackDidReturn)) { _ in
            // The player can finish tearing down after this page reappears.
            // While the page is hidden, its reappearing task applies the return.
            guard hasStartedDetailLoad, isPageVisible, let playback = takePlaybackReturn() else { return }
            Task { await applySeriesPlaybackReturn(playback) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .collectionItemsDidChange)) { _ in
            guard hasStartedDetailLoad else { return }
            viewModel.reloadItemCollections()
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .metadataItemDidChange)) { note in
            guard hasStartedDetailLoad, let change = note.object as? MetadataItemChangeEvent,
                  change.contentId == contentId || change.seriesId == contentId || change.replacedByContentId == contentId,
                  change.replacement(for: contentId, library: libraryId) == nil else { return }
            Task { await viewModel.reloadAfterCuration(contentId: contentId) }
        }
        #endif
        .alert(
            Text(.detailOfflineChoiceTitle),
            isPresented: Binding(
                get: { offlinePlayChoice != nil },
                set: { if !$0 { offlinePlayChoice = nil } }
            ),
            presenting: offlinePlayChoice
        ) { choice in
            Button(choice.downloadedLabel) {
                playerCleanupGeneration = PlayerCleanupBarrier.beginPlayback()
                router.presentOfflinePlayer(
                    downloadId: choice.downloadId,
                    contentId: choice.leafContentId,
                    startFromBeginning: choice.request.startFromBeginning,
                    resumePosition: choice.request.start.resumePosition
                )
            }
            Button(.detailOfflineChoiceStream) {
                presentStreamingPlayer(choice.request)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { _ in
            Text(.detailOfflineChoiceBody)
        }
        .personalStateNoticeAlert($viewModel.personalStateNotice)
        .alert(
            Text(.detailUnreachableTitle),
            isPresented: Binding(
                get: { unreachablePlayRequest != nil },
                set: { if !$0 { unreachablePlayRequest = nil } }
            ),
            presenting: unreachablePlayRequest
        ) { request in
            // Reachability state can be stale (e.g. the server just came
            // back), so always leave an escape hatch to attempt the stream.
            Button(.detailUnreachableTryAnyway) {
                Task { await ConnectionMonitor.shared.probeServer() }
                presentStreamingPlayer(request)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { _ in
            Text(ConnectionMonitor.shared.isDeviceOnline
                ? LocalizedStringResource.detailUnreachableServerDown
                : .detailUnreachableOffline)
        }
        #if os(iOS)
        // The card draws its own floating controls, which also decide when
        // the navigation bar shows (see `PhoneDetailTopChrome`).
        .overlay(alignment: .top) {
            detailTopControls
        }
        .environment(\.detailIsPadVideo, isPadVideo)
        .environment(\.detailUsesDuoPortraitArtwork, usesDuoPortraitArtwork)
        .onGeometryChange(for: PhoneDetailSplitChromeMetrics.self) { proxy in
            PhoneDetailSplitChromeMetrics.resolve(in: proxy, verticalSizeClass: verticalSizeClass)
        } action: { metrics in
            splitSidebarWidth = metrics.isSplitSidebar ? metrics.sidebarWidth : nil
        }
        .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets)
        } action: { column in
            statusColumn = column
        }
        .sheet(item: $controlRequestBox, onDismiss: {
            router.refitItemDetail()
            if shouldOpenRemoteAfterPickerDismiss {
                shouldOpenRemoteAfterPickerDismiss = false
                if siloControl.errorMessage != nil {
                    siloControl.isShowingRemoteControl = true
                } else {
                    siloControl.showRemoteControl()
                }
            }
        }) { box in
            SiloControlTargetPickerView(
                request: box.request,
                controller: siloControl,
                onStartPlay: { target, request in
                    shouldOpenRemoteAfterPickerDismiss = true
                    siloControl.startPlay(on: target, request: request, presentRemote: false)
                }
            )
        }
        .sheet(isPresented: $isShowingControlPicker, onDismiss: { router.refitItemDetail() }) {
            SiloControlTargetPickerView(request: nil, controller: siloControl)
        }
        // Refitting the detail would discard these, so it waits for them.
        .onChange(of: isShowingControl) { _, showing in
            router.itemDetailShowsControl = showing
        }
        .onChange(of: SiloRemoteDevices.shared.showsPicker) { _, showing in
            if !showing { Task { router.refitItemDetail() } }
        }
        .onChange(of: seriesSelection) { _, selection in
            if let selection { onSeriesSelection?(selection) }
        }
        #endif
    }

    #if os(iOS)
    private var detailTopControls: some View {
        let showsClose = onClose != nil
        let showsBack = !showsClose && !router.itemDetailPath.isEmpty

        return PhoneDetailTopChrome(
            title: scrollTitle,
            isScrollGlassEnabled: supportsScrollGlassChrome,
            scrollState: detailScrollState,
            leadingSystemName: showsClose ? "xmark" : (showsBack ? "chevron.backward" : nil),
            leadingAccessibilityLabel: showsClose
                ? AppLanguage.string(.detailCloseDetails, locale: locale)
                : (showsBack ? AppLanguage.string(.commonBack, locale: locale) : nil),
            onLeadingTap: {
                if let onClose {
                    onClose()
                } else if !router.itemDetailPath.isEmpty {
                    router.itemDetailPath.removeLast()
                }
            },
            trailingSystemName: siloControl.remotePlaybackEngaged
                ? "appletvremote.gen4.fill"
                : "appletvremote.gen4",
            onTrailingTap: handleRemoteControlTap,
            control: siloControl,
            cornerInset: usesSplitSidebar ? PhoneDetailHeroLayout.splitCloseButtonInset : nil,
            pairsTrailingInSplitSidebar: usesSplitSidebar,
            omitsTrailingToolbarItem: isDuoLandscapeCanvas,
            splitSidebarWidth: splitSidebarWidth
        )
    }

    private var remoteControl: DetailRemoteControl {
        DetailRemoteControl(
            systemName: siloControl.remotePlaybackEngaged
                ? "appletvremote.gen4.fill"
                : "appletvremote.gen4",
            controller: siloControl,
            onTap: handleRemoteControlTap
        )
    }

    /// Audiobooks show the same cleaned title as their hero, without the
    /// series prefix and volume locator baked into catalog titles.
    private var scrollTitle: String {
        guard let detail = viewModel.detail else { return "" }
        guard detail.isBookPage else { return detail.title }
        return AudiobookDetailFormatting.cleanTitle(detail.title, seriesName: detail.bookSeriesName)
    }

    /// Phone and iPad alike: without the soft edge, the season chips and other
    /// controls scroll under the floating Close button on an iPad sheet. A
    /// split movie or series page needs none: its content pane starts below
    /// the buttons, and the hero pane beside it never scrolls away.
    private var supportsScrollGlassChrome: Bool {
        guard let detail = viewModel.detail else { return false }
        if SiloMediaType.isMovieLibrary(detail.type) || SiloMediaType.isSeries(detail.type) {
            return !usesSplitSidebar && !isDuoLandscapeCanvas
        }
        return detail.isBookPage && !isDuoLandscapeCanvas
    }

    /// With no TV engaged, movie and episode leaves cast the visible item,
    /// and containers (series, seasons, audiobooks), which have no single
    /// file, open the TV picker. An engaged TV's button is a menu and never
    /// gets here, except for a tap that raced the TV engaging.
    private func handleRemoteControlTap() {
        let action = DetailRemoteControlAction.forTap(
            detail: viewModel.detail,
            isProvisional: viewModel.isDetailProvisional,
            remotePlaybackEngaged: siloControl.remotePlaybackEngaged
        )
        switch action {
        case .playOnTV:
            guard let detail = viewModel.detail else { return }
            // The TV resumes from the request's explicit position, so read
            // the server's current one rather than the page's snapshot, and
            // resolve the file from the same state.
            controlResumeLookupTask?.cancel()
            controlResumeLookupTask = Task {
                let state = await refreshedResumeState(contentId: contentId)
                guard !Task.isCancelled else { return }
                controlResumeLookupTask = nil
                let start = playbackStart(
                    for: detail,
                    startFromBeginning: false,
                    resumePosition: state.resumePosition(cached: detail.userData),
                    watchState: state.userData(cached: detail.userData)
                )
                playOnTV(SiloControlPlaybackRequest(
                    contentId: contentId,
                    fileId: start.fileId,
                    audioTrackIndex: start.audioTrackIndex,
                    subtitleTrackIndex: start.subtitleTrackIndex,
                    startFromBeginning: false,
                    resumePosition: start.resumePosition,
                    pinsVersion: selection.versionFileId != nil
                ))
            }
        case .pickTV:
            isShowingControlPicker = true
        }
    }

    private func playOnTV(_ request: SiloControlPlaybackRequest) {
        if siloControl.remotePlaybackEngaged {
            // Already engaged (or reconnecting) ⇒ cast this item now.
            Task { await siloControl.launchOnEngagedTV(request) }
        } else {
            // No session ⇒ pick a TV, then cast-and-play in one step.
            controlRequestBox = ControlRequestBox(request)
        }
    }
    #endif

    /// A book's page draws one of its audiobooks: what plays, downloads and
    /// is marked finished is that edition, while the favorite and watchlist
    /// belong to the book. An audiobook that is in no book yet, and a card's
    /// seed, draw themselves.
    @ViewBuilder
    private func bookContent(for detail: ItemDetail) -> some View {
        if let context = BookDetailContext(detail: detail), let onResolveBook {
            Color.clear.task(id: context) { onResolveBook(context) }
        } else if let edition = viewModel.shownEdition, let page = detail.audiobookPage(of: edition) {
            let isFinished = viewModel.isFinished(edition)
            audiobookContent(page, editions: editionPicker(of: detail.contentId, shown: edition), isFinished: isFinished) {
                Task { await viewModel.setEditionFinished(!isFinished, editionId: edition.contentId) }
            }
        } else if detail.isAudiobook || viewModel.isDetailProvisional {
            audiobookContent(detail, isFinished: viewModel.isWatched) {
                Task { await viewModel.toggleWatched() }
            }
        } else {
            BookWithoutAudiobookView(title: detail.title)
        }
    }

    private func editionPicker(of bookId: String, shown edition: BookEdition) -> BookEditionPicker {
        viewModel.editionPicker(shown: edition) { editionId in
            viewModel.selectedEditionId = editionId
            onEditionSelection?(BookDetailContext(bookContentId: bookId, editionContentId: editionId))
        }
    }

    private func audiobookContent(
        _ page: ItemDetail, editions: BookEditionPicker? = nil, isFinished: Bool,
        onToggleFinished: @escaping () -> Void
    ) -> some View {
        AudiobookDetailContent(
            detail: page,
            editions: editions,
            libraryId: libraryId,
            isFavorite: viewModel.isFavorite,
            inWatchlist: viewModel.inWatchlist,
            isWatched: isFinished,
            onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
            onToggleWatchlist: { Task { await viewModel.toggleWatchlist() } },
            onToggleWatched: onToggleFinished,
            onPersonTap: { openPerson($0) },
            onNavigateToItem: { router.openRelatedTitle(contentId: $0) },
            scrollState: detailScrollState,
            isProvisional: viewModel.isDetailProvisional,
            seedArtwork: viewModel.seedArtwork,
            belowOverview: { DescriptionTranslationView(viewModel: viewModel) }
        )
    }

    /// The rating control for a loaded movie or series page.
    private var ratingSlot: PhoneRatingSlot? {
        guard viewModel.canRate else { return nil }
        return PhoneRatingSlot(
            score: RatingScore(server: viewModel.userRating),
            isWatched: viewModel.isWatched,
            controller: ratingController
        )
    }

    @ViewBuilder
    private func content(for detail: ItemDetail) -> some View {
        if detail.isBookPage {
            bookContent(for: detail)
                .onChange(of: audioStore.player.completedBookCloseCount) {
                    // The page stays on screen under the audiobook player, so
                    // it shows where the listener stopped once that is saved,
                    // without joining a read that started before the save.
                    guard hasStartedDetailLoad else { return }
                    Task { await viewModel.loadDetail(contentId: contentId, coalescesMetadataRequests: false) }
                }
                // Until then it follows the player, which can stay open
                // under it or in the mini player.
                .onChange(of: audioStore.player.savedPlace, initial: true) { _, place in
                    viewModel.follow(place)
                }
        } else if detail.type == "season" || detail.type == "episode" {
            SeriesDetailResolutionView(detail: detail, onResolve: onResolveSeries) {
                Task { await viewModel.loadDetail(contentId: contentId) }
            }
        } else if detail.type == "series" {
            SeriesDetailContent(
                detail: detail,
                libraryId: viewModel.libraryId,
                isFavorite: viewModel.isFavorite,
                inWatchlist: viewModel.inWatchlist,
                isWatched: viewModel.isWatched,
                itemCollections: viewModel.itemCollections,
                seasons: viewModel.seasons,
                selectedSeason: viewModel.selectedSeason,
                openingSeasonNumber: viewModel.openingSeasonNumber,
                episodes: viewModel.episodes,
                episodeFavoriteStates: viewModel.episodeFavoriteStates,
                episodeWatchlistStates: viewModel.episodeWatchlistStates,
                isLoadingEpisodes: viewModel.isLoadingSeriesHierarchy,
                hierarchyError: viewModel.seriesLoadErrorMessage,
                onRetryHierarchy: { await viewModel.retrySeriesHierarchy() },
                selectedNextUpFileId: nextUpSelection.versionFileId,
                selectedNextUpEditionId: nextUpSelection.editionId,
                selectedNextUpAudioTrackIndex: nextUpSelection.audioTrackIndex,
                selectedNextUpSubtitleTrackIndex: nextUpSelection.subtitleTrackIndex,
                nextUpWatchDetail: nextUpWatchDetail,
                nextUpSubtitleOverrideCleared: didClearNextUpSubtitleOverride,
                isLoadingSelectedEpisodePlayback: isLoadingNextUpWatchDetail,
                selectedEpisodeContentId: playbackEpisode(for: detail)?.contentId,
                onSelectSeason: { season in
                    selectedSeriesEpisodeId = nil
                    Task { await viewModel.selectSeason(season) }
                },
                onPlayEpisode: { id, fileId, startFromBeginning, resumePosition, watchState in
                    awaitsPlaybackReturn = true
                    SeriesPlaybackReturnInbox.discardPending()
                    let usesSelectedEpisodeControls = id == playbackEpisode(for: detail)?.contentId
                    let resumePosition = startFromBeginning ? nil : resumePosition
                    let start = usesSelectedEpisodeControls
                        ? nextUpPlaybackStart(
                            pinnedFileId: fileId,
                            contentId: id,
                            startFromBeginning: startFromBeginning,
                            resumePosition: resumePosition,
                            watchState: watchState
                        ) : .unresolved(resumePosition: resumePosition)
                    presentPlayerFromDetail(
                        contentId: id,
                        start: start,
                        // Only an explicit version pick on this episode pins a file.
                        pinsVersion: usesSelectedEpisodeControls && fileId != nil,
                        startFromBeginning: startFromBeginning
                    )
                },
                refreshResumeState: { id in await refreshedResumeState(contentId: id) },
                onEpisodeTap: { id in
                    // The rail has already completed its native deceleration by
                    // the time it reports a centered card. Publishing this
                    // without a second animation prevents the whole vertical
                    // detail stack from participating in the selection change.
                    selectedSeriesEpisodeId = id
                },
                onSelectNextUpVersion: { selectNextUpVersion($0) },
                onSelectNextUpEdition: { selectNextUpEdition($0) },
                onSelectNextUpAudioTrack: { index in
                    nextUpSelection.audioTrackIndex = sanitizedAudioTrackIndex(
                        for: nextUpWatchDetail,
                        versionFileId: nextUpSelection.versionFileId,
                        candidate: index
                    )
                    DetailPlaybackSelection.persistAudio(
                        prefKey: DetailPlaybackSelection.prefKey(for: nextUpWatchDetail),
                        version: effectiveVersion(for: nextUpWatchDetail, versionFileId: nextUpSelection.versionFileId),
                        requested: index,
                        sanitized: nextUpSelection.audioTrackIndex
                    )
                },
                onSelectNextUpSubtitleTrack: { index in
                    didClearNextUpSubtitleOverride = (index == nil)
                    nextUpSelection.subtitleWasManuallySelected = true
                    nextUpSelection.subtitleTrackIndex = sanitizedSubtitleTrackIndex(
                        for: nextUpWatchDetail,
                        versionFileId: nextUpSelection.versionFileId,
                        candidate: index
                    )
                    DetailPlaybackSelection.persistSubtitle(
                        prefKey: DetailPlaybackSelection.prefKey(for: nextUpWatchDetail),
                        version: effectiveVersion(for: nextUpWatchDetail, versionFileId: nextUpSelection.versionFileId),
                        requested: index,
                        sanitized: nextUpSelection.subtitleTrackIndex
                    )
                },
                onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
                onToggleWatchlist: { Task { await viewModel.toggleWatchlist() } },
                onToggleWatched: { Task { await viewModel.toggleWatched() } },
                isNotInterested: viewModel.isNotInterested,
                onToggleNotInterested: { Task { await viewModel.toggleNotInterested() } },
                onSetSeasonWatched: { season, played in
                    await viewModel.setSeasonWatched(season, played: played)
                },
                onSetEpisodeWatched: { episode, played in
                    await viewModel.setEpisodeWatched(
                        contentId: episode.contentId,
                        played: played,
                        seasonNumber: episode.seasonNumber
                    )
                },
                onSetEpisodeFavorite: { id, isFavorite in
                    await viewModel.setEpisodeFavorite(contentId: id, isFavorite: isFavorite)
                },
                onSetEpisodeWatchlist: { id, inWatchlist in
                    await viewModel.setEpisodeWatchlist(contentId: id, inWatchlist: inWatchlist)
                },
                onPersonTap: { openPerson($0) },
                onNavigateToItem: { router.openRelatedTitle(contentId: $0) },
                onPlayExtra: { id in playExtra(contentId: id) },
                onFindTrailers: { viewModel.startTrailerFetch() },
                trailerStatusMessage: viewModel.trailerFetch.statusMessage,
                isFindingTrailers: viewModel.trailerFetch.isFetching,
                onTrailerStatusShown: { viewModel.trailerFetch.acknowledge() },
                scrollState: detailScrollState,
                isProvisional: viewModel.isDetailProvisional,
                seedArtwork: viewModel.seedArtwork,
                ratingSlot: ratingSlot,
                belowOverview: { DescriptionTranslationView(viewModel: viewModel) }
            )
            .task(id: playbackEpisode(for: detail)?.contentId) {
                await loadNextUpWatchDetail(for: detail)
            }
        } else {
            MovieDetailContent(
                detail: detail,
                isFavorite: viewModel.isFavorite,
                inWatchlist: viewModel.inWatchlist,
                isWatched: viewModel.isWatched,
                boxSet: viewModel.boxSet,
                itemCollections: viewModel.itemCollections,
                selectedVersionFileId: selection.versionFileId,
                selectedEditionId: selection.editionId,
                selectedAudioTrackIndex: selection.audioTrackIndex,
                selectedSubtitleTrackIndex: selection.subtitleTrackIndex,
                subtitleOverrideCleared: didClearSubtitleOverride,
                onPlay: { startFromBeginning, resumePosition, watchState in
                    // Track picks only travel with the file they were made on.
                    let start = playbackStart(
                        for: detail,
                        startFromBeginning: startFromBeginning,
                        resumePosition: startFromBeginning ? nil : resumePosition,
                        watchState: watchState
                    )
                    presentPlayerFromDetail(
                        contentId: contentId,
                        start: start,
                        pinsVersion: selection.versionFileId != nil,
                        startFromBeginning: startFromBeginning
                    )
                },
                refreshResumeState: { await refreshedResumeState(contentId: contentId) },
                onSelectVersion: { selectVersion($0, in: detail) },
                onSelectEdition: { selectEdition($0, in: detail) },
                onSelectAudioTrack: { index in
                    selection.audioTrackIndex = sanitizedAudioTrackIndex(
                        for: detail,
                        versionFileId: selection.versionFileId,
                        candidate: index
                    )
                    DetailPlaybackSelection.persistAudio(
                        prefKey: DetailPlaybackSelection.prefKey(for: detail),
                        version: effectiveVersion(for: detail, versionFileId: selection.versionFileId),
                        requested: index,
                        sanitized: selection.audioTrackIndex
                    )
                },
                onSelectSubtitleTrack: { index in
                    didClearSubtitleOverride = (index == nil)
                    selection.subtitleWasManuallySelected = true
                    selection.subtitleTrackIndex = sanitizedSubtitleTrackIndex(
                        for: detail,
                        versionFileId: selection.versionFileId,
                        candidate: index
                    )
                    selection.subtitleFileId = effectiveVersion(
                        for: detail,
                        versionFileId: selection.versionFileId
                    )?.fileId
                    DetailPlaybackSelection.persistSubtitle(
                        prefKey: DetailPlaybackSelection.prefKey(for: detail),
                        version: effectiveVersion(for: detail, versionFileId: selection.versionFileId),
                        requested: index,
                        sanitized: selection.subtitleTrackIndex
                    )
                },
                onToggleFavorite: { Task { await viewModel.toggleFavorite() } },
                onToggleWatchlist: { Task { await viewModel.toggleWatchlist() } },
                onToggleWatched: { Task { await viewModel.toggleWatched() } },
                isNotInterested: viewModel.isNotInterested,
                onToggleNotInterested: { Task { await viewModel.toggleNotInterested() } },
                onPersonTap: { openPerson($0) },
                onNavigateToItem: { router.openRelatedTitle(contentId: $0) },
                onPlayExtra: { id in playExtra(contentId: id) },
                onFindTrailers: { viewModel.startTrailerFetch() },
                trailerStatusMessage: viewModel.trailerFetch.statusMessage,
                isFindingTrailers: viewModel.trailerFetch.isFetching,
                onTrailerStatusShown: { viewModel.trailerFetch.acknowledge() },
                scrollState: detailScrollState,
                isProvisional: viewModel.isDetailProvisional,
                seedArtwork: viewModel.seedArtwork,
                ratingSlot: ratingSlot,
                belowOverview: { DescriptionTranslationView(viewModel: viewModel) }
            )
        }
    }

    /// Plays a local extra from the start (extras can't be downloaded).
    private func playExtra(contentId: String) {
        presentPlayerFromDetail(contentId: contentId, startFromBeginning: true)
    }

    /// The file and track picks Play sends (`DetailPlaybackSelection.pageStart`).
    private func playbackStart(
        for detail: ItemDetail,
        startFromBeginning: Bool,
        resumePosition: Double?,
        watchState: LeafItemUserData?
    ) -> DetailVersionSelection.PageStart {
        selection.pageStart(
            in: detail,
            startFromBeginning: startFromBeginning,
            resumePosition: resumePosition,
            watchState: watchState,
            quality: detailQuality(for: nil)
        )
    }

    /// The selected episode's start. No file while its files are still
    /// loading, so a quick Play never sends the previous episode's file.
    /// `pinnedFileId` is a version picked for this episode.
    private func nextUpPlaybackStart(
        pinnedFileId: Int?,
        contentId: String,
        startFromBeginning: Bool,
        resumePosition: Double?,
        watchState: LeafItemUserData?
    ) -> DetailVersionSelection.PageStart {
        guard let nextUpWatchDetail, nextUpWatchDetail.contentId == contentId else {
            return .unresolved(resumePosition: resumePosition)
        }
        return nextUpSelection.pageStart(
            in: nextUpWatchDetail,
            pinnedFileId: pinnedFileId,
            startFromBeginning: startFromBeginning,
            resumePosition: resumePosition,
            watchState: watchState,
            quality: detailQuality(for: nil)
        )
    }

    private func selectVersion(_ fileId: Int?, in detail: ItemDetail) {
        selection.selectVersion(fileId, in: detail, quality: detailQuality(for: nil))
    }

    private func selectEdition(_ id: String, in detail: ItemDetail) {
        selection.selectEdition(id, in: detail, quality: detailQuality(for: nil))
    }

    private func selectNextUpEdition(_ id: String) {
        guard let nextUpWatchDetail else {
            nextUpSelection.editionId = id
            nextUpSelection.versionFileId = nil
            return
        }
        nextUpSelection.selectEdition(id, in: nextUpWatchDetail, quality: detailQuality(for: nil))
    }

    private func selectNextUpVersion(_ fileId: Int?) {
        guard let nextUpWatchDetail else {
            nextUpSelection.versionFileId = fileId
            return
        }
        nextUpSelection.selectVersion(fileId, in: nextUpWatchDetail, quality: detailQuality(for: nil))
    }

    private func refreshedResumeState(contentId: String) async -> DetailResumeState {
        await DetailResumeState.current(contentId: contentId, libraryId: libraryId)
    }

    /// The connection changed tier, which can change Auto's file under the
    /// open page. Track picks made on the old file name streams of that file,
    /// so they're dropped and reseeded as on a reload.
    private func reconcileTracksAfterConnectionChange(previousTier: PlaybackNetworkTier) {
        if selection.versionFileId == nil, let detail = viewModel.detail,
           let before = effectiveVersion(for: detail, versionFileId: nil, networkTier: previousTier) {
            // The connection never changes the cut: keep the one shown.
            if selection.editionId == nil {
                selection.editionId = PlaybackEditions.edition(forFileId: before.fileId, in: detail.versions ?? [])?.id
            }
            if before.fileId != effectiveVersion(for: detail, versionFileId: nil)?.fileId {
                selection.audioTrackIndex = nil
                reseedSubtitleOverride()
            }
        }
        if nextUpSelection.versionFileId == nil, let nextUpWatchDetail,
           let before = effectiveVersion(for: nextUpWatchDetail, versionFileId: nil, networkTier: previousTier) {
            if nextUpSelection.editionId == nil {
                nextUpSelection.editionId = PlaybackEditions.edition(forFileId: before.fileId, in: nextUpWatchDetail.versions)?.id
            }
            if before.fileId != effectiveVersion(for: nextUpWatchDetail, versionFileId: nil)?.fileId {
                nextUpSelection.audioTrackIndex = nil
                nextUpSelection.subtitleWasManuallySelected = false
                nextUpSelection.subtitleTrackIndex = DetailPlaybackFormatting.subtitleIndexAfterFileChange(
                    nextUpSelection.subtitleTrackIndex
                ) { launchSubtitleIndex(for: nextUpWatchDetail) }
            }
        }
    }

    /// The quality Auto ranks with: the current connection's, or the one
    /// for `networkTier` when asking what it was before a change.
    private func detailQuality(for networkTier: PlaybackNetworkTier?) -> String {
        networkTier.map { PlayerSettings.shared.preferredQuality(for: $0) }
            ?? PlayerSettings.shared.connectionPreferredQuality
    }

    /// The title's file, in the edition picked on this visit.
    private func effectiveVersion(
        for detail: ItemDetail,
        versionFileId: Int?,
        networkTier: PlaybackNetworkTier? = nil
    ) -> FileVersion? {
        selection.displayVersion(in: detail, versionFileId: versionFileId, quality: detailQuality(for: networkTier))
    }

    /// The selected episode's file, in the edition picked for it.
    private func effectiveVersion(
        for detail: WatchDetail?,
        versionFileId: Int?,
        networkTier: PlaybackNetworkTier? = nil
    ) -> FileVersion? {
        guard let detail else { return nil }
        return nextUpSelection.displayVersion(
            in: detail,
            versionFileId: versionFileId,
            quality: detailQuality(for: networkTier)
        )
    }

    private func sanitizedAudioTrackIndex(for detail: ItemDetail, versionFileId: Int?, candidate: Int?) -> Int? {
        selection.sanitizedAudioTrackIndex(candidate, in: detail, versionFileId: versionFileId, quality: detailQuality(for: nil))
    }

    private func sanitizedAudioTrackIndex(for detail: WatchDetail?, versionFileId: Int?, candidate: Int?) -> Int? {
        guard let detail else { return nil }
        return nextUpSelection.sanitizedAudioTrackIndex(
            candidate, in: detail, versionFileId: versionFileId, quality: detailQuality(for: nil)
        )
    }

    private func sanitizedSubtitleTrackIndex(for detail: ItemDetail, versionFileId: Int?, candidate: Int?) -> Int? {
        selection.sanitizedSubtitleTrackIndex(candidate, in: detail, versionFileId: versionFileId, quality: detailQuality(for: nil))
    }

    private func sanitizedSubtitleTrackIndex(for detail: WatchDetail?, versionFileId: Int?, candidate: Int?) -> Int? {
        guard let detail else { return candidate.flatMap { $0 < 0 ? $0 : nil } }
        return nextUpSelection.sanitizedSubtitleTrackIndex(
            candidate, in: detail, versionFileId: versionFileId, quality: detailQuality(for: nil)
        )
    }

    private func seedSubtitleOverrideIfNeeded() {
        selection.seedSubtitleIfNeeded(in: viewModel.detail, quality: detailQuality(for: nil))
    }

    /// Re-derive the seeded subtitle from the current detail unless the user
    /// picked one on this visit and the reloaded page still shows it: the
    /// same file, which still offers that track.
    private func reseedSubtitleOverride() {
        if selection.subtitleWasManuallySelected {
            guard let detail = viewModel.detail else { return }
            let keepsPick = DetailPlaybackFormatting.keepsManualSubtitlePick(
                selection.subtitleTrackIndex,
                pickedFileId: selection.subtitleFileId,
                reloadedFileId: effectiveVersion(for: detail, versionFileId: selection.versionFileId)?.fileId
            ) { index in
                sanitizedSubtitleTrackIndex(
                    for: detail,
                    versionFileId: selection.versionFileId,
                    candidate: index
                ) != nil
            }
            if keepsPick { return }
            selection.subtitleWasManuallySelected = false
            selection.subtitleFileId = nil
        }
        selection.subtitleTrackIndex = nil
        seedSubtitleOverrideIfNeeded()
    }

    private func nextUpEpisode(for detail: ItemDetail) -> EpisodeListItem? {
        guard detail.type == "series" else { return nil }
        return viewModel.episodes.preferredResumeEpisode()
    }

    private func takePlaybackReturn() -> SeriesPlaybackReturn? {
        guard awaitsPlaybackReturn,
              let playback = SeriesPlaybackReturnInbox.take(seriesContentId: contentId) else { return nil }
        awaitsPlaybackReturn = false
        return playback
    }

    /// Land on the episode after a finished one, or on the same episode after
    /// a partial watch.
    private func applySeriesPlaybackReturn(_ playback: SeriesPlaybackReturn) async {
        guard let episodeId = await viewModel.prepareSeriesPlaybackReturn(playback),
              !Task.isCancelled else { return }
        selectedSeriesEpisodeId = episodeId
    }

    /// The Series page's active episode: the user's card selection, else the
    /// in-progress episode, else the first unwatched one. A route to an
    /// episode a multi-episode video plays (E16 of E15–E16) selects that
    /// video's row, since the season list has no row of its own for it.
    private func playbackEpisode(for detail: ItemDetail) -> EpisodeListItem? {
        if detail.type == "series",
           let selectedSeriesEpisodeId,
           let selected = viewModel.episodes.row(for: selectedSeriesEpisodeId) {
            return selected
        }
        return nextUpEpisode(for: detail)
    }

    private func loadNextUpWatchDetail(for detail: ItemDetail) async {
        didClearNextUpSubtitleOverride = false
        nextUpSelection.subtitleWasManuallySelected = false
        guard let nextUp = playbackEpisode(for: detail) else {
            nextUpWatchDetail = nil
            isLoadingNextUpWatchDetail = false
            nextUpSelection.versionFileId = nil
            nextUpSelection.editionId = nil
            nextUpSelection.audioTrackIndex = nil
            nextUpSelection.subtitleTrackIndex = nil
            return
        }

        let requestedContentId = nextUp.contentId
        let cacheKey = CacheKey.itemWatchDetail(requestedContentId, libraryId: libraryId)
        let cached: WatchDetail? = ResponseCache.shared.get(cacheKey)
        nextUpSelection.versionFileId = nil
        nextUpSelection.editionId = nil
        nextUpSelection.audioTrackIndex = nil
        // A cached episode paints its selectors at once; only a miss shows
        // the skeleton while the request runs.
        nextUpWatchDetail = cached
        nextUpSelection.subtitleTrackIndex = cached.flatMap { launchSubtitleIndex(for: $0) }
        isLoadingNextUpWatchDetail = cached == nil
        let seededSubtitleIndex = nextUpSelection.subtitleTrackIndex

        defer {
            // A cancelled request may finish after the user has already
            // centered another episode. Only the request that still owns the
            // current selection is allowed to remove its skeleton.
            if playbackEpisode(for: detail)?.contentId == requestedContentId {
                isLoadingNextUpWatchDetail = false
            }
        }

        // Identity boundaries and invalidations advance the token, so a
        // response from before either is not cached.
        let writeToken = ResponseCache.shared.writeToken
        do {
            let watchDetail = try await MetadataRequestPool.shared.watchDetail(
                contentId: requestedContentId, libraryId: libraryId
            )
            guard !Task.isCancelled,
                  playbackEpisode(for: detail)?.contentId == requestedContentId else { return }
            ResponseCache.shared.set(watchDetail, for: cacheKey, fetchedAt: writeToken)
            // Keep any pick made on the cached selectors while this ran.
            let isUntouched = nextUpSelection.versionFileId == nil
                && nextUpSelection.editionId == nil
                && nextUpSelection.audioTrackIndex == nil
                && nextUpSelection.subtitleTrackIndex == seededSubtitleIndex
                && !nextUpSelection.subtitleWasManuallySelected
            nextUpWatchDetail = watchDetail
            if isUntouched {
                nextUpSelection.subtitleTrackIndex = launchSubtitleIndex(for: watchDetail)
            }
        } catch {
            guard !Task.isCancelled,
                  playbackEpisode(for: detail)?.contentId == requestedContentId,
                  cached == nil else { return }
            nextUpWatchDetail = nil
        }
    }

    private func launchSubtitleIndex(for watchDetail: WatchDetail) -> Int? {
        nextUpSelection.launchSubtitleIndex(in: watchDetail, quality: detailQuality(for: nil))
    }

    private func openPerson(_ personId: String) {
        if !personId.isEmpty {
            router.navigate(to: .personDetail(personId: personId))
        }
    }

    private func presentPlayerFromDetail(
        contentId: String,
        start: DetailVersionSelection.PageStart = .unresolved(resumePosition: nil),
        pinsVersion: Bool = false,
        startFromBeginning: Bool
    ) {
        let request = DetailPlayRequest(
            contentId: contentId,
            start: start,
            pinsVersion: pinsVersion,
            startFromBeginning: startFromBeginning
        )
        // Starting playback saves an open rating row, as Done does.
        ratingController.commit()
        #if os(iOS)
        // An engaged TV takes the request through the router's interceptor
        // (see `AppRouter.presentPlayer`). Skipping the local-copy choice and
        // the reachability alert is deliberate: a TV can't read the phone's
        // download, and the TV reaches the server on its own link.
        if siloControl.remotePlaybackEngaged {
            presentStreamingPlayer(request)
            return
        }
        #endif

        // A playable local copy exists: pause the tap on a source choice so
        // the user can pick the downloaded file (e.g. a saved 1080p) or the
        // server stream (e.g. the full 4K). The cast branch above never
        // offers this — a cast target can't read the local file.
        if let record = DownloadManager.shared.record(forContentId: contentId),
           record.isPlayableOffline {
            // Server unreachable: streaming can't start, so skip the source
            // choice and play the local copy directly.
            guard ConnectionMonitor.shared.isServerReachable else {
                playerCleanupGeneration = PlayerCleanupBarrier.beginPlayback()
                router.presentOfflinePlayer(
                    downloadId: record.id,
                    contentId: record.leafMediaItemId,
                    startFromBeginning: startFromBeginning,
                    resumePosition: start.resumePosition
                )
                return
            }
            offlinePlayChoice = OfflinePlayChoice(
                downloadId: record.id,
                leafContentId: record.leafMediaItemId,
                downloadedLabel: Self.downloadedOptionLabel(for: record, locale: locale),
                request: request
            )
            return
        }

        // No local copy and the server is known unreachable: surface that
        // here instead of presenting a player that will spin and fail.
        guard ConnectionMonitor.shared.isServerReachable else {
            unreachablePlayRequest = request
            return
        }

        presentStreamingPlayer(request)
    }

    private func presentStreamingPlayer(_ request: DetailPlayRequest) {
        playerCleanupGeneration = PlayerCleanupBarrier.beginPlayback()
        // Pass the artwork URLs we already loaded into the detail view so
        // PlayerViewModel.pushNowPlayingArtwork can publish lock-screen art
        // without re-fetching the catalog item. The hints are best-effort —
        // when the play target differs from the visible detail (e.g. a
        // related episode tap), the player falls back to its own fetch.
        let isOwnDetail = viewModel.detail?.contentId == request.contentId
        router.presentPlayer(
            contentId: request.contentId,
            libraryId: libraryId,
            fileId: request.start.fileId,
            pinsVersion: request.pinsVersion,
            audioTrackIndex: request.start.audioTrackIndex,
            subtitleTrackIndex: request.start.subtitleTrackIndex,
            startFromBeginning: request.startFromBeginning,
            resumePosition: request.start.resumePosition,
            posterURL: isOwnDetail ? viewModel.detail?.posterUrl : nil,
            backdropURL: isOwnDetail ? viewModel.detail?.backdropUrl : nil
        )
    }

    /// Dialog label for the local copy, annotated with its stored quality
    /// and size so the choice against the stream is an informed one.
    private static func downloadedOptionLabel(for record: DownloadRecord, locale: Locale) -> String {
        var parts: [String] = []
        let quality = record.effectiveQuality ?? record.format
        if !quality.isEmpty {
            parts.append(DownloadFormat(rawValue: quality)?.displayName ?? quality.capitalized)
        }
        if record.fileSize > 0 {
            parts.append(LocaleFormat.bytes(record.fileSize, locale: locale))
        }
        return AppLanguage.string(
            parts.isEmpty
                ? .detailPlayDownloaded
                : .detailPlayDownloadedDetails(parts.joined(separator: " · ")),
            locale: locale
        )
    }
}
#endif
