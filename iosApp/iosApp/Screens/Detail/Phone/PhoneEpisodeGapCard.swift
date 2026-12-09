#if !os(tvOS)
import SwiftUI

/// An upcoming or missing episode in the phone episode rail. Same footprint
/// as `PhoneEpisodeCard`; nothing to play, so the still is not a button. A
/// missing card offers to request its season.
struct PhoneEpisodeGapCard: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let store: EpisodeGapsStore
    let episodeLabels: String?
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat

    var body: some View {
        let title = EpisodeCardCaption.railTitle(for: gap.episode, episodeLabels: episodeLabels, locale: locale)
        VStack(alignment: .leading, spacing: 8) {
            EpisodeGapStill(
                gap: gap, width: cardWidth, height: stillHeight, cornerRadius: stillCornerRadius,
                pillAtTop: gap.kind == .missing && EpisodeGapStyle.isNarrow(width: cardWidth)
            ) {
                PhoneEpisodeGapRequestControl(gap: gap, store: store).padding(8)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(gap.accessibilityLabel(title: title, locale: locale))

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

/// The Request / Requesting / Requested chip on a missing card's still.
struct PhoneEpisodeGapRequestControl: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let store: EpisodeGapsStore

    @ViewBuilder
    var body: some View {
        switch store.requestState(for: gap) {
        case .none:
            EmptyView()
        case .requestable:
            Button {
                Task { await store.request(gap) }
            } label: {
                EpisodeGapChipLabel(systemImage: "plus", text: AppLanguage.string(.detailMissingRequest, locale: locale))
            }
            .buttonStyle(.plain)
            .accessibilityHint(AppLanguage.string(.detailMissingRequestHint(gap.episode.seasonNumber), locale: locale))
        case .pending:
            EpisodeGapChipLabel(
                systemImage: nil, text: AppLanguage.string(.detailMissingRequesting, locale: locale), showsProgress: true
            )
        case .requested:
            EpisodeGapChipLabel(systemImage: "checkmark", text: AppLanguage.string(.detailMissingRequested, locale: locale))
                .opacity(0.9)
        }
    }
}

/// A folded run of more than three missing episodes. Tapping the card
/// unfolds the run in place; the chip still requests the season.
struct PhoneEpisodeGapStackCard: View {
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: EpisodeGapStack
    let store: EpisodeGapsStore
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat

    var body: some View {
        let showAll = AppLanguage.string(.detailMissingShowAll, locale: locale)
        // The edges under the card take their height out of the caption gap.
        VStack(alignment: .leading, spacing: 8 - 2 * Self.edgeHeight) {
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

            PhoneEpisodeGapCaption(
                title: stack.rangeCode(locale: locale),
                isItalic: false,
                kind: .missing,
                detail: showAll
            )
            .contentShape(Rectangle())
            .onTapGesture(perform: unfold)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(stack.countText(locale: locale)), \(stack.rangeCode(locale: locale))")
            .accessibilityHint(showAll)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { unfold() }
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
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    let onFold: () -> Void

    static let width: CGFloat = 76

    var body: some View {
        Button(action: onFold) {
            EpisodeGapFoldStill(
                stack: stack, width: Self.width, height: stillHeight, cornerRadius: stillCornerRadius
            )
        }
        .buttonStyle(.plain)
        .frame(width: Self.width, alignment: .topLeading)
        .accessibilityLabel(
            "\(AppLanguage.string(.detailMissingFold, locale: locale)), \(stack.countText(locale: locale))"
        )
    }
}

/// A gap card's caption: the code and title, then the tag and a note. The
/// real cards' three-line description is reserved so the rail keeps its
/// height while only gap cards are built.
private struct PhoneEpisodeGapCaption: View {
    let title: String
    let isItalic: Bool
    let kind: EpisodeGapKind
    let detail: String?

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

            Text(verbatim: " ")
                .font(.caption)
                .lineSpacing(2)
                .lineLimit(3, reservesSpace: true)
                .hidden()
                .accessibilityHidden(true)
        }
    }
}

/// The Request / Requesting / Requested chip's look.
private struct EpisodeGapChipLabel: View {
    let systemImage: String?
    let text: String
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
