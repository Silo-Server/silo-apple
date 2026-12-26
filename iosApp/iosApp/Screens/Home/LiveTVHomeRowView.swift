import SwiftUI

/// A Home preview links to its filter as well as to individual stations.
struct LiveTVHomeRowView: View {
    let rail: LiveTVHomeRail
    let open: (LiveTVHomeDestination) -> Void
    @Environment(\.locale) private var locale

    #if os(tvOS)
    var isFirst = false
    var isTopMenuFocused = false
    var focusRequest = 0
    var mayClaimFocus: () -> Bool = { false }
    var onMoveUp: (() -> Void)?
    var onFocus: ((LiveTVOnNowItem?) -> Void)?
    @FocusState private var focusedID: String?
    private let cardInputs = TVFocusInputs()
    private let width: CGFloat = 380
    private let gap: CGFloat = 20
    private let gutter: CGFloat = SiloTheme.safePadding
    #else
    @Environment(\.homeFeedCardWidths) private var cardWidths
    private var width: CGFloat { max(230, cardWidths?.still ?? HomeFeedMetrics.stillWidth) }
    private let gap = HomeFeedMetrics.cardSpacing
    private let gutter = HomeFeedMetrics.gutter
    #endif

    var body: some View {
        let title = rail.title(locale: locale)
        VStack(alignment: .leading, spacing: 12) {
            #if os(tvOS)
            Text(verbatim: title)
                .font(.siloHeadline)
                .lineLimit(1)
                .padding(.horizontal, gutter)
                .accessibilityAddTraits(.isHeader)
            #else
            HomeSectionHeader(title: title, icon: "tv", action: { open(rail.destination) })
            #endif
            #if os(tvOS)
            ScrollViewReader { proxy in
                strip(title)
                    .padding(.horizontal, gutter)
                    .scrollClipDisabled()
                    .focusSection()
                    .applyDefaultFirstItemFocus(
                        enabled: isFirst, binding: $focusedID, firstItemId: rail.items.first?.id,
                        priority: isTopMenuFocused ? .userInitiated : .automatic
                    )
                    .task(id: focusRequest) {
                        guard isFirst, focusRequest > 0, mayClaimFocus(), let id = rail.items.first?.id else { return }
                        // Re-entering a scrolled lazy row needs its first card mounted.
                        proxy.scrollTo(id, anchor: .leading)
                        await Task.yield()
                        guard !Task.isCancelled, mayClaimFocus() else { return }
                        focusedID = id
                    }
                    .onChange(of: focusedID) { _, id in
                        if let id { onFocus?(rail.items.first { $0.id == id }) }
                    }
                    .modifier(TVRowMoveHandler(onMoveUp: isFirst ? onMoveUp : nil, onMoveDown: nil))
            }
            #else
            strip(title)
                .contentMargins(.horizontal, gutter, for: .scrollContent)
                .mediaRailScrolling()
            #endif
        }
    }

    private func strip(_ title: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: gap) {
                ForEach(rail.items) { item in
                    #if os(tvOS)
                    TVFocusContent(inputs: cardInputs, context: locale) { button(item) }
                        .equatable()
                    #else
                    button(item)
                    #endif
                }
                SectionExploreAllCard(
                    size: CGSize(width: width, height: width * 9 / 16),
                    rowTitle: title, focusedItemId: focusBinding
                ) { open(rail.destination) }
            }
            #if os(tvOS)
            .padding(.vertical, SiloTheme.Skyline.rowBandCardVerticalPadding)
            #else
            .scrollTargetLayout()
            .phoneMediaRailBounds(includePad: true)
            .mouseDragScrolling()
            #endif
        }
    }

    private var focusBinding: FocusState<String?>.Binding? {
        #if os(tvOS)
        $focusedID
        #else
        nil
        #endif
    }

    private func button(_ item: LiveTVOnNowItem) -> some View {
        let card = LiveTVOnNowCard(item)
        return Button { open(rail.opening(item)) } label: {
            TimelineView(.periodic(from: .now, by: 30)) { clock in
                let now = clock.date.addingTimeInterval(rail.clockOffset)
                let format = LiveTVFormat(zone: rail.timeZone, locale: locale)
                #if os(tvOS)
                Face { focused in
                    LiveTVOnNowTile(card: card, format: format, now: now,
                                    playing: LiveTVStore.shared.stream.channel?.id == item.id,
                                    focused: focused, homeRow: true)
                }
                #else
                LiveTVOnNowTile(card: card, format: format, now: now, playing: false, homeRow: true)
                #endif
            }
            .frame(width: width)
        }
        #if os(tvOS)
        .buttonStyle(.siloFlat)
        .focused($focusedID, equals: item.id)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityHint(rail.opening(item).channel == nil
            ? Text(.tvViewOnNow) : Text(.tvChannelWatch(item.channel.displayName)))
    }

    #if os(tvOS)
    /// Reads native focus itself, so a move redraws two cards and not the row.
    private struct Face<Tile: View>: View {
        @ViewBuilder let tile: (_ focused: Bool) -> Tile
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            tile(isFocused)
                .padding(10)
                .background(isFocused ? Color.white : .clear, in: RoundedRectangle(cornerRadius: 24))
                .scaleEffect(isFocused ? 1.04 : 1)
        }
    }
    #endif
}
