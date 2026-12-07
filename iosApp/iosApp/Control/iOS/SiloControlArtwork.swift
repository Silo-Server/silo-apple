#if os(iOS)
import SwiftUI

/// Resolves poster/backdrop artwork for the TV remote from the `contentId`
/// already present in the control playback state — no wire-protocol field needed.
/// Reuses the same item-detail path (cache → API) the detail screen uses.
@MainActor
@Observable
final class SiloControlArtworkResolver {
    private(set) var posterURL: String?
    private(set) var backdropURL: String?
    /// 2:3 artwork for small tiles. An episode's own poster is its 16:9 still,
    /// so episodes use the series poster when one is available.
    private(set) var tilePosterURL: String?
    /// Natural display aspect ratio for `posterURL ?? backdropURL` (2:3 for
    /// movie posters, 16:9 for episode stills and backdrop fallbacks).
    private(set) var posterAspectRatio: Double = 2.0 / 3.0
    private(set) var resolvedContentId: String?

    func resolve(contentId: String?, keepPreviousWhileLoading: Bool = false) async {
        guard let contentId, !contentId.isEmpty else {
            posterURL = nil
            backdropURL = nil
            tilePosterURL = nil
            posterAspectRatio = 2.0 / 3.0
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
                posterURL = nil
                backdropURL = nil
                tilePosterURL = nil
                posterAspectRatio = 2.0 / 3.0
                resolvedContentId = nil
            }
            do {
                detail = try await SiloAPI.shared.itemDetail(contentId: contentId)
                try Task.checkCancellation()
            } catch {
                // Degrade silently: the remote simply shows the flat background.
                return
            }
        }
        posterURL = detail.posterUrl
        backdropURL = detail.backdropUrl
        tilePosterURL = detail.posterUrl
        posterAspectRatio = SiloControlPendingLaunch.MetadataSeed.aspectRatio(for: detail)

        let seriesPoster = await seriesPosterURL(for: detail)
        // Marked resolved only once the series lookup finishes, so an
        // interrupted lookup runs again when the task restarts.
        guard !Task.isCancelled else { return }
        if let seriesPoster { tilePosterURL = seriesPoster }
        resolvedContentId = contentId
    }

    private func seriesPosterURL(for detail: ItemDetail) async -> String? {
        guard SiloMediaType.isEpisode(detail.type) else { return nil }
        if let poster = detail.seriesPosterUrl, !poster.isEmpty { return poster }
        guard let seriesId = detail.seriesId, !seriesId.isEmpty else { return nil }
        let key = CacheKey.itemDetail(seriesId)
        let series: ItemDetail
        if let cached: ItemDetail = ResponseCache.shared.get(key) {
            series = cached
        } else {
            let writeToken = ResponseCache.shared.writeToken
            guard let fetched = try? await MetadataRequestPool.shared.itemDetail(contentId: seriesId) else {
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
    var isTransitioning: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.siloBackground
            if let urlString, !urlString.isEmpty {
                AsyncImageView(url: urlString, contentMode: .fill, placeholderStyle: .clear)
                    .id(urlString)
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
