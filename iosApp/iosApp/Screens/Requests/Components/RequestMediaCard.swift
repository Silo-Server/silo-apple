import SwiftUI

extension MediaRequest {
    var appAttribution: String? {
        guard let requestedByApp, !requestedByApp.isEmpty else { return nil }
        return AppLanguage.string(.siloSyncThirdParty) + " · \u{2068}" + requestedByApp + "\u{2069}"
    }
}

/// TMDB poster card. Uses the media poster layout with request status and
/// request-specific tap routing.
///
/// Two sources render through the same card: TMDB search/discover results
/// (`RequestMediaResult`) and the user's own request records
/// (`MediaRequest`). A record's second caption line is its status (dot +
/// label); a discovery result keeps its year there and shows a small corner
/// badge only when the title is already requested or in the library. Tap
/// routing is owned by the caller via `onTap`; use
/// `AppRouter.openRequestResult(_:)` / `openRequestRecord(_:)` for the
/// standard in-library-vs-request-detail behavior.
struct RequestMediaCard: View {
    let title: String
    let year: Int?
    let posterPath: String?
    let progress: RequestProgress?
    /// Whether the status is the caption (own requests) or a poster badge
    /// (discovery).
    let showsStatusInCaption: Bool
    private var attribution: String?
    let onTap: () -> Void
    #if os(tvOS)
    /// Page-level focus state, when a Skyline page seeds and observes focus
    /// (entry, marquee preview). Movement stays with the focus engine.
    private var focusBinding: FocusState<String?>.Binding?
    private var focusId: String?
    #endif
    /// Overrides `RequestsUI.cardWidth` (Skyline rows use dense posters).
    private var widthOverride: CGFloat?
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    init(result: RequestMediaResult, onTap: @escaping () -> Void) {
        self.title = result.title
        self.year = result.year
        self.posterPath = result.posterPath
        self.progress = RequestProgress(availability: result.availability, request: result.request)
        self.showsStatusInCaption = false
        self.onTap = onTap
    }

    init(record: MediaRequest, onTap: @escaping () -> Void) {
        self.title = record.title
        self.attribution = record.appAttribution
        self.year = record.year
        self.posterPath = record.posterPath
        self.progress = RequestProgress(record: record)
        self.showsStatusInCaption = true
        self.onTap = onTap
    }

    #if os(tvOS)
    func focused(_ binding: FocusState<String?>.Binding, id: String) -> RequestMediaCard {
        var copy = self
        copy.focusBinding = binding
        copy.focusId = id
        return copy
    }
    #endif

    func cardWidth(_ width: CGFloat) -> RequestMediaCard {
        var copy = self
        copy.widthOverride = width
        return copy
    }

    private var accessibilityTitle: String {
        var label = title
        if let year, year > 0 { label += ", " + LocaleFormat.integer(year, locale: locale) }
        if let progress { label += ", \(progress.shortLabel)" }
        if let attribution { label += ", " + attribution }
        return label
    }

    private var width: CGFloat {
        widthOverride ?? RequestsUI.cardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    private var height: CGFloat {
        MediaCardAspect.poster.artworkSize(width: width).height
    }

    var body: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 22) {
            Button(action: onTap) {
                posterImage
            }
            .buttonStyle(TVCardOutlineButtonStyle())
            .modifier(OptionalCardFocus(binding: focusBinding, id: focusId))
            // The caption lives outside the button (so the card style
            // lifts only the poster) — without an explicit label VoiceOver
            // would announce an image-only "Button".
            .accessibilityLabel(accessibilityTitle)

            caption
        }
        .frame(width: width)
        #else
        Button(action: onTap) {
            PosterCardLayout(title: title, width: width) {
                posterImage
            } metadata: {
                metadata
            }
        }
        .buttonStyle(.plain)
        .frame(width: width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        #endif
    }

    private var posterImage: some View {
        Group {
            if let url = RequestImageURL.build(posterPath, size: .poster) {
                AsyncImageView(
                    url: url,
                    targetSize: CGSize(width: width, height: height),
                    contentMode: .fill
                )
            } else {
                posterPlaceholder
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .bottomTrailing) {
            if !showsStatusInCaption, let progress {
                RequestPosterBadge(state: progress.display)
                    .padding(badgeInset)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius))
        #if !os(tvOS)
        .overlay {
            RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius)
                .stroke(SiloTheme.cardBorderColor, lineWidth: SiloTheme.cardBorderWidth)
        }
        #endif
    }

    private var posterPlaceholder: some View {
        ZStack {
            Rectangle().fill(Color.siloSurfaceElevated)
            Text(title)
                .font(.siloCaption)
                .fontWeight(.semibold)
                .foregroundColor(.siloSecondaryText)
                .multilineTextAlignment(.center)
                .padding(12)
        }
        .frame(width: width, height: height)
    }

    #if os(tvOS)
    private var caption: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.siloPosterTitle)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
            metadata
        }
        .frame(width: width, alignment: .leading)
    }
    #endif

    @ViewBuilder
    private var metadata: some View {
        if showsStatusInCaption, let progress {
            VStack(alignment: .leading, spacing: 2) {
                RequestStatusLabel(progress: progress)
                if let attribution {
                    Text(verbatim: attribution).font(.caption).foregroundStyle(Color.siloSecondaryText).lineLimit(1)
                }
            }
        } else if let year, year > 0 {
            Text(LocaleFormat.integer(year, locale: locale))
                #if os(tvOS)
                .font(.siloPosterMetadata)
                #else
                .font(.siloCardMetadata)
                #endif
                .foregroundStyle(Color.siloSecondaryText)
                .lineLimit(1)
        }
    }

    private var badgeInset: CGFloat {
        #if os(tvOS)
        14
        #else
        6
        #endif
    }
}

#if os(tvOS)
private struct OptionalCardFocus: ViewModifier {
    let binding: FocusState<String?>.Binding?
    let id: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let binding, let id {
            content.focused(binding, equals: id)
        } else {
            content
        }
    }
}
#endif

// MARK: - Standard tap routing

extension Route {
    /// The one routing rule for request cards: a card whose chip reads "In
    /// library" opens the real item detail; everything else opens the
    /// request detail, so the user can always see state and reason. That
    /// includes a title in the library with an active request, such as a
    /// series with a request for its missing seasons.
    static func requestDestination(for result: RequestMediaResult) -> Route {
        let state = RequestDisplayState(availability: result.availability, request: result.request)
        if let contentId = state?.libraryItemToOpen(contentId: result.libraryContentId) {
            return .itemDetail(contentId: contentId)
        }
        return .requestDetail(mediaType: result.mediaType, tmdbId: result.tmdbId)
    }

    /// Same rule for the user's own request records.
    static func requestDestination(for record: MediaRequest) -> Route {
        if let contentId = RequestDisplayState(record: record).libraryItemToOpen(contentId: record.libraryContentId) {
            return .itemDetail(contentId: contentId)
        }
        return .requestDetail(mediaType: record.mediaType, tmdbId: record.tmdbId)
    }
}

extension AppRouter {
    @MainActor
    func openRequestResult(_ result: RequestMediaResult) {
        // The card already knows the title and its status: seed the page.
        RequestDetailCache.shared.seed(result)
        navigate(to: .requestDestination(for: result))
    }

    @MainActor
    func openRequestRecord(_ record: MediaRequest) {
        navigate(to: .requestDestination(for: record))
    }
}
