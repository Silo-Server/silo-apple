#if os(tvOS)
import SwiftUI

/// An upcoming or missing episode in the Series page's anchored episode
/// rail. Same geometry as the anchored `TVEpisodeCard` (still plus a title
/// line and a metadata line), so the rail's offsets hold. Selecting a missing
/// card requests its season when it can, or follows (or stops following)
/// someone else's request for it; an upcoming card does nothing.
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
            switch requestState {
            case .requestable: Task { await store.request(gap) }
            case .notifyMe, .notifying: Task { await store.toggleFollow(gap) }
            case .none, .pending, .requested, .notifyPending: break
            }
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
        .accessibilityEpisodeGapAction(requestState, season: gap.episode.seasonNumber, locale: locale)
    }
}

extension View {
    /// What VoiceOver says a gap's request control does, on the rail's card
    /// and on the header's main button alike. Both stay focusable while a
    /// request or follow sends, but Select does nothing then: they read as
    /// neither a button nor a toggle, and as changing, until it settles.
    func accessibilityEpisodeGapAction(_ state: EpisodeGapRequestState, season: Int, locale: Locale) -> some View {
        let isSending = switch state {
        case .pending, .notifyPending: true
        case .none, .requestable, .requested, .notifyMe, .notifying: false
        }
        return accessibilityHint(EpisodeGapAccessibility.hint(for: state, season: season, locale: locale))
            .accessibilityAddTraits(isSending ? .updatesFrequently : EpisodeGapAccessibility.traits(for: state))
            .accessibilityRemoveTraits(isSending ? .isButton : [])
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
                    requestableText: isFocused
                        ? .detailMissingRequestSeason(gap.episode.seasonNumber) : .detailMissingRequest,
                    followText: { $0 ? .detailMissingNotifying : .detailMissingNotifyMe },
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
/// button) requests the season, or follows (stops following) someone
/// else's request for it. Unfolded, the same slot is a Fold card, and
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
        .tvCardMenu(menuActions)
        .accessibilityElement(children: .ignore)
        // Label and value, so the screen reader pauses between them in
        // every language: "Fold" / "100 missing episodes", or
        // "100 missing episodes" / "S60E101–E200".
        .accessibilityLabel(isUnfolded ? Text(.detailMissingFold) : Text(stack.countText(locale: locale)))
        .accessibilityValue(isUnfolded ? stack.countText(locale: locale) : stack.rangeCode(locale: locale))
        .accessibilityHint(isUnfolded ? "" : AppLanguage.string(.detailMissingShowAll, locale: locale))
    }

    /// What the folded stack offers: request the season, or follow someone
    /// else's request for it. The Fold cards have no menu.
    private func menuActions() -> [TVCardMenuAction] {
        guard !isUnfolded else { return [] }
        switch store.requestState(for: stack.first) {
        case .requestable:
            return [TVCardMenuAction(
                title: AppLanguage.string(.detailMissingRequestSeason(stack.seasonNumber), locale: locale),
                systemImage: "plus"
            ) {
                Task { await store.request(stack.first) }
            }]
        case .notifyMe:
            // A menu shows no off state, so an unchecked "Notifying" would
            // read as on: offer the action instead.
            return [TVCardMenuAction(
                title: AppLanguage.string(.detailMissingNotifyMe, locale: locale), systemImage: "bell"
            ) {
                Task { await store.toggleFollow(stack.first) }
            }]
        case .notifying:
            // Checked while on; choosing it stops following.
            return [TVCardMenuAction(
                title: AppLanguage.string(.detailMissingNotifying, locale: locale),
                systemImage: "bell.and.waves.left.and.right.fill",
                isSelected: true
            ) {
                Task { await store.toggleFollow(stack.first) }
            }]
        case .none, .pending, .requested, .notifyPending:
            return []
        }
    }
}

/// A folded run on Apple TV: the first missing episode's card at full size,
/// lined up with its neighbours, with two thin edges peeking out below it
/// like stacked notifications. The focus ring sits on the front card only;
/// the edges lift with it. They take their height from the gap above the
/// caption, so the row keeps its height.
private struct TVEpisodeGapStackLabel: View {
    @Environment(\.locale) private var locale
    @Environment(\.isFocused) private var hasFocus
    @Environment(\.isTVMenuOpen) private var isMenuOpen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: EpisodeGapStack
    let requestState: EpisodeGapRequestState
    let cardWidth: CGFloat
    let stillHeight: CGFloat

    private var isFocused: Bool { hasFocus || isMenuOpen }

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
                        requestableText: isFocused
                            ? .detailMissingHoldToRequest(stack.seasonNumber) : .detailMissingRequest,
                        followText: { following in
                            switch (isFocused, following) {
                            case (true, false): .detailMissingHoldToNotify
                            case (true, true): .detailMissingHoldToStopNotifying
                            case (false, false): .detailMissingNotifyMe
                            case (false, true): .detailMissingNotifying
                            }
                        },
                        highlighted: false
                    )
                    .padding(12)
                }
                .tvFocusRing(isFocused: isFocused, cornerRadius: TVEpisodeGapMetrics.cornerRadius)

                EpisodeGapStackEdges(
                    width: cardWidth, edgeHeight: TVEpisodeGapMetrics.edgeHeight, lineWidth: 2,
                    cornerRadius: TVEpisodeGapMetrics.cornerRadius
                )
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

/// Missing seasons the rail jumps over between two library seasons: a
/// folded stack in the missing cards' look, titled as its season pill
/// ("Seasons 2–37"). Select does what Select on that pill does.
struct TVSeasonGapMarkerCard: View {
    @Environment(\.locale) private var locale
    let marker: SeasonGapMarker
    let onSelect: () -> Void
    var baseCardWidth: CGFloat = 480
    var posterSize: CardPosterSize = .standard
    var cardHeightRatio: CGFloat = 9 / 16

    private var cardWidth: CGFloat { baseCardWidth * posterSize.scale }

    var body: some View {
        Button(action: onSelect) {
            TVSeasonGapMarkerLabel(
                marker: marker,
                kind: SeasonGapPillKind(marker.entry) ?? .missing,
                title: marker.title(locale: locale), cardWidth: cardWidth, stillHeight: cardWidth * cardHeightRatio
            )
        }
        .buttonStyle(TVEpisodeGapButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(marker.accessibilityLabel(locale: locale))
    }
}

private struct TVSeasonGapMarkerLabel: View {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let marker: SeasonGapMarker
    let kind: SeasonGapPillKind
    let title: String
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    /// How many of the marker's art candidates failed to load.
    @State private var failedArt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap - 2 * TVEpisodeGapMetrics.edgeHeight) {
            VStack(spacing: 0) {
                still
                    .onChange(of: marker.artCandidates) { failedArt = 0 }
                    .tvFocusRing(isFocused: isFocused, cornerRadius: TVEpisodeGapMetrics.cornerRadius)

                EpisodeGapStackEdges(
                    width: cardWidth, edgeHeight: TVEpisodeGapMetrics.edgeHeight, lineWidth: 2,
                    cornerRadius: TVEpisodeGapMetrics.cornerRadius
                )
            }
            .frame(width: cardWidth)
            .tvCardLift(isFocused: isFocused)
            .animation(reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0), value: isFocused)

            TVEpisodeGapCaption(
                title: title, isItalic: false, kind: .missing, detail: nil, isFocused: isFocused, cardWidth: cardWidth
            )
        }
        .frame(width: cardWidth, alignment: .leading)
    }

    /// The first skipped season's art greyed out behind the pill, as the
    /// missing stack shows its still. Art that fails to load gives way to
    /// the next candidate, and the plain card follows the last.
    @ViewBuilder
    private var still: some View {
        let index = failedArt
        if index < marker.artCandidates.count {
            EpisodeGapStill(
                gap: marker.card(art: marker.artCandidates[index]),
                width: cardWidth, height: stillHeight,
                cornerRadius: TVEpisodeGapMetrics.cornerRadius, scale: TVEpisodeGapMetrics.scale,
                pillText: title, showsOutline: !isFocused,
                // Once per candidate: a retry's failure of the same art does
                // not skip the next one.
                onArtLoadFailed: { if failedArt == index { failedArt = index + 1 } }
            ) { EmptyView() }
        } else {
            plainStill
        }
    }

    private var plainStill: some View {
        let shape = RoundedRectangle(cornerRadius: TVEpisodeGapMetrics.cornerRadius)
        return ZStack {
            Color.siloSurfaceElevated
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 30 * TVEpisodeGapMetrics.scale, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.18))
                .offset(y: -40 * TVEpisodeGapMetrics.scale)
            SeasonGapPillLabel(kind: kind, title: title, isFilled: true, iconSize: 12 * TVEpisodeGapMetrics.scale)
                .font(.system(size: 12 * TVEpisodeGapMetrics.scale, weight: .semibold))
                .foregroundStyle(Color.black)
                .padding(.horizontal, 10 * TVEpisodeGapMetrics.scale)
                .padding(.vertical, 5 * TVEpisodeGapMetrics.scale)
                .background(Capsule().fill(EpisodeGapStyle.amber))
                .minimumScaleFactor(0.7)
                .padding(4 * TVEpisodeGapMetrics.scale)
        }
        .frame(width: cardWidth, height: stillHeight)
        .clipShape(shape)
        .overlay {
            if !isFocused {
                shape.strokeBorder(EpisodeGapStyle.amber.opacity(0.6), lineWidth: 1.5 * TVEpisodeGapMetrics.scale)
            }
        }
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

/// The Request / Requesting / Requested / Notify me chip on a missing
/// card's still. Notifying differs from Notify me by its ringing bell only.
private struct TVEpisodeGapRequestChip: View {
    let state: EpisodeGapRequestState
    let requestableText: LocalizedStringResource
    /// The Notify me chip's text, by whether it shows as following.
    let followText: (Bool) -> LocalizedStringResource
    let highlighted: Bool

    @ViewBuilder
    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .requestable:
            chip(systemImage: "plus", text: requestableText, highlighted: highlighted)
        case .pending, .requested:
            if let label = state.statusLabel {
                chip(systemImage: state == .pending ? "hourglass" : "checkmark", text: label, highlighted: false)
            }
        case .notifyMe:
            chip(systemImage: "bell", text: followText(false), highlighted: highlighted)
        case .notifying:
            chip(systemImage: "bell.and.waves.left.and.right.fill", text: followText(true), highlighted: highlighted)
        case .notifyPending(let following):
            // A spinner, and the short label: a focused card's "Hold to…"
            // would invite a long press whose menu has nothing to offer
            // until the toggle settles. The image is not drawn while
            // `showsProgress` is set: the spinner takes its place.
            chip(
                systemImage: following ? "bell.and.waves.left.and.right.fill" : "bell",
                showsProgress: true,
                text: following ? .detailMissingNotifying : .detailMissingNotifyMe,
                highlighted: highlighted
            )
        }
    }

    /// `showsProgress` puts a spinner in place of the image: the toggle is
    /// sending.
    private func chip(
        systemImage: String, showsProgress: Bool = false, text: LocalizedStringResource, highlighted: Bool
    ) -> some View {
        HStack(spacing: 7) {
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
                    .tint(highlighted ? Color.black : Color.white)
                    .scaleEffect(0.7)
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .bold))
            }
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
