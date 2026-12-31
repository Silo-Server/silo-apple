#if os(tvOS)
import SwiftUI

struct TVLiveTVCardFace: View {
    let card: LiveTVOnNowCard
    let format: LiveTVFormat
    let now: Date
    @Environment(\.isFocused) private var hasFocus
    @Environment(\.isTVMenuOpen) private var isMenuOpen

    var body: some View {
        let isFocused = hasFocus || isMenuOpen
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        LiveTVOnNowTile(card: card, format: format, now: now,
                        playing: false, focused: isFocused)
            .padding(8)
            .background(isFocused ? Color.white : .clear, in: shape)
            .scaleEffect(isFocused ? 1.035 : 1)
            .animation(.easeOut(duration: 0.13), value: isFocused)
    }
}

/// A later program a search found. The program leads, since the channel shows
/// something else now.
private struct TVLiveTVLaterFace: View {
    let channel: LiveTVChannel
    let found: LiveTVOnNowCard.UpNext
    let format: LiveTVFormat
    let now: Date
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let ink: Color = isFocused ? .black : .siloOnSurface
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: format.start(of: found, now: now))
                .font(.system(size: 23, weight: .semibold)).monospacedDigit()
                .foregroundStyle(ink.opacity(0.72))
            Text(verbatim: found.title)
                .font(.system(size: 27, weight: .bold)).foregroundStyle(ink)
                .lineLimit(2, reservesSpace: true)
            HStack(spacing: 8) {
                LiveTVChannelTile(channel: channel, size: 30)
                Text(verbatim: channel.displayName)
                    .font(.system(size: 23, weight: .medium)).foregroundStyle(ink.opacity(0.82))
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isFocused ? Color.white : Color.white.opacity(0.08), in: shape)
        .scaleEffect(isFocused ? 1.035 : 1)
        .animation(.easeOut(duration: 0.13), value: isFocused)
        .accessibilityElement(children: .combine)
    }
}

/// What a search found, by how it was found.
struct TVLiveTVSearchResults {
    /// By name, call sign or number.
    var channels: [LiveTVOnNowItem] = []
    /// By the program on air.
    var onNow: [LiveTVOnNowItem] = []
    /// By a program that starts within a day.
    var later: [LiveTVOnNowItem] = []

    init(_ items: [LiveTVOnNowItem]) {
        for item in items {
            if item.channel.matched?.upcoming != nil {
                later.append(item)
            } else if item.channel.matched?.by == "program" {
                onNow.append(item)
            } else {
                channels.append(item)
            }
        }
    }
}

enum TVLiveTVSearchChoice {
    /// The guide, narrowed to the search.
    case list(String)
    case watch(LiveTVChannel)
    /// The guide at a program that starts later.
    case program(LiveTVChannel, Date)
}

/// The native tvOS keyboard shares the screen with what the search finds:
/// channels, programs on now and programs later, a row for each. Back discards
/// the draft. The guide action applies it to the whole lineup.
struct TVLiveTVSearch: View {
    let store: LiveTVStore
    /// The flag says that the guide's own filter was left out.
    let choose: (TVLiveTVSearchChoice, Bool) -> Void
    @Environment(\.locale) private var locale
    @FocusState private var cancelFocused: Bool
    @State private var query: String
    @State private var matches: LiveTVOnNowPage?
    /// The request `matches` answers. They stay up while the next one is read.
    @State private var answered: Request?
    /// The last terms whose search answered, failed or took too long.
    @State private var settled: String
    @State private var everywhere = false
    @State private var failed = false
    @State private var retry = 0

    /// A row holds this many. The guide action lists the rest.
    private static let rowLimit = 24
    private static let cardWidth: CGFloat = 340

    private struct Request: Equatable {
        let terms: String
        let everywhere: Bool
        let retry: Int
    }

    init(store: LiveTVStore, choose: @escaping (TVLiveTVSearchChoice, Bool) -> Void) {
        self.store = store
        self.choose = choose
        _query = State(initialValue: store.listing.search)
        _settled = State(initialValue: LiveTVListing.terms(store.listing.search))
    }

    private var terms: String { LiveTVListing.terms(query) }
    private var request: Request { Request(terms: terms, everywhere: everywhere, retry: retry) }
    /// A letter just went in. Nothing below the keyboard takes focus until its
    /// search settles, or focus could leave the keyboard between two letters.
    private var typing: Bool { !terms.isEmpty && settled != terms }
    private var narrowed: Bool { store.filter != .all || store.listing.completeScope != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                    .padding(.horizontal, 12)
                    .focusSection()
                if let matches, !matches.items.isEmpty {
                    results(TVLiveTVSearchResults(matches.items))
                } else if failed {
                    Button(.commonRetry) { retry &+= 1 }
                } else if let matches, answered == request {
                    EmptyStateView(icon: "magnifyingglass", title: AppLanguage.string(
                        matches.searchPartial == true ? .tvSearchCheckingPrograms : .searchEmpty, locale: locale
                    ))
                    .padding(.top, 64)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 64)
                }
                let destination = store.tvGuideView
                Button { choose(.list(terms), everywhere) } label: {
                    HStack(spacing: 14) {
                        Label(AppLanguage.string(destination.tvTitle, locale: locale), systemImage: destination.tvSymbol)
                        Image(systemName: "chevron.forward").font(.system(size: 18, weight: .bold))
                    }
                    .font(.system(size: 25, weight: .semibold))
                }
                .buttonBorderShape(.capsule)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 30)
            .frame(maxWidth: 1680)
            .disabled(typing)
        }
        .tvCatalogGridWidthFitting()
        .safeAreaPadding(.horizontal, 56)
        .toolbar(.hidden, for: .navigationBar)
        // Results follow the typing, so the keyboard's own Search or Done has
        // nothing left to do. It must not close the page.
        .siloSearchable(text: $query, prompt: AppLanguage.string(.tvPlayerChannels, locale: locale))
        .siloPageBackground()
        .onExitCommand { store.tvPanel = nil }
        .task(id: request) { [request] in
            failed = false
            if !request.terms.isEmpty {
                do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await load(request)
        }
        .task(id: terms) { [terms] in
            // A slow server must not keep the viewer on the keyboard.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            settled = terms
        }
    }

    private var header: some View {
        HStack(spacing: 20) {
            Text(.tvTitle).font(.system(size: 36, weight: .bold))
            if narrowed {
                scope(store.filterSummary(locale: locale),
                      icon: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease", everywhere: false)
                scope(AppLanguage.string(.tvGuideAll, locale: locale), icon: "rectangle.stack", everywhere: true)
            }
            Spacer()
            if !query.isEmpty {
                Button {
                    // Clear disappears with the query. Keep a focus
                    // target next to the keyboard as results reload.
                    cancelFocused = true
                    query = ""
                } label: {
                    Label(.settingsSearchClear, systemImage: "xmark")
                        .font(.system(size: 23, weight: .semibold))
                }
                .buttonBorderShape(.capsule)
            }
            Button { store.tvPanel = nil } label: {
                Text(.commonCancel).font(.system(size: 23, weight: .semibold))
            }
            .buttonBorderShape(.capsule)
            .focused($cancelFocused)
        }
    }

    /// Search the channels the guide is narrowed to, or all of them.
    private func scope(_ title: String, icon: String, everywhere choice: Bool) -> some View {
        Button { everywhere = choice } label: {
            Label(title, systemImage: choice == everywhere ? "checkmark" : icon)
                .font(.system(size: 23, weight: .semibold)).lineLimit(1)
        }
        .buttonBorderShape(.capsule)
        .accessibilityAddTraits(choice == everywhere ? .isSelected : [])
    }

    private func results(_ found: TVLiveTVSearchResults) -> some View {
        LiveTVNow(store: store) { now in
            VStack(alignment: .leading, spacing: 28) {
                row(.tvPlayerChannels, found.channels) { watchCard($0, now: now) }
                row(.tvGuideOnNow, found.onNow) { watchCard($0, now: now) }
                row(.tvGuideLater, found.later) { laterCard($0, now: now) }
            }
        }
    }

    @ViewBuilder
    private func row<Card: View>(
        _ title: LocalizedStringResource, _ items: [LiveTVOnNowItem], @ViewBuilder card: @escaping (LiveTVOnNowItem) -> Card
    ) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 29, weight: .bold))
                    .padding(.horizontal, 12)
                    .accessibilityAddTraits(.isHeader)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 20) {
                        ForEach(items.prefix(Self.rowLimit)) { item in
                            card(item).buttonStyle(.siloFlat).frame(width: Self.cardWidth)
                        }
                    }
                    // Room for the focused card to grow inside the row's edges.
                    .padding(12)
                }
            }
            // A short row can end to the left of the control above it.
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
    }

    private func watchCard(_ item: LiveTVOnNowItem, now: Date) -> some View {
        let card = LiveTVOnNowCard(item)
        return Button { choose(.watch(item.channel), everywhere) } label: {
            TVLiveTVCardFace(card: card, format: store.format(locale: locale), now: now)
        }
        .accessibilityHint(Text(card.state == .nothingOn && !card.channel.isLive
            ? .tvPlayerNothingPlayingBody : .tvChannelWatch(card.channel.displayName)))
    }

    /// Tuning now would show another program. The guide shows when this one is on.
    @ViewBuilder
    private func laterCard(_ item: LiveTVOnNowItem, now: Date) -> some View {
        if let found = item.channel.matched?.upcoming {
            Button { choose(.program(item.channel, found.start), everywhere) } label: {
                TVLiveTVLaterFace(channel: item.channel, found: found, format: store.format(locale: locale), now: now)
            }
            .accessibilityHint(Text(.tvGuideGuide))
        }
    }

    private func load(_ asked: Request) async {
        do {
            try await store.previewTVSearch(asked.terms, everywhere: asked.everywhere) { page in
                guard asked == request else { return }
                matches = page
                answered = asked
                settled = asked.terms
            }
        } catch {
            guard !Task.isCancelled, asked == request else { return }
            // Nothing found so far is no answer once nobody asks again, and
            // what an earlier search found is not this one's.
            if answered != asked || matches?.items.isEmpty == true { matches = nil }
            failed = true
            settled = asked.terms
        }
    }
}
#endif
