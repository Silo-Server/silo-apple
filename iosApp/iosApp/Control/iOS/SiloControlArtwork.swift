#if os(iOS)
import SwiftUI

/// Resolves poster/backdrop artwork for the TV remote from the `contentId`
/// already present in the control playback state — no wire-protocol field needed.
/// Reuses the same item-detail path (cache → API) the detail screen uses.
@MainActor
@Observable
final class SiloControlArtworkResolver {
    private(set) var posterSlot: SiloControlArtworkSlot?
    private(set) var backdropSlot: SiloControlArtworkSlot?
    /// 2:3 artwork for small tiles. An episode's own poster is its 16:9 still,
    /// so episodes use the series poster when one is available.
    private(set) var tilePosterSlot: SiloControlArtworkSlot?
    var posterURL: String? { posterSlot?.url }
    var backdropURL: String? { backdropSlot?.url }
    var tilePosterURL: String? { tilePosterSlot?.url }
    /// Natural display aspect ratio for the remote's foreground artwork (2:3
    /// for movie posters, 16:9 for episodes and backdrop fallbacks).
    private(set) var posterAspectRatio: Double = 2.0 / 3.0
    /// The `contentId` whose `posterSlot`/`backdropSlot`/`tilePosterSlot` are
    /// currently loaded (updated as soon as item detail resolves, before the
    /// optional series-poster upgrade finishes).
    private(set) var artworkContentId: String?
    /// Set once both item detail and the optional series-poster lookup finish,
    /// so an interrupted lookup runs again when the task restarts.
    private(set) var resolvedContentId: String?
    /// Tracked independently of `resolvedContentId` and bumped on every call
    /// so returning to a retained item always invalidates any superseded load.
    private var requestedContentId: String?
    private var resolveGeneration: Int = 0

    func resolve(contentId: String?) async {
        resolveGeneration &+= 1
        let generation = resolveGeneration
        let normalizedId = contentId?.isEmpty == false ? contentId : nil
        requestedContentId = normalizedId
        let capturedServerId = ServerRegistry.shared.activeServer?.id
        let capturedAccountId = AuthService.shared.accountID
        let capturedOwner = TokenStore.shared.ownerSnapshot
        let capturedCacheToken = ResponseCache.shared.writeToken
        let detailKey = normalizedId.map { CacheKey.itemDetail($0) }

        func isStillCurrent() -> Bool {
            !Task.isCancelled
                && resolveGeneration == generation
                && requestedContentId == normalizedId
                && ServerRegistry.shared.activeServer?.id == capturedServerId
                && AuthService.shared.accountID == capturedAccountId
                && TokenStore.shared.ownerSnapshot == capturedOwner
                && detailKey.map { !ResponseCache.shared.wasInvalidated($0, after: capturedCacheToken) } != false
        }

        guard let contentId = normalizedId else {
            posterSlot = nil
            backdropSlot = nil
            tilePosterSlot = nil
            posterAspectRatio = 2.0 / 3.0
            artworkContentId = nil
            resolvedContentId = nil
            return
        }
        guard contentId != resolvedContentId else { return }

        let detail: ItemDetail
        if let cached: ItemDetail = ResponseCache.shared.get(CacheKey.itemDetail(contentId)) {
            detail = cached
        } else {
            // Drop the previous title's artwork while this one loads.
            posterSlot = nil
            backdropSlot = nil
            tilePosterSlot = nil
            posterAspectRatio = 2.0 / 3.0
            artworkContentId = nil
            resolvedContentId = nil
            do {
                detail = try await SiloAPI.shared.itemDetail(contentId: contentId)
                guard isStillCurrent() else { return }
            } catch {
                // Degrade silently: the remote simply shows the flat background.
                return
            }
        }
        guard isStillCurrent() else { return }
        let isEpisode = SiloMediaType.isEpisode(detail.type)
        let cachedSeries: ItemDetail? = if isEpisode, let seriesId = detail.seriesId, !seriesId.isEmpty {
            ResponseCache.shared.get(CacheKey.itemDetail(seriesId))
        } else {
            nil
        }
        let seed = SiloControlPendingLaunch.MetadataSeed.from(
            detail,
            seriesPosterURL: cachedSeries?.posterUrl,
            seriesBackdropURL: cachedSeries?.backdropUrl
        )
        resolvedContentId = nil
        posterSlot = seed.posterSlot
        backdropSlot = seed.backdropSlot
        tilePosterSlot = seed.tilePosterSlot
        posterAspectRatio = seed.posterAspectRatio
        artworkContentId = contentId

        let needsSeriesPoster = isEpisode
            && detail.seriesPosterUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            && cachedSeries?.posterUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        let needsSeriesBackdrop = isEpisode && seed.backdropSlot?.isEpisodeStill != false
        if cachedSeries == nil, needsSeriesPoster || needsSeriesBackdrop {
            switch await fetchSeriesDetail(for: detail, isCurrent: isStillCurrent) {
            case .loaded(let series):
                // Marked resolved only once the series lookup finishes, so an
                // interrupted lookup runs again when the task restarts.
                guard isStillCurrent() else { return }
                let watchState = EpisodeWatchState(
                    detail.userData,
                    playedOverride: detail.userData?.played ?? detail.userState?.played
                )
                if needsSeriesPoster,
                   let seriesPoster = series.posterUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !seriesPoster.isEmpty {
                    tilePosterSlot = SiloControlArtworkSlot(
                        url: seriesPoster,
                        isEpisode: true,
                        watchState: watchState,
                        isEpisodeStill: false
                    )
                }
                if needsSeriesBackdrop,
                   let seriesBackdrop = series.backdropUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !seriesBackdrop.isEmpty {
                    backdropSlot = SiloControlArtworkSlot(
                        url: seriesBackdrop,
                        isEpisode: true,
                        watchState: watchState,
                        isEpisodeStill: false
                    )
                    posterAspectRatio = 16.0 / 9.0
                }
            case .invalidated:
                // Leave `resolvedContentId` unset so a subsequent resolve re-reads
                // fresh series artwork rather than locking onto pre-invalidation data.
                return
            case .unavailable:
                break
            }
        }
        guard isStillCurrent() else { return }
        resolvedContentId = contentId
    }

    private enum SeriesDetailFetchResult {
        case loaded(ItemDetail)
        case invalidated
        case unavailable
    }

    private func fetchSeriesDetail(
        for detail: ItemDetail,
        isCurrent: () -> Bool
    ) async -> SeriesDetailFetchResult {
        guard let seriesId = detail.seriesId, !seriesId.isEmpty else { return .unavailable }
        let key = CacheKey.itemDetail(seriesId)
        for _ in 0..<2 {
            if let cached: ItemDetail = ResponseCache.shared.get(key) {
                return .loaded(cached)
            }
            let writeToken = ResponseCache.shared.writeToken
            let invalidationToken = ResponseCache.shared.invalidationToken(for: key)
            guard let fetched = try? await MetadataRequestPool.shared.itemDetail(
                contentId: seriesId,
                freshnessDiscriminator: "remote-series:\(invalidationToken)"
            ), isCurrent() else {
                return .unavailable
            }
            if ResponseCache.shared.wasInvalidated(key, after: writeToken) {
                // Retry once with the post-invalidation token so the active
                // episode gets fresh series artwork instead of stalling stale.
                continue
            }
            ResponseCache.shared.set(fetched, for: key, fetchedAt: writeToken)
            return .loaded(fetched)
        }
        return .invalidated
    }
}

/// Full-bleed blurred-artwork backdrop behind the now-playing content.
/// Falls back to flat OLED black when no artwork is available. Crossfades
/// smoothly when switching titles and adds a soft ambient glow while a launch
/// or switch is in flight.
struct SiloControlArtworkBackground: View {
    let urlString: String?
    var hidesSpoiler: Bool = false
    var isTransitioning: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.siloBackground
            if let urlString, !urlString.isEmpty {
                AsyncImageView(url: urlString, contentMode: .fill, placeholderStyle: .clear)
                    .id(urlString)
                    .episodeSpoilerBlur(hidesSpoiler)
                    .blur(radius: 40)
                    .opacity(0.45)
                    .clipped()
                    .transition(.opacity)
            }
            Color.siloBackground.opacity(0.55)
            if isTransitioning {
                ambientGlow
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: urlString)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: isTransitioning)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var ambientGlow: some View {
        if reduceMotion {
            RadialGradient(
                colors: [Color.siloPrimary.opacity(0.16), .clear],
                center: .top,
                startRadius: 20,
                endRadius: 420
            )
        } else {
            TimelineView(.animation) { context in
                let pulse = 0.5 + 0.5 * sin(context.date.timeIntervalSinceReferenceDate * 2.2)
                RadialGradient(
                    colors: [Color.siloPrimary.opacity(0.12 + 0.12 * pulse), .clear],
                    center: .top,
                    startRadius: 20,
                    endRadius: 420
                )
            }
        }
    }
}
#endif
