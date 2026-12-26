#if !os(macOS)
import SwiftUI

private let playerNextUpMainScrollTarget = "player-next-up-main"
private let playerNextUpOnDeckScrollTarget = "player-next-up-on-deck"

private enum PlayerNextUpFocusTarget: Hashable {
    case playNow
    case pickAnother
    case keepWatching
    case close
    case autoPlay
    case stopShuffling
}

#if os(tvOS)
/// Sets Keep Watching and Exit Playback side by side when both fit the
/// proposed width at their ideal sizes, and stacks them, leading-aligned,
/// when they do not. `ViewThatFits` would build a separate copy of each
/// button per arrangement; here both arrangements place the same two
/// buttons, so a change of arrangement (Keep Watching leaving when the
/// episode ends) never replaces the focused button.
private struct TVNextUpSecondaryActionsLayout: Layout {
    var rowSpacing: CGFloat = 20
    var columnSpacing: CGFloat = 18

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = idealSizes(of: subviews)
        if fitsSideBySide(sizes, in: proposal) {
            return CGSize(width: rowWidth(of: sizes), height: sizes.map(\.height).max() ?? 0)
        }
        let gaps = columnSpacing * CGFloat(max(sizes.count - 1, 0))
        return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(0, +) + gaps)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = idealSizes(of: subviews)
        let sideBySide = fitsSideBySide(sizes, in: proposal)
        var x = bounds.minX
        var y = bounds.minY
        for (subview, size) in zip(subviews, sizes) {
            if sideBySide {
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
                x += size.width + rowSpacing
            } else {
                subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                y += size.height + columnSpacing
            }
        }
    }

    private func idealSizes(of subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func rowWidth(of sizes: [CGSize]) -> CGFloat {
        sizes.map(\.width).reduce(0, +) + rowSpacing * CGFloat(max(sizes.count - 1, 0))
    }

    private func fitsSideBySide(_ sizes: [CGSize], in proposal: ProposedViewSize) -> Bool {
        guard let width = proposal.width else { return true }
        return rowWidth(of: sizes) <= width
    }
}
#endif

/// The screen that ends an episode or movie: what plays next, with the
/// picture shrunk into a preview (`PlayerSurfaceLayout`). The Mac player
/// shows `MacNextUpCard` over the picture instead.
struct PlayerNextUpScreen: View {
    /// Room the iPhone and iPad layout leaves above itself for the close
    /// button.
    static let topClearance: CGFloat = SiloTheme.topBarIconHitSize + 32

    let viewModel: PlayerViewModel
    let onClose: () -> Void
    var onStopShuffling: () -> Void = {}
    @FocusState private var focusedTarget: PlayerNextUpFocusTarget?
    @State private var didRequestInitialActionFocus = false
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    #if os(tvOS)
    @Namespace private var defaultFocusNamespace
    #endif

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                    #if os(iOS)
                    // A background tap reveals/dismisses the close button
                    // without intercepting Play Now, Back, or Auto Play.
                    .onTapGesture { viewModel.toggleControls() }
                    #endif
                #if !os(iOS)
                backgroundImage
                #endif

                #if os(tvOS)
                ScrollView(.vertical, showsIndicators: false) {
                    screenContent(columnWidth: contentColumnWidth(for: proxy))
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, verticalTopPadding)
                    .padding(.bottom, verticalBottomPadding)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .defaultScrollAnchor(.top)
                .scrollClipDisabled()
                .transformAnchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) {
                    $0.viewport = $1
                }
                #else
                PlayerNextUpMobileLayout {
                    miniPlayerPane
                } panel: { compact in
                    mobileNextUpPanel(compact: compact)
                        .anchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) { .init(actions: $0) }
                }
                .padding(.top, Self.topClearance)
                #endif
            }
            #if os(iOS)
            // Artwork is decoration, not a sibling allowed to enlarge this
            // ZStack's ideal size. Pin the entire screen to the real viewport.
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background { backgroundImage }
            .clipped()
            #endif
        }
        #if os(tvOS)
        .ignoresSafeArea()
        #endif
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpCountdownSeconds)
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpEpisode)
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpCarouselItems)
        #if os(tvOS)
        .onAppear(perform: requestInitialActionFocusIfNeeded)
        .onChange(of: viewModel.nextUpEpisode?.contentId) { _, _ in
            requestInitialActionFocusIfNeeded()
        }
        #endif
    }

    #if os(tvOS)
    private func screenContent(columnWidth: CGFloat) -> some View {
        VStack(spacing: sectionSpacing) {
            mainContent(columnWidth: columnWidth)
                .id(playerNextUpMainScrollTarget)

            if !viewModel.nextUpCarouselItems.isEmpty {
                // MediaRow insets its header and cards by the safe padding,
                // so widen its frame by that inset to share the hero's edges.
                onDeckSection
                    .frame(width: columnWidth + SiloTheme.safePadding * 2)
                    .id(playerNextUpOnDeckScrollTarget)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .focusScope(defaultFocusNamespace)
    }
    #endif

    @ViewBuilder
    private var backgroundImage: some View {
        if let artwork = backgroundArtwork {
            AsyncImageView(url: artwork.url, thumbhash: artwork.thumbhash)
                .scaledToFill()
                .blur(radius: 44)
                .scaleEffect(1.12)
                .opacity(0.18)
                .overlay(Color.black.opacity(0.78))
                .ignoresSafeArea()
        }
    }

    #if os(tvOS)
    private func mainContent(columnWidth: CGFloat) -> some View {
        // Split the column on the On Deck card grid: the preview spans the
        // first two cards and the panel starts at the third.
        let previewWidth = onDeckCardWidth * 2 + tvCardSpacing
        return HStack(alignment: .center, spacing: tvCardSpacing) {
            miniPlayerPane
                .frame(width: previewWidth)
            nextUpPanel
                .frame(width: columnWidth - previewWidth - tvCardSpacing, alignment: .leading)
        }
        .frame(width: columnWidth)
    }
    #endif

    #if !os(tvOS)
    func mobileNextUpPanel(compact: Bool = false) -> some View {
        VStack(spacing: compact ? 6 : 10) {
            // Keep every action reachable below the rotation bar's reserved area
            // on short landscape screens. Only the redundant eyebrow is omitted.
            if let scopeLabel = viewModel.shuffleState?.scopeLabel {
                shuffleBadge(scopeLabel)
            }
            if !compact { eyebrow }
            if let episode = viewModel.nextUpEpisode {
                metadata(for: episode, compact: true)
            } else if viewModel.isLoadingNextUpEpisode {
                Text(loadingLabel)
                    .font(.callout)
                    .foregroundStyle(.white)
            } else {
                Text(finishedHeadline)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            actionRow(hasNextEpisode: viewModel.nextUpEpisode != nil, compact: compact)
            shuffleActionErrorText
            if viewModel.nextUpEpisode != nil {
                if !compact { autoPlayFooter }
            } else if !viewModel.isLoadingNextUpEpisode, let finishedMessage {
                Text(finishedMessage)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.center)
    }
    #endif

    private var miniPlayerPane: some View {
        Color.clear
        .aspectRatio(16 / 9, contentMode: .fit)
        .anchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) { .init(bounds: $0) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var nextUpPanel: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            if let scopeLabel = viewModel.shuffleState?.scopeLabel {
                shuffleBadge(scopeLabel)
            }
            eyebrow

            if let episode = viewModel.nextUpEpisode {
                nextEpisodeContent(episode)
            } else if viewModel.isLoadingNextUpEpisode {
                loadingContent
            } else {
                finishedContent
            }
        }
        .multilineTextAlignment(isTV ? .leading : .center)
    }

    private var eyebrow: some View {
        Text(statusLabel)
            .font(.system(size: eyebrowSize, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(.white.opacity(0.52))
    }

    private func nextEpisodeContent(_ episode: PlayerNextUpEpisode) -> some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            metadata(for: episode)
            actionRow(hasNextEpisode: true)
            shuffleActionErrorText
            autoPlayFooter
        }
    }

    /// "Shuffling Movies", "Shuffling Breaking Bad · Season 2".
    private func shuffleBadge(_ scopeLabel: String) -> some View {
        Label(.upNextShuffling(scopeLabel), systemImage: "shuffle")
            .font(.system(size: captionSize, weight: .semibold))
            .foregroundStyle(.white.opacity(0.78))
            .lineLimit(1)
            .padding(.horizontal, isTV ? 18 : 12)
            .padding(.vertical, isTV ? 8 : 5)
            .background(.white.opacity(0.1), in: Capsule())
    }

    @ViewBuilder
    private var shuffleActionErrorText: some View {
        if let message = viewModel.shuffleActionError {
            Text(message)
                .font(.system(size: captionSize, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    /// The auto-play toggle, with Stop shuffling beside it during a shuffle.
    /// Hidden while Show Next Up Off keeps Next Up from auto-playing.
    @ViewBuilder
    private var autoPlayFooter: some View {
        if viewModel.nextUpOffersAutoPlay {
            HStack(spacing: isTV ? 12 : 4) {
                autoPlayToggle
                if viewModel.shuffleState != nil {
                    stopShufflingButton
                }
            }
        }
    }

    /// Whether the panel shows the auto-play toggle, which tvOS focus moves to.
    private var showsAutoPlayToggle: Bool {
        viewModel.nextUpEpisode != nil && viewModel.nextUpOffersAutoPlay
    }

    private var stopShufflingButton: some View {
        Button(action: onStopShuffling) {
            Text(.upNextStopShuffling)
                .font(.system(size: captionSize, weight: .semibold))
        }
        .buttonStyle(AutoPlayToggleButtonStyle())
        .accessibilityIdentifier("next-up-stop-shuffling")
        #if os(tvOS)
        .focused($focusedTarget, equals: .stopShuffling)
        // Down is left to the focus engine, which enters On Deck at its
        // first card, as it does from the actions row.
        .onMoveCommand { direction in
            if direction == .up {
                focusPreferredAction()
            }
        }
        #endif
    }

    private var loadingContent: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            HStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(isTV ? 1.35 : 1.0)
                Text(loadingLabel)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.white)
            }
            actionRow(hasNextEpisode: false)
        }
    }

    private var finishedContent: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            Text(finishedHeadline)
                .font(.system(size: titleSize, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
            if let finishedMessage {
                Text(finishedMessage)
                    .font(.system(size: bodySize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: 560, alignment: isTV ? .leading : .center)
            }
            actionRow(hasNextEpisode: false)
        }
    }

    private func metadata(for episode: PlayerNextUpEpisode, compact: Bool = false) -> some View {
        VStack(alignment: isTV ? .leading : .center, spacing: isTV ? 12 : 7) {
            if let episodeLabel = episode.episodeLabel {
                if let seriesTitle = episode.seriesTitle, !seriesTitle.isEmpty {
                    Text(seriesTitle)
                        .font(.system(size: seriesTitleSize, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }

                HStack(spacing: 10) {
                    Text(episodeLabel)
                        .foregroundStyle(.white.opacity(0.62))
                    if let title = episode.shownTitle {
                        Text(title)
                            .foregroundStyle(.white)
                    }
                }
                .font(.system(size: subtitleSize, weight: .semibold))
                .lineLimit(compact ? 1 : 2)
                .multilineTextAlignment(isTV ? .leading : .center)
            } else {
                // A shuffled movie has no series or episode line; its own
                // title heads the card.
                Text(episode.title)
                    .font(.system(size: seriesTitleSize, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(compact ? 1 : 2)
            }

            let metadataLine = episodeMetadataLine(for: episode)
            if !compact && !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(.system(size: captionSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.46))
            }

            if !compact,
               !(episode.isEpisode && EpisodeSpoilerPreferences.shared.settings.hidesOverview(for: episode.watchState)),
               let overview = episode.overview, !overview.isEmpty {
                Text(overview)
                    .font(.system(size: bodySize))
                    .lineLimit(isTV ? 3 : 2)
                    .multilineTextAlignment(isTV ? .leading : .center)
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(maxWidth: 620, alignment: isTV ? .leading : .center)
            }
        }
    }

    @ViewBuilder
    private func actionRow(hasNextEpisode: Bool, compact: Bool = false) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 18) {
            // Reserve enough room for the primary pill's focused scale and
            // outer focus outline so the countdown never overlaps it.
            HStack(spacing: 56) {
                if hasNextEpisode {
                    Button(action: {
                        guard !viewModel.isStartingNextUp else { return }
                        viewModel.playNextEpisodeNow()
                    }) {
                        HStack(spacing: 18) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 32, weight: .bold))
                            Text(.upNextPlayNow)
                                .font(.system(size: 30, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .frame(minWidth: 220)
                    }
                    .buttonStyle(TVPillButtonStyle(kind: .primary))
                    .disabledWhileBusy(viewModel.isStartingNextUp)
                    .focused($focusedTarget, equals: .playNow)
                    .prefersDefaultFocus(true, in: defaultFocusNamespace)
                }

                if let seconds = viewModel.nextUpCountdownSeconds {
                    CountdownRing(seconds: seconds, totalSeconds: viewModel.nextUpCountdownTotalSeconds)
                }
            }

            // Pick Another has a row of its own: beside the longer Play Next
            // Up translations it ran off the screen. Down from Play Next Up
            // reaches it natively, and Down again reaches the row below.
            if hasNextEpisode && viewModel.shuffleState != nil {
                Button(action: { viewModel.pickAnotherShufflePick() }) {
                    HStack(spacing: 16) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 26, weight: .semibold))
                        Text(.upNextPickAnother)
                            .font(.system(size: 26, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(minWidth: 250)
                }
                .buttonStyle(TVPillButtonStyle(kind: .secondary))
                // Not disabled while a pick is replaced: a disabled button
                // loses tvOS focus, and repeat presses are ignored.
                .disabled(!viewModel.canPickAnotherShufflePick)
                .focused($focusedTarget, equals: .pickAnother)
                // Side by side, Exit Playback can sit past Pick Another's
                // trailing edge; a full-width section still takes its Up.
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            }

            // Keep Watching and Exit Playback share a row when both fit the
            // panel; longer translations stack them instead of running past
            // the screen edge.
            TVNextUpSecondaryActionsLayout {
                tvKeepWatchingButton(hasNextEpisode: hasNextEpisode)
                // Exit Playback ends the row in either arrangement, so it
                // hands Down to the row below. Side by side, Down from Keep
                // Watching reaches the auto-play toggle natively.
                tvExitButton(hasNextEpisode: hasNextEpisode)
                    .onMoveCommand(perform: focusBelowActions(on:))
            }
        }
        #else
        VStack(spacing: compact ? 6 : 10) {
            if hasNextEpisode && viewModel.shuffleState != nil {
                // Pick Another shares Play Next Up's line when both labels
                // fit; longer labels give it a line of its own rather than
                // truncate Play Next Up.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        mobilePlayNextUpButton(compact: compact)
                        mobilePickAnotherButton(compact: compact)
                        mobileCountdownRing
                    }
                    VStack(spacing: compact ? 6 : 10) {
                        HStack(spacing: 12) {
                            mobilePlayNextUpButton(compact: compact)
                            mobileCountdownRing
                        }
                        mobilePickAnotherButton(compact: compact, stacked: true)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    if hasNextEpisode {
                        mobilePlayNextUpButton(compact: compact)
                    }
                    mobileCountdownRing
                }
            }

            if compact && hasNextEpisode && viewModel.shuffleState == nil && viewModel.nextUpOffersAutoPlay {
                // The toggle shares the buttons' line when everything fits.
                // Longer translations move it to its own line rather than
                // truncate a button.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        secondaryActions(compact: compact)
                        // Keep Watching stretches, so the toggle claims its
                        // width before it.
                        autoPlayToggle.layoutPriority(1)
                    }
                    VStack(spacing: 6) {
                        secondaryActionRow(compact: compact)
                        autoPlayFooter
                    }
                }
            } else {
                secondaryActionRow(compact: compact)
            }
            // With Stop shuffling beside it, the footer needs its own line.
            if compact && hasNextEpisode && viewModel.shuffleState != nil { autoPlayFooter }
        }
        .font(.callout)
        .lineLimit(1)
        .frame(maxWidth: compact ? 560 : 380)
        #endif
    }

    #if os(tvOS)
    @ViewBuilder
    private func tvKeepWatchingButton(hasNextEpisode: Bool) -> some View {
        if viewModel.nextUpOffersKeepWatching {
            Button(action: {
                guard !viewModel.isStartingNextUp else { return }
                viewModel.keepWatchingCurrentEpisode()
            }) {
                HStack(spacing: 16) {
                    Image(systemName: "rectangle.inset.filled")
                        .font(.system(size: 25, weight: .semibold))
                    Text(.upNextKeepWatching)
                        .font(.system(size: 26, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .frame(minWidth: 250)
            }
            .buttonStyle(TVPillButtonStyle(kind: .secondary))
            .disabledWhileBusy(viewModel.isStartingNextUp)
            .focused($focusedTarget, equals: .keepWatching)
            .prefersDefaultFocus(!hasNextEpisode, in: defaultFocusNamespace)
        }
    }

    private func tvExitButton(hasNextEpisode: Bool) -> some View {
        Button(action: onClose) {
            HStack(spacing: 16) {
                Image(systemName: "xmark")
                    .font(.system(size: 24, weight: .semibold))
                Text(.upNextClose)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            // Grows for longer translations ("Schließen").
            .frame(minWidth: 120)
        }
        .buttonStyle(TVPillButtonStyle(kind: .secondary))
        .focused($focusedTarget, equals: .close)
        .prefersDefaultFocus(!hasNextEpisode && !viewModel.nextUpOffersKeepWatching, in: defaultFocusNamespace)
    }
    #endif

    #if !os(tvOS)
    private func mobilePlayNextUpButton(compact: Bool) -> some View {
        Button(action: { viewModel.playNextEpisodeNow() }) {
            Label(.upNextPlayNow, systemImage: "play.fill")
                .frame(maxWidth: .infinity, minHeight: compact ? 24 : 44)
        }
        .siloPrimaryButton(isLoading: viewModel.isStartingNextUp)
        .frame(minHeight: 44)
        .accessibilityIdentifier("next-up-play-now")
    }

    private func mobilePickAnotherButton(compact: Bool, stacked: Bool = false) -> some View {
        Button(action: { viewModel.pickAnotherShufflePick() }) {
            Label(.upNextPickAnother, systemImage: "shuffle")
                .frame(maxWidth: stacked ? .infinity : nil, minHeight: compact ? 24 : 44)
        }
        .siloSecondaryButton()
        .frame(minHeight: 44)
        // On a shared line, its full label; Play Next Up takes the rest.
        // iOS 18's secondary style would otherwise split the line evenly.
        .fixedSize(horizontal: !stacked, vertical: false)
        .disabled(!viewModel.canPickAnotherShufflePick)
        .accessibilityIdentifier("next-up-pick-another")
    }

    @ViewBuilder
    private var mobileCountdownRing: some View {
        if let seconds = viewModel.nextUpCountdownSeconds {
            CountdownRing(seconds: seconds, totalSeconds: viewModel.nextUpCountdownTotalSeconds)
        }
    }

    /// Keep Watching and Exit Playback share a line, or stack when a
    /// translation is too long for both to show in full.
    private func secondaryActionRow(compact: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { secondaryActions(compact: compact) }
            VStack(spacing: compact ? 6 : 10) { secondaryActions(compact: compact, stacked: true) }
        }
    }

    @ViewBuilder
    private func secondaryActions(compact: Bool, stacked: Bool = false) -> some View {
        if viewModel.nextUpOffersKeepWatching {
            Button(action: { viewModel.keepWatchingCurrentEpisode() }) {
                Text(.upNextKeepWatching)
                    .frame(maxWidth: .infinity, minHeight: compact ? 24 : 44)
            }
            .siloSecondaryButton()
            .frame(minHeight: 44)
            .disabledWhileBusy(viewModel.isStartingNextUp)
        }
        Button(action: onClose) {
            Label(.upNextClose, systemImage: "xmark")
                .frame(maxWidth: stacked ? .infinity : nil, minHeight: compact ? 24 : 44)
        }
        .siloSecondaryButton()
        .frame(minHeight: 44)
        // On a shared line, claim the full label width before the auto-play
        // toggle and Keep Watching; an even split would truncate it. Fixed,
        // because iOS 18's secondary style stretches and would otherwise
        // take the whole line.
        .fixedSize(horizontal: !stacked, vertical: false)
        .layoutPriority(stacked ? 0 : 2)
    }
    #endif

    private var autoPlayToggle: some View {
        Button {
            viewModel.setNextUpAutoPlayEnabled(!viewModel.settings.autoPlayNextEpisode)
        } label: {
            Text(viewModel.settings.autoPlayNextEpisode ? LocalizedStringResource.upNextAutoPlayOn : .upNextAutoPlayOff)
                .font(.system(size: captionSize, weight: .semibold))
        }
        .buttonStyle(AutoPlayToggleButtonStyle())
        #if os(tvOS)
        .focused($focusedTarget, equals: .autoPlay)
        .onMoveCommand { direction in
            if direction == .up {
                focusPreferredAction()
            }
        }
        #endif
    }

    private var onDeckSection: some View {
        MediaRow(
            title: AppLanguage.string(.upNextOnDeck, locale: locale),
            items: viewModel.nextUpCarouselItems.map(\.sectionItem),
            onItemTap: playOnDeckItem(contentId:),
            showProgress: true,
            icon: "play.circle.fill",
            layout: .thumbnail,
            usesProvidedThumbnailTapAction: onDeckUsesProvidedThumbnailTapAction,
            // The panel sits above the third card, so a geometric Down entry
            // would skip the first. Let the focus engine enter the row and
            // land on its first card instead of redirecting the move, and
            // scroll the strip home on exit so that card is loaded next time.
            prefersDefaultFocusOnFirstItem: true,
            scrollsToFirstItemWhenFocusLeaves: true,
            onMoveUp: focusAboveOnDeck
        )
    }

    private var onDeckUsesProvidedThumbnailTapAction: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    private var statusLabel: LocalizedStringResource { viewModel.nextUpHeading }

    private var loadingLabel: LocalizedStringResource {
        viewModel.shuffleState != nil ? .upNextPicking : .upNextFinding
    }

    private var finishedHeadline: LocalizedStringResource { viewModel.nextUpFinishedHeadline }

    private var finishedMessage: LocalizedStringResource? {
        if viewModel.shuffleState != nil {
            if viewModel.nextUpStartError != nil {
                return .upNextStartPickFailed
            }
            return .upNextShuffleDone
        }
        return episodeFinishedMessage
    }

    private var episodeFinishedMessage: LocalizedStringResource? {
        #if os(iOS)
        if viewModel.nextUpStartError != nil {
            return .upNextStartFailed
        }
        if viewModel.nextUpLookupError != nil {
            return .upNextLookupFailedAlone
        }
        return viewModel.nextUpFinishedItemIsEpisode ? .upNextNoNext : nil
        #else
        if let startError = viewModel.nextUpStartError {
            return viewModel.nextUpCarouselItems.isEmpty
                ? .upNextStartFailedWithError(startError)
                : .upNextStartFailedWithErrorOnDeck(startError)
        }
        if viewModel.nextUpLookupError != nil {
            return .upNextLookupFailed
        }
        if !viewModel.nextUpFinishedItemIsEpisode {
            return viewModel.nextUpCarouselItems.isEmpty ? nil : .upNextPickFromOnDeck
        }
        if viewModel.nextUpCarouselItems.isEmpty {
            return .upNextNoNext
        }
        return .upNextNoNextOnDeck
        #endif
    }

    private func focusPreferredAction() {
        focusedTarget = preferredActionFocusTarget
    }

    private func focusBelowActions() {
        // Without the Auto-play toggle, Down enters On Deck natively.
        guard showsAutoPlayToggle else { return }
        focusedTarget = .autoPlay
    }

    #if os(tvOS)
    private func focusBelowActions(on direction: MoveCommandDirection) {
        if direction == .down {
            focusBelowActions()
        }
    }
    #endif

    private func focusAboveOnDeck() {
        if showsAutoPlayToggle {
            focusedTarget = .autoPlay
            return
        }
        focusPreferredAction()
    }

    private func requestInitialActionFocusIfNeeded() {
        guard !didRequestInitialActionFocus else { return }
        guard viewModel.nextUpEpisode != nil || !viewModel.isLoadingNextUpEpisode else { return }
        didRequestInitialActionFocus = true

        Task { @MainActor in
            await Task.yield()
            focusedTarget = preferredActionFocusTarget
        }
    }

    private var preferredActionFocusTarget: PlayerNextUpFocusTarget {
        if viewModel.nextUpEpisode != nil {
            return .playNow
        }
        if viewModel.nextUpOffersKeepWatching {
            return .keepWatching
        }
        return .close
    }

    private func playOnDeckItem(contentId: String) {
        guard let item = viewModel.nextUpCarouselItems.first(where: { $0.contentId == contentId }) else {
            return
        }
        viewModel.playOnDeckItemNow(item)
    }

    private var backgroundArtwork: (url: String, thumbhash: String?)? {
        if let url = viewModel.nextUpEpisode?.stillUrl {
            return (url, viewModel.nextUpEpisode?.stillThumbhash)
        }
        if let item = viewModel.nextUpCarouselItems.first,
           let url = item.artworkUrl {
            return (url, item.artworkThumbhash)
        }
        return nil
    }

    private func episodeMetadataLine(for episode: PlayerNextUpEpisode) -> String {
        var parts: [String] = []
        // A date-labeled series (sports) already names the episode by its
        // air date in the label above.
        if !EpisodeLabel.labelsByAirDate(episode.episodeLabels),
           let airDate = episode.airDate, !airDate.isEmpty {
            parts.append(formatAirDate(airDate))
        }
        if let runtime = MediaTextFormatting.runtime(minutes: episode.runtime) {
            parts.append(runtime)
        }
        return parts.joined(separator: " · ")
    }

    /// A calendar date, the same day in every time zone.
    private func formatAirDate(_ airDate: String) -> String {
        DetailDateFormatting.abbreviatedDate(airDate) ?? airDate
    }

    /// One centered column shared by the hero and On Deck, as wide as four
    /// On Deck cards so a full row fills it edge to edge. The cap leaves room
    /// for MediaRow's inset; Large cards are too wide for four to fit, so the
    /// fourth card runs past the column like any other rail.
    private func contentColumnWidth(for proxy: GeometryProxy) -> CGFloat {
        let fourCards = onDeckCardWidth * 4 + tvCardSpacing * 3
        let available = proxy.size.width - (horizontalPadding + SiloTheme.safePadding) * 2
        return min(available, fourCards)
    }

    /// Matches EpisodeThumbCard, which scales with the Poster Size setting.
    private var onDeckCardWidth: CGFloat {
        SiloTheme.thumbnailCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    private var isTV: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    /// Matches MediaRow's tvOS card spacing.
    private let tvCardSpacing: CGFloat = 40
    private var horizontalPadding: CGFloat { isTV ? 80 : 24 }
    private var verticalTopPadding: CGFloat { isTV ? 112 : 24 }
    private var verticalBottomPadding: CGFloat { isTV ? 260 : 24 }
    private var sectionSpacing: CGFloat { isTV ? 34 : 22 }
    private var panelSpacing: CGFloat { isTV ? 22 : 14 }
    private var eyebrowSize: CGFloat { isTV ? 18 : 12 }
    private var titleSize: CGFloat { isTV ? 42 : 26 }
    private var seriesTitleSize: CGFloat { isTV ? 34 : 22 }
    private var subtitleSize: CGFloat { isTV ? 25 : 17 }
    private var bodySize: CGFloat { isTV ? 22 : 15 }
    private var captionSize: CGFloat { isTV ? 19 : 13 }
}

private struct AutoPlayToggleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AutoPlayToggleButtonBody(configuration: configuration)
    }
}

private struct AutoPlayToggleButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .foregroundStyle(.white.opacity(isFocused ? 0.92 : 0.54))
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .overlay(
                Capsule()
                    .stroke(.white.opacity(isFocused ? 0.55 : 0), lineWidth: 1.5)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.04 : 1.0))
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(SiloTheme.springAnimation, value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }
}

private struct CountdownRing: View {
    let seconds: Int
    let totalSeconds: Int

    var body: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.12), lineWidth: 3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(verbatim: LocaleFormat.integer(seconds))
                .font(.system(size: textSize, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: ringSize, height: ringSize)
        .accessibilityLabel(Text(.upNextPlayingNextIn(seconds)))
    }

    private var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return max(0, min(1, Double(seconds) / Double(totalSeconds)))
    }

    private var ringSize: CGFloat {
        #if os(tvOS)
        58
        #else
        44
        #endif
    }

    private var textSize: CGFloat {
        #if os(tvOS)
        24
        #else
        17
        #endif
    }
}
#endif
