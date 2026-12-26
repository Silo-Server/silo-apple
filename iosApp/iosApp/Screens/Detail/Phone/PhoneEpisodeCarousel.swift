#if !os(tvOS)
import SwiftUI

/// The Series page's episode carousel, including loading and empty states.
struct PhoneEpisodeCarousel: View {
    let episodes: [EpisodeListItem]
    let isLoading: Bool
    let onSelect: (String) -> Void
    var onPlay: ((String) -> Void)? = nil
    var currentContentId: String? = nil
    /// The series' episode labels; "air_date" names episodes by date.
    var episodeLabels: String? = nil
    var selectsCenteredEpisode = false
    var onSetWatched: ((EpisodeListItem, Bool) -> Void)? = nil
    var isUpdatingWatched = false
    var favoriteStates: [String: Bool] = [:]
    var watchlistStates: [String: Bool] = [:]
    var onSetFavorite: ((String, Bool) async -> PersonalStateOutcome)? = nil
    var onSetWatchlist: ((String, Bool) async -> PersonalStateOutcome)? = nil
    /// Asks for an episode's favorite and watchlist state, as its menu opens.
    var onOpenMenu: ((String) -> Void)? = nil
    /// Upcoming and missing episode cards merged into `episodes`, by id.
    var gapEntries: [String: EpisodeGapEntry] = [:]
    var gaps: EpisodeGapsStore? = nil

    /// The last real page height is retained while a new season is loading.
    /// Without this, replacing the carousel with a small spinner collapses the
    /// detail stack and changes the vertical scroll offset under the user's
    /// finger.
    @State private var settledContentHeight: CGFloat = 0

    @Environment(\.detailUsesCenteredColumn) private var detailUsesCenteredColumn
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @Environment(\.statusColumn) private var statusColumn
    #endif

    /// Episodes run down the page where it has room for them: a grid under
    /// a centred column, a list beside the folded iPhone Duo's status
    /// column. Everywhere else, and on a split page's content pane, they
    /// stay on the rail.
    private var stackStyle: PhoneEpisodeStack.Style? {
        if detailUsesCenteredColumn { return .grid }
        #if os(iOS)
        if statusColumn != nil, horizontalSizeClass == .compact { return .list }
        #endif
        return nil
    }

    var body: some View {
        Group {
            if isLoading, episodes.isEmpty {
                PhoneEpisodeRailSkeleton()
            } else if episodes.isEmpty {
                Text(.detailEpisodesEmpty)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, SiloTheme.safePadding)
                    .padding(.vertical, 12)
            } else if let stackStyle {
                PhoneEpisodeStack(
                    style: stackStyle,
                    episodes: episodes,
                    onSelect: onSelect,
                    onPlay: onPlay,
                    currentContentId: currentContentId,
                    episodeLabels: episodeLabels,
                    onSetWatched: onSetWatched,
                    isUpdatingWatched: isUpdatingWatched,
                    favoriteStates: favoriteStates,
                    watchlistStates: watchlistStates,
                    onSetFavorite: onSetFavorite,
                    onSetWatchlist: onSetWatchlist,
                    onOpenMenu: onOpenMenu,
                    gapEntries: gapEntries,
                    gaps: gaps
                )
            } else {
                PhoneEpisodeRail(
                    episodes: episodes,
                    onSelect: onSelect,
                    onPlay: onPlay,
                    currentContentId: currentContentId,
                    episodeLabels: episodeLabels,
                    selectsCenteredEpisode: selectsCenteredEpisode,
                    onSetWatched: onSetWatched,
                    isUpdatingWatched: isUpdatingWatched,
                    favoriteStates: favoriteStates,
                    watchlistStates: watchlistStates,
                    onSetFavorite: onSetFavorite,
                    onSetWatchlist: onSetWatchlist,
                    onOpenMenu: onOpenMenu,
                    gapEntries: gapEntries,
                    gaps: gaps
                )
            }
        }
        .frame(
            minHeight: isLoading && episodes.isEmpty && settledContentHeight > 0
                ? settledContentHeight
                : nil,
            alignment: .top
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            guard !isLoading, !episodes.isEmpty, height > 0 else { return }
            settledContentHeight = height
        }
        .animation(.easeInOut(duration: 0.16), value: isLoading && episodes.isEmpty)
    }
}

#endif
