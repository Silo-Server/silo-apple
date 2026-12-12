import SwiftUI

func calendarEventAccessibilityLabel(_ event: CalendarEvent, locale: Locale) -> String {
    var components = [event.title]
    components.append(contentsOf: [
        event.episodeSubtitle(locale: locale),
        event.episodeTitle,
    ].compactMap { value in
        guard let value, !value.isEmpty else { return nil }
        return value
    })
    if event.type == "movie" {
        components.append(AppLanguage.string(.calendarMovie, locale: locale))
    }
    if let displayAirTime = event.displayAirTime {
        components.append(displayAirTime)
    }
    components.append(contentsOf: event.displayBadges.map { AppLanguage.string($0.label, locale: locale) })
    if event.isWatched {
        components.append(AppLanguage.string(.calendarWatched, locale: locale))
    }
    return components.joined(separator: ", ")
}

/// Poster card for a single calendar event: badge pills, watched check,
/// air-time caption, and an episode subtitle line. Purpose-built rather
/// than wrapping `MediaCard` so badge overlays live inside the tvOS
/// focus-lifted button and scale with the poster.
struct CalendarEventCard: View {
    let event: CalendarEvent
    let action: () -> Void
    /// tvOS-only: parent shelf's focus tracking, so the shelf can route
    /// default focus to a specific card.
    var focusedItemId: FocusState<String?>.Binding? = nil
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    private var cardWidth: CGFloat {
        SiloTheme.posterCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }
    private var cardHeight: CGFloat {
        cardWidth * (SiloTheme.posterCardHeight / SiloTheme.posterCardWidth)
    }

    var body: some View {
        #if os(tvOS)
        FocusableCalendarCard(
            event: event,
            cardWidth: cardWidth,
            action: action,
            focusedItemId: focusedItemId
        ) {
            posterImage
        }
        #else
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                posterImage
                CalendarCardCaption(event: event, cardWidth: cardWidth)
            }
        }
        .buttonStyle(.plain)
        .frame(width: cardWidth)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(calendarEventAccessibilityLabel(event, locale: locale))
        #endif
    }

    // MARK: - Poster

    private var posterImage: some View {
        ZStack {
            AsyncImageView(
                url: event.posterUrl ?? "",
                thumbhash: event.posterThumbhash,
                targetSize: CGSize(width: cardWidth, height: cardHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(event.type)
            )
            .frame(width: cardWidth, height: cardHeight)

            // Badge pills (top-leading) and watched check (top-trailing)
            // share the top edge; the server never sends more than two
            // badges for one event.
            VStack(alignment: .leading, spacing: badgeSpacing) {
                ForEach(event.displayBadges, id: \.rawValue) { badge in
                    CalendarBadgePill(badge: badge)
                }
            }
            .padding(overlayPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if event.isWatched {
                ZStack {
                    Circle()
                        .fill(Color.siloOnSurface)
                        .frame(width: checkBadgeSize, height: checkBadgeSize)
                        .shadow(color: .black.opacity(0.3), radius: 4)
                    Image(systemName: "checkmark")
                        .font(.system(size: checkIconSize, weight: .bold))
                        .foregroundColor(.siloBackground)
                }
                .padding(overlayPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if let time = event.displayAirTime {
                Text(time)
                    .font(.system(size: timeFontSize, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, timePillHorizontalPadding)
                    .padding(.vertical, timePillVerticalPadding)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .padding(overlayPadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
    }

    // MARK: - Metrics

    #if os(tvOS)
    private var badgeSpacing: CGFloat { 8 }
    private var overlayPadding: CGFloat { 12 }
    private var checkBadgeSize: CGFloat { 40 }
    private var checkIconSize: CGFloat { 20 }
    private var timeFontSize: CGFloat { 20 }
    private var timePillHorizontalPadding: CGFloat { 12 }
    private var timePillVerticalPadding: CGFloat { 5 }
    #else
    private var badgeSpacing: CGFloat { 4 }
    private var overlayPadding: CGFloat { 6 }
    private var checkBadgeSize: CGFloat { 20 }
    private var checkIconSize: CGFloat { 10 }
    private var timeFontSize: CGFloat { 10 }
    private var timePillHorizontalPadding: CGFloat { 6 }
    private var timePillVerticalPadding: CGFloat { 2 }
    #endif
}

// MARK: - Badge pill

/// Monochrome editorial pill — white fill, black text — consistent with
/// the app's Plezy mono palette (no accent colors).
private struct CalendarBadgePill: View {
    let badge: CalendarBadge

    var body: some View {
        Text(badge.label)
            .font(.system(size: fontSize, weight: .bold))
            .tracking(0.8)
            .lineLimit(1)
            .foregroundColor(.siloBackground)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(Capsule().fill(Color.siloOnSurface.opacity(0.92)))
    }

    #if os(tvOS)
    private var fontSize: CGFloat { 18 }
    private var horizontalPadding: CGFloat { 12 }
    private var verticalPadding: CGFloat { 5 }
    #else
    private var fontSize: CGFloat { 8 }
    private var horizontalPadding: CGFloat { 6 }
    private var verticalPadding: CGFloat { 2.5 }
    #endif
}

// MARK: - Caption

/// Title + context line under the poster. Reserves two title lines so
/// cards in a shelf stay top-aligned regardless of wrapping.
private struct CalendarCardCaption: View {
    let event: CalendarEvent
    let cardWidth: CGFloat
    var isFocused: Bool = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(event.title)
                .font(.siloCardTitle)
                .foregroundColor(isFocused ? .siloOnSurface : .siloOnSurface.opacity(0.85))
                .lineLimit(2, reservesSpace: true)

            if let subtitle {
                Text(subtitle)
                    .font(.siloCardMetadata)
                    .foregroundColor(.siloSecondaryText)
                    .lineLimit(1)
            }
        }
        .frame(width: cardWidth, alignment: .leading)
    }

    /// "S5 · E14 · Ozymandias" for episodes, "Season 2" for premieres,
    /// "Movie" for film releases — mirrors the web calendar card.
    private var subtitle: String? {
        var parts: [String] = []
        if let episodeSubtitle = event.episodeSubtitle(locale: locale) {
            parts.append(episodeSubtitle)
        }
        if event.type == "episode", let episodeTitle = event.episodeTitle, !episodeTitle.isEmpty {
            parts.append(episodeTitle)
        }
        if event.type == "movie" {
            parts.append(AppLanguage.string(.calendarMovie, locale: locale))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - tvOS focusable wrapper

#if os(tvOS)
/// Mirrors `MediaCard`'s tvOS structure: the poster lives inside a
/// `TVCardOutlineButtonStyle` button (focus lift + outline) and the caption
/// sits outside, brightening when the card is focused.
private struct FocusableCalendarCard<Content: View>: View {
    let event: CalendarEvent
    let cardWidth: CGFloat
    let action: () -> Void
    let focusedItemId: FocusState<String?>.Binding?
    @ViewBuilder var content: () -> Content

    @FocusState private var isFocused: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: action) {
                content()
            }
            .buttonStyle(TVCardOutlineButtonStyle())
            .focused($isFocused)
            .applyShelfFocus(focusedItemId, itemId: event.contentId)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(calendarEventAccessibilityLabel(event, locale: locale))

            CalendarCardCaption(
                event: event,
                cardWidth: cardWidth,
                isFocused: isFocused
            )
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
        .frame(width: cardWidth)
    }
}

private extension View {
    /// Conditionally binds the card to the parent shelf's `@FocusState`
    /// so the shelf's `defaultFocus(... priority: .userInitiated)` can
    /// land focus here. No-op when the shelf doesn't manage focus.
    @ViewBuilder
    func applyShelfFocus(
        _ binding: FocusState<String?>.Binding?,
        itemId: String
    ) -> some View {
        if let binding {
            self.focused(binding, equals: itemId)
        } else {
            self
        }
    }
}
#endif
