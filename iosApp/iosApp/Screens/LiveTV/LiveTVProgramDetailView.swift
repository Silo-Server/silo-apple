import SwiftUI

/// What the details of one guide block show beyond the guide's own row: the
/// catalog item its slot plays, for the description and artwork.
@MainActor
@Observable
final class LiveTVProgramDetailModel {
    private(set) var item: ItemDetail?
    private var guideDescription: String?
    var overview: String? {
        item?.overview?.liveTVNonblank ?? guideDescription
    }
    private(set) var contentId: String?
    private(set) var isLoading = false

    /// Reads the program whole, then the catalog item the acting profile
    /// gets. A program the profile may not play simply shows no description.
    func load(programId: String?, store: LiveTVStore) async {
        guard let programId, item == nil, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        guard let program = try? await store.program(programId) else { return }
        guideDescription = program.description
        guard let mediaItemId = program.mediaItemId, !mediaItemId.isEmpty else { return }
        item = try? await SiloAPI.shared.itemDetail(contentId: mediaItemId)
        contentId = item == nil ? nil : mediaItemId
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
/// channel's favorite mark, and the way to the title in the library.
struct LiveTVProgramDetailView: View {
    let selection: LiveTVProgramSelection
    let store: LiveTVStore
    let onWatch: (LiveTVChannel) -> Void
    let onOpenInLibrary: (String) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var model = LiveTVProgramDetailModel()
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @Environment(SiloControlClient.self) private var siloControl
    @State private var choosesTV = false
    #endif

    /// The channel as the store holds it now, so the star follows a toggle.
    private var channel: LiveTVChannel {
        store.channel(selection.channel.id) ?? selection.channel
    }

    private func metadata(format: LiveTVFormat) -> String? {
        guard let program = selection.block.detailProgram else { return nil }
        let info = selection.summary(store: store)
        let kind = program.programKind.map { AppLanguage.string($0.name, locale: locale) }
        let genre = info?.genres?.first ?? program.categories?.first
        let parts = [
            // Not said twice where the kind's label already does.
            genre?.caseInsensitiveCompare(kind ?? "") == .orderedSame ? nil : genre,
            (info?.year ?? program.year).map(String.init),
            info?.contentRating ?? program.rating,
            info?.runtime.map(format.duration(minutes:)),
        ].compactMap { $0?.liveTVNonblank }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") // i18n-ignore: program metadata separator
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
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    layout {
                        if let poster = model.item?.posterUrl?.liveTVNonblank {
                            AsyncImageView(
                                url: poster, thumbhash: model.item?.posterThumbhash,
                                targetSize: CGSize(width: 96, height: 144), contentMode: .fit
                            )
                            .frame(width: 96, height: 144)
                            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.smallCornerRadius, style: .continuous))
                            .accessibilityHidden(true)
                        } else if let image = block.detailProgram?.imageUrl?.liveTVNonblank {
                            LiveTVProgramArtwork(url: image, thumbhash: nil, targetWidth: 160)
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
                            if let program = block.detailProgram, let line = format.episodeLine(program) {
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
                                if let kind = block.detailProgram?.programKind { LiveTVKindLabel(kind: kind) }
                                if let facts = metadata(format: format) { Text(verbatim: facts) }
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
                    } else if let overview = model.overview ?? selection.summary(store: store)?.overview, !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(.body)
                            .foregroundStyle(Color.siloOnSurface.opacity(0.9))
                    } else if model.isLoading {
                        ProgressView()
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

    #if os(iOS)
    /// A TV, or another phone or tablet, in place of this device.
    private var playOnButton: some View {
        Button { choosesTV = true } label: {
            Image(systemName: "appletvremote.gen4.fill")
                .font(.headline)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
        .background(Circle().fill(Color.white.opacity(0.1)))
        .accessibilityLabel(Text(.castPickerPlayOnSiloTv))
        .accessibilityIdentifier("channel.play-on")
        .sheet(isPresented: $choosesTV) {
            SiloControlTargetPickerView(request: nil, channel: channel, controller: siloControl)
        }
    }
    #endif

    private func actions(hasProgram: Bool) -> some View {
        let channel = channel
        return VStack(alignment: .leading, spacing: 10) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) { channelButtons(channel, hasProgram: hasProgram) }
            } else {
                // Without its word the star makes room for the other two.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { channelButtons(channel, hasProgram: hasProgram).lineLimit(1) }
                    HStack(spacing: 10) { channelButtons(channel, hasProgram: hasProgram, favoriteHasWord: false).lineLimit(1) }
                    VStack(alignment: .leading, spacing: 10) { channelButtons(channel, hasProgram: hasProgram) }
                }
            }
            if let contentId = model.contentId {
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

    @ViewBuilder
    private func channelButtons(_ channel: LiveTVChannel, hasProgram: Bool, favoriteHasWord: Bool = true) -> some View {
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

        Button {
            Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
        } label: {
            Group {
                if favoriteHasWord {
                    Label(
                        AppLanguage.string(.tvDetailFavorite, locale: locale),
                        systemImage: channel.favorite ? "star.fill" : "star"
                    )
                } else {
                    Image(systemName: channel.favorite ? "star.fill" : "star")
                }
            }
            .font(.headline)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(channel.favorite ? LocalizedStringResource.tvMenuRemoveFavorite : .tvMenuAddFavorite))
        .foregroundStyle(channel.favorite ? Color.yellow : Color.siloOnSurface)
        .background(Capsule().fill(Color.white.opacity(0.1)))
        #if os(iOS)
        playOnButton
        #endif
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
