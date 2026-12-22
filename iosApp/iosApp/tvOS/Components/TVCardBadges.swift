#if os(tvOS)
import SwiftUI

/// Images of cards' badge layers, drawn before the cards are on screen.
///
/// Laying out one card's badges takes a few milliseconds, and moving down a
/// page brings in a row of about eight cards in a single frame. On an older
/// Apple TV that was the longest pause of the move. Rows about to come into
/// view have theirs drawn here first, one card at a time between frames, and
/// the card then shows a single image.
///
/// A card whose image isn't ready draws its badges live, so nothing waits on
/// this and nothing looks different. Badges with uploaded images, and every
/// badge while Bold Text is on, are always live: `ImageRenderer` has neither.
@MainActor
final class TVCardBadges {
    static let shared = TVCardBadges()

    /// Everything a badge layer is drawn from.
    struct Key: Hashable {
        let data: OverlayData?
        let played: Bool
        let episodesLeft: Int?
        let prefs: CardOverlayPrefs
        let variant: CardOverlays.Variant
        let hasProgressBar: Bool
        let width: CGFloat
        let height: CGFloat
        let posterSize: CardPosterSize
        let scale: CGFloat
        let locale: Locale

        @MainActor var overlays: CardOverlays {
            CardOverlays(
                data: data,
                played: played,
                episodesLeft: episodesLeft,
                prefs: prefs,
                variant: variant,
                hasProgressBar: hasProgressBar
            )
        }
    }

    private final class CacheKey: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.key == key }
    }

    /// About the cards of five rows at 4K. Older layers are drawn again.
    private static let memoryLimit = 48 << 20
    /// More than two rows ahead is no longer where the viewer is going.
    private static let waitingLimit = 40

    private let images = NSCache<CacheKey, UIImage>()
    private var waiting: [Key] = []
    private var drawing: Task<Void, Never>?

    private init() { images.totalCostLimit = Self.memoryLimit }

    func image(for key: Key) -> UIImage? {
        guard !UIAccessibility.isBoldTextEnabled else { return nil }
        return images.object(forKey: CacheKey(key))
    }

    /// Draws the layers that aren't ready yet, in order, between frames.
    func prepare(_ keys: [Key]) {
        guard !UIAccessibility.isBoldTextEnabled else { return }
        for key in keys where !waiting.contains(key) && image(for: key) == nil && !key.overlays.isEmpty {
            waiting.append(key)
        }
        waiting.removeFirst(max(0, waiting.count - Self.waitingLimit))
        guard drawing == nil, !waiting.isEmpty else { return }
        drawing = Task(priority: .utility) {
            while !waiting.isEmpty {
                draw(waiting.removeFirst())
                try? await Task.sleep(for: .milliseconds(16))
            }
            drawing = nil
        }
    }

    /// The layers the cards for `items` show in a row of `layout`, before the
    /// viewer changes anything from their menus.
    func prepare(
        _ items: some Sequence<SectionItem>,
        layout: MediaRowLayout,
        size: CGSize,
        scale: CGFloat,
        locale: Locale
    ) {
        let store = OverlayPrefsStore.shared
        guard !store.prefs.drawsUploadedImages(from: store.images) else { return }
        let posterSize = UICustomizationPreferences.shared.cardPresentation.posterSize
        prepare(items.map { item in
            Key(
                data: store.enabled ? OverlayData.from(item) : nil,
                played: item.userState?.played == true,
                episodesLeft: layout == .thumbnail ? nil : item.userState?.episodesLeft,
                prefs: store.prefs,
                variant: layout == .thumbnail ? .wide : .poster,
                hasProgressBar: false,
                width: size.width,
                height: size.height,
                posterSize: posterSize,
                scale: scale,
                locale: locale
            )
        })
    }

    private func draw(_ key: Key) {
        // Thumbnail badges are drawn at the current Poster Size, and labels in
        // the current app language. A layer queued before either changed is no
        // longer wanted, and would be saved wrong.
        guard key.posterSize == UICustomizationPreferences.shared.cardPresentation.posterSize,
              key.locale == AppLanguagePreferences.shared.locale else { return }
        let renderer = ImageRenderer(
            content: key.overlays.layers
                .frame(width: key.width, height: key.height)
                .environment(\.locale, key.locale)
        )
        renderer.scale = key.scale
        guard let image = renderer.uiImage, let bitmap = image.cgImage else { return }
        images.setObject(image, forKey: CacheKey(key), cost: bitmap.bytesPerRow * bitmap.height)
    }
}

/// A card's badge layer: its prepared image, or the badges themselves.
///
/// A card that starts with live badges keeps them until it is next rebuilt.
/// They're flattened, so a frame costs the same either way, and the work of
/// laying them out is already done.
struct TVCardBadgeLayer: View {
    let overlays: CardOverlays
    let size: CGSize

    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let key = TVCardBadges.Key(
            data: overlays.data,
            played: overlays.played,
            episodesLeft: overlays.episodesLeft,
            prefs: overlays.prefs,
            variant: overlays.variant,
            hasProgressBar: overlays.hasProgressBar,
            width: size.width,
            height: size.height,
            posterSize: UICustomizationPreferences.shared.cardPresentation.posterSize,
            scale: displayScale,
            locale: locale
        )
        if let image = TVCardBadges.shared.image(for: key) {
            Image(uiImage: image)
        } else {
            overlays.layers
                // As separate layers, each badge's shadow is another offscreen
                // pass in every frame, for every card on screen.
                .drawingGroup()
                .onChange(of: key, initial: true) { _, key in TVCardBadges.shared.prepare([key]) }
        }
    }
}
#endif
