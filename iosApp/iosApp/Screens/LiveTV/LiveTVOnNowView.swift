#if !os(tvOS)
import SwiftUI

/// Keep one lazy grid under the guide controls. Only visible stations need
/// artwork and a refresh at their next program boundary.
struct LiveTVOnNowView: View {
    let store: LiveTVStore
    let items: [LiveTVOnNowItem]
    let onDetails: (LiveTVChannel, LiveTVGuideBlock) -> Void
    let onWatch: (LiveTVChannel) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let top = "top"

    #if os(iOS)
    /// The last of the store's `onNowTopReads` this grid has shown.
    @State private var topReadShown: Int?
    private static let columnSpacing: CGFloat = 14
    @State private var place = LiveTVRowPlace()
    @State private var width: CGFloat = 0
    private var minimumWidth: CGFloat { typeSize >= .xxLarge ? 285 : (horizontalSizeClass == .compact ? 158 : 220) }
    /// As many as an adaptive column makes of the width.
    private var columnCount: Int { max(1, Int((width + Self.columnSpacing) / (minimumWidth + Self.columnSpacing))) }
    #endif

    private var columns: [GridItem] {
        #if os(iOS)
        return [GridItem(.adaptive(minimum: minimumWidth, maximum: 320), spacing: Self.columnSpacing, alignment: .top)]
        #else
        return [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 16, alignment: .top)]
        #endif
    }

    var body: some View {
        ScrollViewReader { proxy in
            grid.onChange(of: store.onNowResets) {
                // Cards from further down stay until the first ones arrive.
                if store.onNow?.startOffset == 0 { glideToTop(with: proxy) }
            }
            #if os(iOS)
            .onChange(of: store.onNowRows, initial: true) { before, now in
                let isTopRead = topReadShown.map { $0 != store.onNowTopReads } ?? false
                topReadShown = store.onNowTopReads
                if isTopRead {
                    glideToTop(with: proxy)
                } else if before == now || before.openings != now.openings {
                    // A long lineup opens on the channel that is playing.
                    if now.start > 0, let id = store.stream.channel?.id { proxy.scrollTo(id, anchor: .center) }
                } else {
                    place.hold(items.map(\.id), with: proxy)
                }
            }
            .onChange(of: width) {
                place.holdAcrossWidths(items.map(\.id), playing: store.stream.channel?.id, with: proxy)
            }
            #endif
        }
    }

    /// Goes to the first card. From far down, only the last rows go by.
    private func glideToTop(with proxy: ScrollViewProxy) {
        guard !reduceMotion else { return proxy.scrollTo(Self.top, anchor: .top) }
        let last = items.prefix(24)
        let isFar = !last.contains { store.hasOnNowCard($0.id) }
        if isFar, let id = last.last?.id { proxy.scrollTo(id, anchor: .top) }
        Task {
            // The list has to stand there before it can move on.
            if isFar { try? await Task.sleep(for: .milliseconds(40)) }
            withAnimation(.easeInOut(duration: 0.5)) { proxy.scrollTo(Self.top, anchor: .top) }
        }
    }

    private var grid: some View {
        let format = store.format(locale: locale)
        return ScrollView {
            if let page = store.onNow {
                LiveTVNow(store: store) { now in
                    LazyVGrid(columns: columns, spacing: 22) {
                        #if os(iOS)
                        // In the grid, so that it runs only when it is reached.
                        if page.startOffset > 0 {
                            LiveTVPageEnd(store: store, view: .onNow, count: page.items.count, earlier: place)
                                .id(LiveTVRowPlace.earlierRows)
                            // The rest of its row, and what keeps every card in
                            // its column whatever comes above.
                            ForEach(0..<columnCount - 1 + page.startOffset % columnCount, id: \.self) { _ in Color.clear }
                        }
                        #endif
                        ForEach(items) { item in
                            tile(LiveTVOnNowCard(item), format: format, now: now)
                                .onAppear {
                                    store.noteOnNowCard(item.id, visible: true)
                                    if page.hasMoreChannels, page.items.suffix(8).contains(where: { $0.id == item.id }) {
                                        store.loadMore(.onNow)
                                    }
                                }
                                .onDisappear { store.noteOnNowCard(item.id, visible: false) }
                                #if os(iOS)
                                .noted(in: place, as: item.id)
                                #endif
                        }
                        #if os(iOS)
                        if page.hasMoreChannels {
                            LiveTVPageEnd(store: store, view: .onNow, count: page.items.count)
                        }
                        #endif
                    }
                    #if os(iOS)
                    .scrollTargetLayout()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    #else
                    .padding(.horizontal, SiloTheme.safePadding)
                    #endif
                    .padding(.bottom, SiloTheme.largePadding)
                    .id(Self.top)
                }
            }
        }
        #if os(iOS)
        .keepsRows(place, of: store)
        #endif
        .scrollDismissesKeyboard(.immediately)
        .opacity(store.onNowLoad == .loading && store.onNow != nil ? 0.5 : 1)
    }

    private func tile(_ card: LiveTVOnNowCard, format: LiveTVFormat, now: Date) -> some View {
        #if os(iOS)
        let channel = card.channel
        return ZStack(alignment: .topTrailing) {
            Button { onWatch(channel) } label: {
                LiveTVOnNowTile(card: card, format: format, now: now, playing: store.stream.channel?.id == card.id)
            }
            .accessibilityHint(card.state == .nothingOn
                ? Text(.tvPlayerNothingPlayingBody) : Text(.tvChannelWatch(channel.displayName)))
            .contextMenu {
                if let block = card.block {
                    Button(.tvMenuDetails) { onDetails(channel, block) }
                }
                Button { toggleFavorite(channel) } label: {
                    Text(channel.favorite ? LocalizedStringResource.tvMenuRemoveFavorite : .tvMenuAddFavorite)
                }
            }

            // Sibling buttons keep touches and VoiceOver actions separate
            // from the main button, including when a station cannot tune.
            VStack(alignment: .trailing, spacing: 0) {
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .allowsHitTesting(false)
                    .overlay(alignment: .topTrailing) {
                        Button { toggleFavorite(channel) } label: {
                            Image(systemName: channel.favorite ? "star.fill" : "star")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(channel.favorite ? Color.yellow : Color.white)
                                .frame(width: 28, height: 28)
                                .background(.black.opacity(0.68), in: Circle())
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text(channel.favorite ? LocalizedStringResource.tvMenuRemoveFavorite : .tvMenuAddFavorite))
                        .accessibilityValue(Text(verbatim: channel.displayName))
                    }
                if let block = card.block {
                    Button { onDetails(channel, block) } label: {
                        Image(systemName: "info.circle").font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44, alignment: .trailing)
                            .padding(.trailing, 5)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(.tvMenuDetails))
                    .accessibilityValue(Text(verbatim: card.heading ?? channel.displayName))
                    .padding(.top, -4)
                }
            }
        }
        .buttonStyle(.plain)
        // One group, so a card's buttons are read before the next card's.
        .accessibilityElement(children: .contain)
        #else
        return LiveTVOnNowCardView(card: card, format: format, now: now,
                                   onWatch: onWatch, onDetails: onDetails, onToggleFavorite: toggleFavorite)
        #endif
    }

    private func toggleFavorite(_ channel: LiveTVChannel) {
        Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
    }
}

#if os(macOS)
/// One channel's card: its picture with the channel's badge and time on it,
/// then what is on, its facts, the two actions and what follows.
struct LiveTVOnNowCardView: View {
    let card: LiveTVOnNowCard
    let format: LiveTVFormat
    let now: Date
    let onWatch: (LiveTVChannel) -> Void
    let onDetails: (LiveTVChannel, LiveTVGuideBlock) -> Void
    let onToggleFavorite: (LiveTVChannel) -> Void

    @Environment(\.locale) private var locale

    /// Keep the action row aligned across cards with one and two line titles.
    @ScaledMetric(relativeTo: .headline) private var metadataHeight: CGFloat = 104

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            picture
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    chips
                    if card.state == .nothingOn, card.upNext == nil {
                        Text(.tvPlayerNothingPlayingBody)
                            .font(.caption)
                            .foregroundStyle(Color.siloSecondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minHeight: metadataHeight, alignment: .topLeading)
                actions
            }
            .padding(14)
            Divider().opacity(0.4)
            upNext
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .background(
            RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: Picture

    private var picture: some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                LiveTVCardImage(card: card)
            }
            .overlay {
                // The badge and the times stay readable on any picture.
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.55), location: 0),
                        .init(color: .clear, location: 0.35),
                        .init(color: .clear, location: 0.55),
                        .init(color: .black.opacity(0.8), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .overlay(alignment: .top) { badgeRow }
            .overlay(alignment: .bottom) { timeRow }
            .clipped()
    }

    private var badgeRow: some View {
        HStack(spacing: 8) {
            if let left = card.minutesLeft(at: now) {
                Text(.tvProgressTimeLeft(format.duration(minutes: left)))
                    .monospacedDigit()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.72), in: Capsule())
            } else if card.state != .onAir {
                Text(.tvOnNowOffAir)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.72), in: Capsule())
            }
            Spacer(minLength: 4)
            Button {
                onToggleFavorite(card.channel)
            } label: {
                Image(systemName: card.channel.favorite ? "star.fill" : "star")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(card.channel.favorite ? Color.yellow : Color.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.black.opacity(0.6)))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Names the channel, so a list of cards is not a list of
            // identical buttons.
            .accessibilityLabel(Text(verbatim: [
                AppLanguage.string(card.channel.favorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite, locale: locale),
                card.channel.displayName,
            ].joined(separator: ", ")))
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(.white)
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .padding(.top, 2)
    }

    @ViewBuilder
    private var timeRow: some View {
        if let start = card.start, let end = card.end, let progress = card.progress(at: now) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: format.zonedTimeRange(start, end))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.5)
                        Rectangle().fill(card.channel.liveTint).frame(width: proxy.size.width * progress)
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
            }
        }
    }

    // MARK: Text

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                LiveTVChannelTile(channel: card.channel, size: 22)
                Text(verbatim: card.channel.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            Text(verbatim: card.heading ?? AppLanguage.string(.tvOnNowReasonNoProgram, locale: locale))
                .font(.headline)
                .marked(card.mark(at: now))
                .foregroundStyle(card.state == .onAir ? Color.siloOnSurface : Color.siloSecondaryText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .accessibilityAddTraits(.isHeader)
            if let line = format.secondLine(card) {
                Text(verbatim: line)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var chips: some View {
        let runtime = card.runtimeMinutes.map(format.duration(minutes:))
        if card.rating != nil || runtime != nil {
            HStack(spacing: 6) {
                if let rating = card.rating { LiveTVChip(text: rating, isStrong: true) }
                if let runtime { LiveTVChip(text: runtime) }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                onWatch(card.channel)
            } label: {
                Label(AppLanguage.string(card.state == .onAir ? .tvDetailWatch : .tvMenuWatch, locale: locale),
                      systemImage: card.state == .onAir ? "play.fill" : "clock")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.black)
            .background(Capsule().fill(Color.siloOnSurface))
            .accessibilityLabel(Text(.tvChannelWatch(card.channel.displayName)))

            if let block = card.block {
                Button {
                    onDetails(card.channel, block)
                } label: {
                    Text(.tvOnNowDetails)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .frame(minHeight: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.siloOnSurface)
                .background(Capsule().fill(Color.white.opacity(0.1)))
                .accessibilityLabel(Text(verbatim: [
                    AppLanguage.string(.tvOnNowDetails, locale: locale), card.heading ?? card.channel.displayName,
                ].joined(separator: ", ")))
            }
        }
        .padding(.top, 2)
    }

    private var upNext: some View {
        HStack(spacing: 8) {
            if let next = card.upNext {
                // One message, so a translation can order its parts.
                Text(.tvOnNowNext(format.zonedTime(next.start), AppLanguage.isolated(next.title)))
                    .foregroundStyle(Color.siloOnSurface.opacity(0.8))
                    .lineLimit(1)
            } else {
                Text(.tvOnNowNothingNext)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

#endif

/// A small fact of a program: its rating, its length, "New".
struct LiveTVChip: View {
    let text: String
    var isStrong = false

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(isStrong ? .bold : .medium))
            .foregroundStyle(isStrong ? Color.siloOnSurface : Color.siloSecondaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
            )
            .lineLimit(1)
    }
}
#endif
