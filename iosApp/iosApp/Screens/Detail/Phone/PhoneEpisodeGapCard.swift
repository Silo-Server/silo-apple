#if !os(tvOS)
import SwiftUI

/// An upcoming or missing episode among the phone's episodes. Same
/// footprint as `PhoneEpisodeCard`; nothing to play, so the still is not a
/// button. A missing card offers to request its season.
struct PhoneEpisodeGapCard: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let store: EpisodeGapsStore
    let episodeLabels: String?
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    /// A list row (`PhoneEpisodeStack.Style.list`): the still on the
    /// leading side, too small for the pill and the chip, which go beside
    /// it.
    var isRow = false

    var body: some View {
        let title = EpisodeCardCaption.railTitle(for: gap.episode, episodeLabels: episodeLabels, locale: locale)
        if isRow {
            HStack(alignment: .top, spacing: 12) {
                EpisodeGapStill(
                    gap: gap, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius,
                    showsPill: false,
                    accessibilityLabel: gap.accessibilityLabel(title: title, locale: locale)
                ) {
                    EmptyView()
                }

                VStack(alignment: .leading, spacing: 8) {
                    // The still has no room for the pill, so its date goes
                    // here: beside the tag on a missing card, and below the
                    // tag's relative note on an upcoming one.
                    let isUpcoming = gap.kind == .upcoming
                    PhoneEpisodeGapCaption(
                        title: title,
                        isItalic: isUpcoming,
                        kind: gap.kind,
                        detail: isUpcoming ? gap.relativeText(locale: locale) : gap.pillText(locale: locale),
                        date: isUpcoming ? gap.pillText(locale: locale) : nil,
                        reservesDescription: false
                    )
                    .accessibilityHidden(true)
                    PhoneEpisodeGapRequestControl(gap: gap, store: store)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        } else {
            card(title: title)
        }
    }

    private func card(title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            EpisodeGapStill(
                gap: gap, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius,
                accessibilityLabel: gap.accessibilityLabel(title: title, locale: locale)
            ) {
                PhoneEpisodeGapRequestControl(gap: gap, store: store).padding(8)
            }
            .accessibilityElement(children: .contain)

            PhoneEpisodeGapCaption(
                title: title,
                isItalic: gap.kind == .upcoming,
                kind: gap.kind,
                detail: gap.relativeText(locale: locale)
            )
            .accessibilityHidden(true)
        }
        .frame(width: cardWidth, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// The Request / Requesting / Requested / Notify me chip on a missing card's
/// still.
struct PhoneEpisodeGapRequestControl: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let store: EpisodeGapsStore

    @ViewBuilder
    var body: some View {
        let state = store.requestState(for: gap)
        switch state {
        case .none:
            EmptyView()
        case .notifyMe, .notifying, .notifyPending:
            let following = state.showsFollowing == true
            // Sending, it reads as the state it started from, dimmed.
            let settled: EpisodeGapRequestState = following ? .notifying : .notifyMe
            let season = gap.episode.seasonNumber
            Button {
                Task { await store.toggleFollow(gap) }
            } label: {
                EpisodeGapChipLabel(
                    systemImage: following ? "bell.and.waves.left.and.right.fill" : "bell",
                    text: following ? .detailMissingNotifying : .detailMissingNotifyMe,
                    showsProgress: state == .notifyPending(following: following)
                )
            }
            .buttonStyle(.plain)
            .disabled(state == .notifyPending(following: following))
            .accessibilityHint(EpisodeGapAccessibility.hint(for: settled, season: season, locale: locale))
            .accessibilityAddTraits(EpisodeGapAccessibility.traits(for: settled))
        case .requestable:
            Button {
                Task { await store.request(gap) }
            } label: {
                EpisodeGapChipLabel(systemImage: "plus", text: .detailMissingRequest)
            }
            .buttonStyle(.plain)
            .accessibilityHint(EpisodeGapAccessibility.hint(
                for: state, season: gap.episode.seasonNumber, locale: locale
            ))
        case .pending, .requested:
            if let label = state.statusLabel {
                EpisodeGapChipLabel(
                    systemImage: state == .requested ? "checkmark" : nil, text: label, showsProgress: state == .pending
                )
                .opacity(state == .requested ? 0.9 : 1)
            }
        }
    }
}

/// A folded run of more than three missing episodes. Tapping the card
/// unfolds the run in place; the chip still requests the season (or notifies).
struct PhoneEpisodeGapStackCard: View {
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: EpisodeGapStack
    let store: EpisodeGapsStore
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    /// A list row, as for `PhoneEpisodeGapCard`.
    var isRow = false

    var body: some View {
        if isRow {
            row
        } else {
            card
        }
    }

    /// The still on the leading side; beside it the range, the count the
    /// still's pill would show, Show all, and the chip.
    private var row: some View {
        let showAll = AppLanguage.string(.detailMissingShowAll, locale: locale)
        return HStack(alignment: .top, spacing: 12) {
            EpisodeGapStackStill(
                stack: stack, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius,
                edgeHeight: Self.edgeHeight, showsPill: false
            ) {
                EmptyView()
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: unfold)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Button(action: unfold) {
                    VStack(alignment: .leading, spacing: 5) {
                        PhoneEpisodeGapCaption(
                            title: stack.rangeCode(locale: locale),
                            isItalic: false,
                            kind: .missing,
                            detail: stack.countText(locale: locale),
                            reservesDescription: false
                        )
                        Text(showAll)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EpisodeGapStyle.amber)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stack.countText(locale: locale))
                .accessibilityValue(stack.rangeCode(locale: locale))
                .accessibilityHint(showAll)
                .accessibilityAddTraits(.isButton)

                PhoneEpisodeGapRequestControl(gap: stack.first, store: store)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var card: some View {
        let showAll = AppLanguage.string(.detailMissingShowAll, locale: locale)
        // The edges under the card take their height out of the caption gap.
        return VStack(alignment: .leading, spacing: 8 - 2 * Self.edgeHeight) {
            EpisodeGapStackStill(
                stack: stack, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius,
                edgeHeight: Self.edgeHeight
            ) {
                PhoneEpisodeGapRequestControl(gap: stack.first, store: store).padding(8)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: unfold)
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: showAll) { unfold() }

            // The unfold control a keyboard can reach (Mac) and VoiceOver
            // reads; the chip on the still stays the separate Request.
            Button(action: unfold) {
                PhoneEpisodeGapCaption(
                    title: stack.rangeCode(locale: locale),
                    isItalic: false,
                    kind: .missing,
                    detail: showAll
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stack.countText(locale: locale))
            .accessibilityValue(stack.rangeCode(locale: locale))
            .accessibilityHint(showAll)
            .accessibilityAddTraits(.isButton)
        }
        .frame(width: cardWidth, alignment: .leading)
    }

    private static let edgeHeight: CGFloat = 3.5

    private func unfold() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            store.toggleRun(stack.id, from: stack.id)
        }
    }
}

/// A Fold card at either end of an unfolded run; tapping folds it.
struct PhoneEpisodeGapFoldCard: View {
    @Environment(\.locale) private var locale
    let stack: EpisodeGapStack
    /// The rail's narrow card, or a grid cell's or list row's still.
    var cardWidth: CGFloat = PhoneEpisodeGapFoldCard.width
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    let onFold: () -> Void

    static let width: CGFloat = 76

    var body: some View {
        Button(action: onFold) {
            EpisodeGapFoldStill(
                stack: stack, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius
            )
        }
        .buttonStyle(.plain)
        .frame(width: cardWidth, alignment: .topLeading)
        .accessibilityLabel(Text(.detailMissingFold))
        .accessibilityValue(stack.countText(locale: locale))
    }
}

/// A gap card's caption: the code and title, then the tag and a note. The
/// real cards' three-line description is reserved so the rail keeps its
/// height while only gap cards are built; a list row has no rail to keep.
private struct PhoneEpisodeGapCaption: View {
    let title: String
    let isItalic: Bool
    let kind: EpisodeGapKind
    let detail: String?
    /// A list row's air date, on its own line under the tag.
    var date: String? = nil
    var reservesDescription = true

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .italic(isItalic)
                .foregroundStyle(Color.siloOnSurface.opacity(0.5))
                .lineLimit(1)

            HStack(spacing: 6) {
                EpisodeGapTag(kind: kind)
                if let detail {
                    Text(detail)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(1)
                }
            }

            if let date {
                Text(date)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }

            if reservesDescription {
                Text(verbatim: " ")
                    .font(.caption)
                    .lineSpacing(2)
                    .lineLimit(3, reservesSpace: true)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }
}

/// The Request / Requesting / Requested / Notify me chip's look. Notifying
/// differs from Notify me by its ringing bell only.
private struct EpisodeGapChipLabel: View {
    let systemImage: String?
    let text: LocalizedStringResource
    var scale: CGFloat = 1
    var showsProgress = false

    var body: some View {
        HStack(spacing: 4 * scale) {
            if showsProgress {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10 * scale, weight: .bold))
            }
            Text(text)
        }
        .font(.system(size: 12 * scale, weight: .semibold))
        .foregroundStyle(Color.white)
        .lineLimit(1)
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 6 * scale)
        .background(Capsule().fill(Color.black.opacity(0.72)))
        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
        .contentShape(Capsule())
        .fixedSize()
    }
}
#endif
