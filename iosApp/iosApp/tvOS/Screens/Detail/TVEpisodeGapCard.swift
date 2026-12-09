#if os(tvOS)
import SwiftUI

/// An upcoming or missing episode in the Series page's anchored episode
/// rail. Same geometry as the anchored `TVEpisodeCard` (still plus a title
/// line and a metadata line), so the rail's offsets hold. Selecting a missing
/// card requests its season when it can; an upcoming card does nothing.
struct TVEpisodeGapCard: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let store: EpisodeGapsStore
    var episodeLabels: String? = nil
    var baseCardWidth: CGFloat = 480
    var posterSize: CardPosterSize = .standard
    var cardHeightRatio: CGFloat = 9 / 16

    private var cardWidth: CGFloat { baseCardWidth * posterSize.scale }

    var body: some View {
        let requestState = store.requestState(for: gap)
        let title = EpisodeCardCaption.railTitle(for: gap.episode, episodeLabels: episodeLabels, locale: locale)
        Button {
            guard requestState == .requestable else { return }
            Task { await store.request(gap) }
        } label: {
            TVEpisodeGapCardLabel(
                gap: gap,
                title: title,
                requestState: requestState,
                cardWidth: cardWidth,
                stillHeight: cardWidth * cardHeightRatio
            )
        }
        .buttonStyle(TVEpisodeGapButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gap.accessibilityLabel(title: title, locale: locale))
        .accessibilityHint(
            requestState == .requestable
                ? AppLanguage.string(.detailMissingRequestHint(gap.episode.seasonNumber), locale: locale)
                : ""
        )
    }
}

private struct TVEpisodeGapCardLabel: View {
    @Environment(\.locale) private var locale
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let gap: EpisodeGap
    let title: String
    let requestState: EpisodeGapRequestState
    let cardWidth: CGFloat
    let stillHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap) {
            EpisodeGapStill(
                gap: gap, width: cardWidth, height: stillHeight,
                cornerRadius: TVEpisodeGapMetrics.cornerRadius, scale: TVEpisodeGapMetrics.scale
            ) {
                TVEpisodeGapRequestChip(
                    state: requestState,
                    requestableText: AppLanguage.string(
                        isFocused ? .detailMissingRequestSeason(gap.episode.seasonNumber) : .detailMissingRequest,
                        locale: locale
                    ),
                    highlighted: isFocused
                )
                .padding(12)
            }
            .tvFocusRing(isFocused: isFocused, cornerRadius: TVEpisodeGapMetrics.cornerRadius)
            .tvCardLift(isFocused: isFocused)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0), value: isFocused)

            TVEpisodeGapCaption(
                title: title,
                isItalic: gap.kind == .upcoming,
                kind: gap.kind,
                detail: gap.relativeText(locale: locale),
                isFocused: isFocused,
                cardWidth: cardWidth
            )
        }
        .frame(width: cardWidth, alignment: .leading)
    }
}

/// A run of more than three missing episodes. Folded, it is a stack: Select
/// unfolds the run in place, and the long-press menu (or the hero's main
/// button) requests the season. Unfolded, the same slot is a Fold card, and
/// a second Fold card follows the run; Select on either folds it back. One
/// view for both keeps the button, and so the focus, in place.
struct TVEpisodeGapRunCard: View {
    @Environment(\.locale) private var locale
    let stack: EpisodeGapStack
    /// The run's own id, or its end id for the Fold card after the run.
    let cardId: String
    let isUnfolded: Bool
    let store: EpisodeGapsStore
    var baseCardWidth: CGFloat = 480
    var posterSize: CardPosterSize = .standard
    var cardHeightRatio: CGFloat = 9 / 16

    private var cardWidth: CGFloat { baseCardWidth * posterSize.scale }

    var body: some View {
        let requestState = store.requestState(for: stack.first)
        let count = stack.countText(locale: locale)
        Button {
            store.toggleRun(stack.id, from: cardId)
        } label: {
            if isUnfolded {
                TVEpisodeGapFoldLabel(
                    stack: stack, cardWidth: cardWidth, stillHeight: cardWidth * cardHeightRatio
                )
            } else {
                TVEpisodeGapStackLabel(
                    stack: stack,
                    requestState: requestState,
                    cardWidth: cardWidth,
                    stillHeight: cardWidth * cardHeightRatio
                )
            }
        }
        .buttonStyle(TVEpisodeGapButtonStyle())
        .contextMenu {
            if !isUnfolded, requestState == .requestable {
                Button(
                    AppLanguage.string(.detailMissingRequestSeason(stack.seasonNumber), locale: locale),
                    systemImage: "plus"
                ) {
                    Task { await store.request(stack.first) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isUnfolded
                ? "\(AppLanguage.string(.detailMissingFold, locale: locale)), \(count)"
                : "\(count), \(stack.rangeCode(locale: locale))"
        )
        .accessibilityHint(isUnfolded ? "" : AppLanguage.string(.detailMissingShowAll, locale: locale))
    }
}

/// A folded run on Apple TV: the first missing episode's card at full size,
/// lined up with its neighbours, with two thin edges peeking out below it
/// like stacked notifications. The focus ring sits on the front card only;
/// the edges lift with it. They take their height from the gap above the
/// caption, so the row keeps its height.
private struct TVEpisodeGapStackLabel: View {
    @Environment(\.locale) private var locale
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: EpisodeGapStack
    let requestState: EpisodeGapRequestState
    let cardWidth: CGFloat
    let stillHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap - 2 * TVEpisodeGapMetrics.edgeHeight) {
            VStack(spacing: 0) {
                EpisodeGapStill(
                    gap: stack.first, width: cardWidth, height: stillHeight,
                    cornerRadius: TVEpisodeGapMetrics.cornerRadius, scale: TVEpisodeGapMetrics.scale,
                    pillText: stack.countText(locale: locale),
                    pillDetail: stack.airedText(locale: locale),
                    showsOutline: !isFocused
                ) {
                    TVEpisodeGapRequestChip(
                        state: requestState,
                        requestableText: AppLanguage.string(
                            isFocused ? .detailMissingHoldToRequest(stack.seasonNumber) : .detailMissingRequest,
                            locale: locale
                        ),
                        highlighted: false
                    )
                    .padding(12)
                }
                .tvFocusRing(isFocused: isFocused, cornerRadius: TVEpisodeGapMetrics.cornerRadius)

                EpisodeGapStackEdges(width: cardWidth, edgeHeight: TVEpisodeGapMetrics.edgeHeight, lineWidth: 2)
            }
            .frame(width: cardWidth)
            .tvCardLift(isFocused: isFocused)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0), value: isFocused)

            TVEpisodeGapCaption(
                title: stack.rangeCode(locale: locale),
                isItalic: false,
                kind: .missing,
                detail: AppLanguage.string(.detailMissingShowAll, locale: locale),
                isFocused: isFocused,
                cardWidth: cardWidth
            )
        }
        .frame(width: cardWidth, alignment: .leading)
    }
}

private struct TVEpisodeGapFoldLabel: View {
    @Environment(\.locale) private var locale
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: EpisodeGapStack
    let cardWidth: CGFloat
    let stillHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap) {
            EpisodeGapFoldStill(
                stack: stack, width: cardWidth, height: stillHeight,
                cornerRadius: TVEpisodeGapMetrics.cornerRadius, scale: 2.2, isFocused: isFocused
            )
            .tvCardLift(isFocused: isFocused)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0), value: isFocused)

            TVEpisodeGapCaption(
                title: stack.rangeCode(locale: locale),
                isItalic: false,
                kind: .missing,
                detail: nil,
                isFocused: isFocused,
                cardWidth: cardWidth
            )
        }
        .frame(width: cardWidth, alignment: .leading)
    }
}

private enum TVEpisodeGapMetrics {
    static let cornerRadius: CGFloat = 18
    static let scale: CGFloat = 1.6
    /// Each edge peeking out under a folded run's front card.
    static let edgeHeight: CGFloat = 7
}

/// The anchored card's two caption lines: a title, then the tag and a note.
private struct TVEpisodeGapCaption: View {
    let title: String
    let isItalic: Bool
    let kind: EpisodeGapKind
    let detail: String?
    let isFocused: Bool
    let cardWidth: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.lineSpacing) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .italic(isItalic)
                .foregroundStyle(Color.siloOnSurface.opacity(isFocused ? 0.75 : 0.45))
                .lineLimit(1)
                .frame(width: cardWidth, height: TVEpisodeCardCaptionMetrics.anchoredTitleHeight, alignment: .topLeading)
            HStack(spacing: 10) {
                EpisodeGapTag(kind: kind, scale: 1.45)
                if let detail {
                    Text(detail)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(1)
                }
            }
            .frame(width: cardWidth, height: TVEpisodeCardCaptionMetrics.metadataHeight, alignment: .topLeading)
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

/// The Request / Requesting / Requested chip on a missing card's still.
private struct TVEpisodeGapRequestChip: View {
    @Environment(\.locale) private var locale
    let state: EpisodeGapRequestState
    let requestableText: String
    let highlighted: Bool

    @ViewBuilder
    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .requestable:
            chip(systemImage: "plus", text: requestableText, highlighted: highlighted)
        case .pending:
            chip(systemImage: "hourglass", text: AppLanguage.string(.detailMissingRequesting, locale: locale), highlighted: false)
        case .requested:
            chip(systemImage: "checkmark", text: AppLanguage.string(.detailMissingRequested, locale: locale), highlighted: false)
        }
    }

    private func chip(systemImage: String, text: String, highlighted: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .bold))
            Text(text)
        }
        .font(.system(size: 19, weight: .semibold))
        .foregroundStyle(highlighted ? Color.black : Color.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Capsule().fill(highlighted ? Color.white : Color.black.opacity(0.72)))
        .overlay(Capsule().stroke(Color.white.opacity(highlighted ? 0 : 0.2), lineWidth: 1))
        .fixedSize()
    }
}

private struct TVEpisodeGapButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.96 : 1)
            .focusEffectDisabled()
    }
}
#endif
