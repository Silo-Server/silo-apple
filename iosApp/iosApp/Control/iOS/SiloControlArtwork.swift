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
    /// Natural display aspect ratio for `posterURL ?? backdropURL` (2:3 for
    /// movie posters, 16:9 for episode stills and backdrop fallbacks).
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

    func resolve(contentId: String?, keepPreviousWhileLoading: Bool = false) async {
        resolveGeneration &+= 1
        let generation = resolveGeneration
        let normalizedId = contentId?.isEmpty == false ? contentId : nil
        requestedContentId = normalizedId
        let capturedServerId = ServerRegistry.shared.activeServer?.id
        let capturedProfileId = ServerRegistry.shared.activeProfileId

        func isStillCurrent() -> Bool {
            !Task.isCancelled
                && resolveGeneration == generation
                && requestedContentId == normalizedId
                && ServerRegistry.shared.activeServer?.id == capturedServerId
                && ServerRegistry.shared.activeProfileId == capturedProfileId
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
            if !keepPreviousWhileLoading {
                // Drop the previous title's artwork while this one loads.
                posterSlot = nil
                backdropSlot = nil
                tilePosterSlot = nil
                posterAspectRatio = 2.0 / 3.0
                artworkContentId = nil
                resolvedContentId = nil
            }
            do {
                detail = try await SiloAPI.shared.itemDetail(contentId: contentId)
                guard isStillCurrent() else { return }
            } catch {
                // Degrade silently: the remote simply shows the flat background.
                return
            }
        }
        guard isStillCurrent() else { return }
        let seed = SiloControlPendingLaunch.MetadataSeed.from(detail)
        // Drop any prior `resolvedContentId` (kept when `keepPreviousWhileLoading`
        // was true) as soon as incoming slots replace it, so returning to the
        // previous item while the series-poster lookup is in flight reloads it.
        resolvedContentId = nil
        posterSlot = seed.posterSlot
        backdropSlot = seed.backdropSlot
        tilePosterSlot = seed.tilePosterSlot
        posterAspectRatio = seed.posterAspectRatio
        artworkContentId = contentId

        let seriesPoster = await seriesPosterURL(for: detail, isCurrent: isStillCurrent)
        // Marked resolved only once the series lookup finishes, so an
        // interrupted lookup runs again when the task restarts.
        guard isStillCurrent() else { return }
        if let seriesPoster {
            let isEpisode = SiloMediaType.isEpisode(detail.type)
            let watchState: EpisodeWatchState? = isEpisode
                ? EpisodeWatchState(detail.userData, playedOverride: detail.userData?.played ?? detail.userState?.played)
                : nil
            tilePosterSlot = SiloControlArtworkSlot(
                url: seriesPoster,
                isEpisode: isEpisode,
                watchState: watchState,
                isEpisodeStill: false
            )
        }
        resolvedContentId = contentId
    }

    private func seriesPosterURL(
        for detail: ItemDetail,
        isCurrent: () -> Bool
    ) async -> String? {
        guard SiloMediaType.isEpisode(detail.type) else { return nil }
        if let poster = detail.seriesPosterUrl, !poster.isEmpty { return poster }
        guard let seriesId = detail.seriesId, !seriesId.isEmpty else { return nil }
        let key = CacheKey.itemDetail(seriesId)
        let series: ItemDetail
        if let cached: ItemDetail = ResponseCache.shared.get(key) {
            series = cached
        } else {
            let writeToken = ResponseCache.shared.writeToken
            guard let fetched = try? await MetadataRequestPool.shared.itemDetail(contentId: seriesId),
                  isCurrent() else {
                return nil
            }
            ResponseCache.shared.set(fetched, for: key, fetchedAt: writeToken)
            series = fetched
        }
        guard let poster = series.posterUrl, !poster.isEmpty else { return nil }
        return poster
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
