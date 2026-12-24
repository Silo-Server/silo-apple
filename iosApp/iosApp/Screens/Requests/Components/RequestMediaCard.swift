import SwiftUI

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
    let onTap: () -> Void
    #if os(tvOS)
    /// Page-level focus state, when a Skyline page seeds and observes focus
    /// (entry, marquee preview). Movement stays with the focus engine.
    private var focusBinding: FocusState<String?>.Binding?
    private var focusId: String?
    #endif
    /// Overrides `RequestsUI.cardWidth` (Skyline rows use dense posters).
    private var widthOverride: CGFloat?
    /// A person's roles on the title, on a line under the caption.
    private var roles: [String] = []
    #if !os(tvOS)
    /// Sends the request from the poster. Apple TV uses `tvCardMenu` instead:
    /// a second focus target per card would double every move.
    private var requestAction: (() -> Void)?
    private var isRequesting = false
    #endif
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    init(result: RequestMediaResult, onTap: @escaping () -> Void) {
        self.title = result.title
        self.year = result.year
        self.posterPath = result.posterPath
        self.progress = RequestProgress(availability: result.availability, request: result.request)
        self.roles = result.roles ?? []
        self.showsStatusInCaption = false
        self.onTap = onTap
    }

    init(record: MediaRequest, onTap: @escaping () -> Void) {
        self.title = record.title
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

    #if !os(tvOS)
    func requestAction(isRequesting: Bool, _ action: (() -> Void)?) -> RequestMediaCard {
        var copy = self
        copy.requestAction = action
        copy.isRequesting = isRequesting
        return copy
    }
    #endif

    private var accessibilityTitle: String {
        var label = title
        if let year, year > 0 { label += ", " + LocaleFormat.integer(year, locale: locale) }
        if let progress { label += ", \(progress.shortLabel)" }
        if let rolesLine { label += ", \(rolesLine)" }
        return label
    }

    private var rolesLine: String? {
        guard !roles.isEmpty else { return nil }
        let language = AppLanguage.language(of: locale)
        return roles.map { AppLanguage.isolated($0, language: language) }.joined(separator: ", ")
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
        Button {
            // The title's page could offer the request that is on its way.
            if !isRequesting { onTap() }
        } label: {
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
        .overlay(alignment: .top) {
            if let requestAction {
                RequestCardButton(title: title, isRequesting: isRequesting, inset: badgeInset, action: requestAction)
                    .frame(width: width, height: height, alignment: .bottom)
            }
        }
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
            if !showsStatusInCaption, !hasRequestButton, let progress {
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

    /// The button takes the badge's place: on a narrow poster they overlap.
    private var hasRequestButton: Bool {
        #if os(tvOS)
        false
        #else
        requestAction != nil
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
            RequestStatusLabel(progress: progress)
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
        if let rolesLine {
            Text(rolesLine)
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

#if !os(tvOS)
/// Request on a card's poster: one tap sends it.
private struct RequestCardButton: View {
    let title: String
    let isRequesting: Bool
    let inset: CGFloat
    let action: () -> Void

    private var label: LocalizedStringResource {
        isRequesting ? .requestsActionRequesting : .requestsActionRequest
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isRequesting {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: "plus").font(.siloSmall.weight(.bold))
                }
                Text(label)
                    .font(.siloSmall.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.62)))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
            .padding(inset)
            #if os(iOS)
            // The pill alone is too small to touch.
            .frame(minHeight: 44, alignment: .bottom)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isRequesting)
        .accessibilityLabel(Text(label) + Text(verbatim: ", " + title))
    }
}
#endif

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
