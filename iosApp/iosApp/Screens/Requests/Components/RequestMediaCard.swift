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
    /// `nil` for a card that opens nothing: on iPhone, iPad and Mac it is not
    /// a button then. Apple TV keeps it focusable so the grid still moves.
    let onTap: (() -> Void)?
    #if os(tvOS)
    /// Page-level focus state, when a Skyline page seeds and observes focus
    /// (entry, marquee preview). Movement stays with the focus engine.
    private var focusBinding: FocusState<String?>.Binding?
    private var focusId: String?
    #endif
    /// Overrides `RequestsUI.cardWidth` (Skyline rows use dense posters).
    private var widthOverride: CGFloat?
    /// A line under the caption, such as a person's roles on the title.
    private var detail: String?
    /// One-tap Request, offered while the title is requestable.
    private var requestAction: (() -> Void)?
    private var isRequesting = false
    /// Set by `requestAction(_:isRequesting:)`, even with no action, so the
    /// Apple TV card keeps one view identity (and its focus) as its action
    /// comes and goes. Cards that never offer Request get no menu at all.
    private var offersRequestMenu = false
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    init(result: RequestMediaResult, onTap: @escaping () -> Void) {
        self.init(
            result: result,
            progress: RequestProgress(availability: result.availability, request: result.request),
            onTap: onTap
        )
    }

    /// A discovery result whose poster badge the caller decides.
    init(result: RequestMediaResult, progress: RequestProgress?, onTap: (() -> Void)?) {
        self.title = result.title
        self.year = result.year
        self.posterPath = result.posterPath
        self.progress = progress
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

    func detail(_ text: String?) -> RequestMediaCard {
        var copy = self
        copy.detail = text
        return copy
    }

    /// Offers Request on the card: a button on the poster on iPhone, iPad and
    /// Mac, and the long-press menu on Apple TV, where a second focus target
    /// per card would double every move through the grid. `nil` offers none.
    func requestAction(_ action: (() -> Void)?, isRequesting: Bool) -> RequestMediaCard {
        var copy = self
        copy.requestAction = action
        copy.isRequesting = isRequesting
        copy.offersRequestMenu = true
        return copy
    }

    private var accessibilityTitle: String {
        var label = title
        if let year, year > 0 { label += ", " + LocaleFormat.integer(year, locale: locale) }
        if let progress { label += ", \(progress.shortLabel)" }
        if let detail { label += ", " + detail }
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
            Button(action: onTap ?? {}) {
                posterImage
            }
            .buttonStyle(TVCardOutlineButtonStyle())
            .modifier(OptionalCardFocus(binding: focusBinding, id: focusId))
            // The caption lives outside the button (so the card style
            // lifts only the poster) — without an explicit label VoiceOver
            // would announce an image-only "Button".
            .accessibilityLabel(accessibilityTitle)
            .modifier(RequestContextMenu(
                isAttached: offersRequestMenu, action: requestAction, isRequesting: isRequesting
            ))

            caption
        }
        .frame(width: width)
        #else
        Group {
            if let onTap {
                Button(action: onTap) { posterCard }
                    .buttonStyle(.plain)
            } else {
                posterCard
            }
        }
        .frame(width: width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        .overlay(alignment: .top) {
            if let requestAction {
                RequestCardActionButton(
                    title: title, isRequesting: isRequesting, inset: badgeInset, action: requestAction
                )
                .frame(width: width, height: height, alignment: .bottom)
            }
        }
        #endif
    }

    #if !os(tvOS)
    private var posterCard: some View {
        PosterCardLayout(title: title, width: width) {
            posterImage
        } metadata: {
            metadata
        }
    }
    #endif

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
            if !showsStatusInCaption, !showsRequestButton, let progress {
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
        if let detail {
            Text(detail)
                #if os(tvOS)
                .font(.siloPosterMetadata)
                #else
                .font(.siloCardMetadata)
                #endif
                .foregroundStyle(Color.siloSecondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    /// The poster's Request button (iPhone, iPad and Mac). It takes the
    /// badge's place: on a narrow poster the two would overlap, and a title
    /// offering Request again (declined, failed) says so with the button.
    private var showsRequestButton: Bool {
        #if os(tvOS)
        false
        #else
        requestAction != nil
        #endif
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
/// The Request button on a card's poster: one tap sends the request.
private struct RequestCardActionButton: View {
    /// The card's title, so VoiceOver says which title the button requests.
    let title: String
    let isRequesting: Bool
    /// Space between the pill and the poster's edges.
    let inset: CGFloat
    let action: () -> Void

    private var actionKey: LocalizedStringResource {
        isRequesting ? .requestsActionRequesting : .requestsActionRequest
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isRequesting {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "plus")
                        .font(.siloSmall.weight(.bold))
                }
                Text(actionKey)
                    .font(.siloSmall.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.black.opacity(0.62)))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
            #if os(iOS)
            // The pill alone is too small to touch: taps count from the
            // poster's bottom edge up to 44 pt, and the pill stays put.
            .padding(inset)
            .frame(minHeight: 44, alignment: .bottom)
            .contentShape(Rectangle())
            #else
            .contentShape(Capsule())
            .padding(inset)
            #endif
        }
        .buttonStyle(.plain)
        .disabled(isRequesting)
        // Joined like the card's own label, so no new string is needed.
        .accessibilityLabel(Text(actionKey) + Text(verbatim: ", " + title))
    }
}
#endif

#if os(tvOS)
/// The long-press Request on Apple TV, attached only to cards that offer it.
private struct RequestContextMenu: ViewModifier {
    let isAttached: Bool
    let action: (() -> Void)?
    let isRequesting: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isAttached {
            content.contextMenu {
                if let action {
                    Button(action: action) {
                        Label(.requestsActionRequest, systemImage: "plus")
                    }
                    .disabled(isRequesting)
                }
            }
        } else {
            content
        }
    }
}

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
