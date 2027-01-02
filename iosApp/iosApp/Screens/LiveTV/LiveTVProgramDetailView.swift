import SwiftUI

/// What the details of one guide block show beyond the guide's own row: the
/// program read whole and, for a scheduled slot, the catalog item it plays.
@MainActor
@Observable
final class LiveTVProgramDetailModel {
    private(set) var details: LiveTVProgramDetails?
    private var item: ItemDetail?
    private(set) var contentId: String?
    private(set) var isLoading = false
    /// The program was read, or could not be.
    private(set) var hasRead = false
    @ObservationIgnored private let readItem: (String) async throws -> ItemDetail

    init(readItem: @escaping (String) async throws -> ItemDetail = { try await SiloAPI.shared.itemDetail(contentId: $0) }) {
        self.readItem = readItem
    }

    var overview: String? {
        details?.program.description?.liveTVNonblank ?? item?.overview?.liveTVNonblank
    }

    /// The guide's own poster, else the library's.
    var poster: (url: String, thumbhash: String?)? {
        if let url = details?.posterUrl?.liveTVNonblank { return (url, nil) }
        if let url = details?.summary?.posterUrl?.liveTVNonblank { return (url, details?.summary?.posterThumbhash) }
        return item?.posterUrl?.liveTVNonblank.map { ($0, item?.posterThumbhash) }
    }

    /// Reads the program whole. An older server leaves the library's part to
    /// the catalog item, which only a profile that may see it gets.
    func load(programId: String?, store: LiveTVStore) async {
        guard let programId, details == nil, !isLoading else { return }
        isLoading = true
        defer {
            isLoading = false
            hasRead = true
        }
        guard let answer = try? await store.programDetails(programId) else { return }
        details = answer
        guard let mediaItemId = answer.program.mediaItemId, !mediaItemId.isEmpty else { return }
        if answer.summary == nil {
            item = try? await readItem(mediaItemId)
            guard item != nil else { return }
        }
        contentId = mediaItemId
    }
}

extension LiveTVGuideBlock {
    func whenLabel(format: LiveTVFormat, now: Date) -> String {
        let range = format.zonedTimeRange(shownRange.start, shownRange.end)
        guard !LiveTVTimeZone.isSameDay(shownRange.start, now, in: format.zone) else { return range }
        return "\(format.shortDay(shownRange.start)) · \(range)" // i18n-ignore: punctuation between a day and its times
    }
}

@MainActor
extension LiveTVProgramSelection {
    /// What is on a channel now. Nil in a gap, or where no listing names it.
    static func onNow(_ channel: LiveTVChannel?, store: LiveTVStore) -> Self? {
        guard let channel, let block = store.nowAndNext(for: channel.id).now, block.detailProgram != nil else { return nil }
        return Self(channel: channel, block: block)
    }

    func info(_ model: LiveTVProgramDetailModel, summary: LiveTVProgramSummary?) -> LiveTVProgramInfo? {
        block.detailProgram.map {
            LiveTVProgramInfo(program: $0, details: model.details, summary: summary, isLive: channel.isLive)
        }
    }

    func summary(store: LiveTVStore) -> LiveTVProgramSummary? {
        guard let program = block.detailProgram else { return nil }
        if let current = store.currentItem(for: channel.id, at: store.serverNow)?.now, current.program.id == program.id,
           let summary = current.summary { return summary }
        return program.mediaItemId.flatMap { store.guide?.summaries[$0] }
    }

    /// Only use the live card if it still describes the selected broadcast.
    /// A sheet can outlive a refresh or an entire program.
    func nextProgram(at now: Date, store: LiveTVStore, locale: Locale) -> LiveTVOnNowCard.UpNext? {
        guard let following = store.nextBlock(after: block, at: now),
              let title = following.gridTitle(locale: locale) else { return nil }
        let nextSummary = store.currentItem(for: channel.id, at: now)?.next?.summary
            ?? following.detailProgram?.mediaItemId.flatMap { store.guide?.summaries[$0] }
        return .init(start: following.shownRange.start, title: nextSummary?.heading ?? title)
    }
}

#if !os(tvOS)
/// The details of one program: what it is, when it is on, Watch, the
/// channel's favorite mark, and the way to the title in the library. Over the
/// player the channel is on already, so it has neither of the two ways out.
struct LiveTVProgramDetailView: View {
    let selection: LiveTVProgramSelection
    let store: LiveTVStore
    var onWatch: ((LiveTVChannel) -> Void)?
    var onOpenInLibrary: ((String) -> Void)?

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var model = LiveTVProgramDetailModel()
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The channel as the store holds it now, so the star follows a toggle.
    private var channel: LiveTVChannel {
        let id = selection.channel.id
        return store.channel(id) ?? store.watchedChannel(id) ?? selection.channel
    }

    var body: some View {
        LiveTVNow(store: store) { now in detail(at: now) }
            .task { await model.load(programId: selection.block.detailProgram?.id, store: store) }
    }

    @ViewBuilder
    private func detail(at now: Date) -> some View {
        let format = store.format(locale: locale)
        let block = selection.block
        let hasProgram = block.hasListing
        let isNow = block.start <= now && block.end > now
        let next = block.isUnlisted ? nil : selection.nextProgram(at: now, store: store, locale: locale)
        // What the guide holds comes first, so its pictures are not read twice.
        let summary = selection.summary(store: store) ?? model.details?.summary
        let info = selection.info(model, summary: summary)
        let poster = summary?.posterUrl?.liveTVNonblank.map { ($0, summary?.posterThumbhash) } ?? model.poster.map { ($0.url, $0.thumbhash) }
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    layout {
                        if let poster {
                            AsyncImageView(
                                url: poster.0, thumbhash: poster.1,
                                targetSize: CGSize(width: 96, height: 144), contentMode: .fit
                            )
                            .frame(width: 96, height: 144)
                            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.smallCornerRadius, style: .continuous))
                            .accessibilityHidden(true)
                        } else if let image = block.detailProgram?.imageUrl?.liveTVNonblank {
                            Group {
                                // A poster may take its place, so wait instead of loading both.
                                if model.hasRead || !LiveTVFeatureStore.shared.hasProgramDetails {
                                    LiveTVProgramArtwork(url: image, thumbhash: nil, targetWidth: 160)
                                } else {
                                    Color.white.opacity(0.05)
                                }
                            }
                            .frame(width: 112, height: 63)
                            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.smallCornerRadius, style: .continuous))
                            .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                LiveTVChannelTile(channel: channel, size: 24)
                                Text(verbatim: channel.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                            Text(verbatim: block.gridTitle(locale: locale) ?? AppLanguage.string(.tvGuideNothingScheduled, locale: locale))
                                .font(.title2.bold())
                                .marked(block.detailProgram?.mark(at: now))
                                .foregroundStyle(Color.siloOnSurface)
                                .accessibilityAddTraits(.isHeader)
                            if let program = block.detailProgram, let line = format.episodeLine(program, summary: summary) {
                                Text(verbatim: line)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                            HStack(spacing: 8) {
                                if isNow, hasProgram {
                                    Text(.tvGuideOnNow)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(Color.black)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(Color.siloOnSurface))
                                }
                                if hasProgram {
                                    Text(verbatim: block.whenLabel(format: format, now: now))
                                        .font(.subheadline)
                                        .foregroundStyle(Color.siloSecondaryText)
                                }
                            }
                            Group {
                                if let info { LiveTVProgramFacts(info: info, format: format) }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.siloSecondaryText)
                        }
                        Spacer(minLength: 0)
                    }

                    if isNow, hasProgram {
                        let range = block.shownRange
                        HStack(spacing: 10) {
                            ProgressView(value: liveTVProgress(start: range.start, end: range.end, now: now))
                                .tint(channel.liveTint)
                            Text(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: range.end, at: now))))
                                .font(.caption).monospacedDigit()
                        }
                    }
                    if let next {
                        Text(.tvOnNowNext(format.zonedTime(next.start), AppLanguage.isolated(next.title)))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.siloOnSurface)
                    }
                    actions(hasProgram: hasProgram)

                    if block.isUnlisted {
                        Text(.tvDetailNoListingsBody).font(.body).foregroundStyle(Color.siloSecondaryText)
                    } else if !hasProgram {
                        Text(isNow && !channel.isLive && next == nil
                            ? LocalizedStringResource.tvPlayerNothingPlayingBody : .tvDetailNothingScheduledBody)
                            .font(.body)
                            .foregroundStyle(Color.siloSecondaryText)
                    } else if let overview = model.overview ?? summary?.overview?.liveTVNonblank {
                        Text(verbatim: overview)
                            .font(.body)
                            .foregroundStyle(Color.siloOnSurface.opacity(0.9))
                    } else if model.isLoading {
                        ProgressView()
                    }
                    if let info, LiveTVProgramCredits.hasContent(info) {
                        LiveTVProgramCredits(info: info, locale: locale).font(.subheadline)
                    }
                }
                .padding(SiloTheme.largePadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.siloSurface.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 460, minHeight: 380)
        #endif
        .preferredColorScheme(.dark)
    }

    private func actions(hasProgram: Bool) -> some View {
        let channel = channel
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return VStack(alignment: .leading, spacing: 10) {
            layout {
                if let onWatch {
                    Button {
                        onWatch(channel)
                    } label: {
                        Label(
                            AppLanguage.string(.tvMenuWatch, locale: locale),
                            systemImage: hasProgram ? "play.fill" : "clock"
                        )
                        .font(.headline)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.black)
                    .background(Capsule().fill(Color.siloOnSurface))
                }

                Button {
                    Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
                } label: {
                    Label(
                        AppLanguage.string(.tvDetailFavorite, locale: locale),
                        systemImage: channel.favorite ? "star.fill" : "star"
                    )
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(channel.favorite ? LocalizedStringResource.tvMenuRemoveFavorite : .tvMenuAddFavorite))
                .foregroundStyle(channel.favorite ? Color.yellow : Color.siloOnSurface)
                .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            if let contentId = model.contentId, let onOpenInLibrary {
                Button {
                    onOpenInLibrary(contentId)
                } label: {
                    Label(AppLanguage.string(.tvDetailOpenInLibrary, locale: locale), systemImage: "rectangle.stack")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.siloOnSurface)
                .frame(minHeight: 44)
            }
        }
    }
}

/// Every collection the profile could show, with a switch for each.
struct LiveTVCollectionsView: View {
    let store: LiveTVStore

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let collections = store.manageableCollections {
                    if collections.isEmpty {
                        EmptyStateView(
                            icon: "square.stack.3d.up",
                            title: AppLanguage.string(.tvCollectionsEmpty, locale: locale)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            Section {
                                ForEach(collections) { collection in
                                    Toggle(isOn: Binding(
                                        get: { !collection.hidden },
                                        set: { shown in
                                            Task { await store.setCollectionHidden(collection, hidden: !shown) }
                                        }
                                    )) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: collection.name)
                                            Text(.tvCollectionsChannelCount(collection.channelCount ?? collection.channelIds.count))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            } footer: {
                                Text(.tvCollectionsDescription)
                            }
                        }
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(Text(.tvCollectionsTitle))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
        .preferredColorScheme(.dark)
        .task { await store.loadManageableCollections() }
        .onDisappear { store.closeManageableCollections() }
    }
}
#endif
