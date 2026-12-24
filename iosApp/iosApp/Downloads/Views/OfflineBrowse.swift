#if !os(tvOS)
import SwiftUI

// MARK: - Series browse

/// Offline series browse: a season/episode list scoped to downloaded
/// content, reachable from the Downloads Manager. Rendered entirely from
/// `DownloadManager.seriesGroup(forSeriesId:)` + stored progress — no network.
struct OfflineSeriesBrowseView: View {
    let seriesId: String

    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    private var manager: DownloadManager { DownloadManager.shared }

    @State private var selectedSeasonNumber: Int?
    /// Downloads are costly to re-fetch, so "Delete All Episodes" confirms
    /// first, as it does on the Downloads tab.
    @State private var confirmingDeleteAll = false

    var body: some View {
        let group = manager.seriesGroup(forSeriesId: seriesId)
        Group {
            if let group {
                content(group)
            } else {
                EmptyStateView(
                    icon: "tv",
                    title: AppLanguage.string(.downloadsManagerEmptyTitle, locale: locale),
                    subtitle: AppLanguage.string(.downloadsOfflineSeriesNoEpisodes, locale: locale)
                )
            }
        }
        .siloPageBackground()
        .navigationTitle(group.map { Text(verbatim: $0.title) } ?? Text(.downloadsEntrySeriesFallback))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if group != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(role: .destructive) {
                            confirmingDeleteAll = true
                        } label: {
                            Label(.downloadsManagerDeleteAllEpisodes, systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .alert(
            Text(.downloadsBulkTitle),
            isPresented: $confirmingDeleteAll,
            presenting: group
        ) { group in
            let count = group.episodeCount
            Button(role: .destructive) {
                // Only what was confirmed and is still in the series: records
                // can finish, be removed, or be replaced while the alert is up.
                let confirmed = Set(group.allRecords.map(\.id))
                let current = manager.seriesGroup(forSeriesId: seriesId)?.allRecords ?? []
                manager.deleteDownloads(ids: current.map(\.id).filter(confirmed.contains))
                dismiss()
            } label: {
                Text(.downloadsBulkConfirm(count: count, LocaleFormat.integer(count)))
            }
            Button(role: .cancel) {} label: { Text(.downloadsManagerKeep) }
        }
        .siloToolbarColorSchemeDark()
    }

    private func content(_ group: DownloadSeriesGroup) -> some View {
        let season = currentSeason(group)
        let target = playTarget(season)
        let progress = target.flatMap { manager.localProgress(forMediaItemId: $0.leafMediaItemId) }
        let resumes = (progress?.position ?? 0) > 30
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                OfflineBrowseHero(
                    title: group.title,
                    eyebrow: heroEyebrow(group),
                    posterThumbhash: group.posterThumbhash,
                    posterFileURL: manager.seriesPosterImageURL(for: group),
                    availability: AppLanguage.string(.downloadsOfflineSeriesAvailability(count: 
                        group.episodeCount, LocaleFormat.integer(group.episodeCount, locale: locale), DownloadFormatting.bytes(group.totalBytes)
                    ), locale: locale),
                    isMonitored: group.isMonitored,
                    playTitle: playTitle(target, resumes: resumes),
                    playProgress: resumes ? progress.flatMap { $0.duration > 0 ? $0.position / $0.duration : nil } : nil,
                    onPlay: { if let target { router.playOffline(target) } }
                )

                if group.seasons.count > 1 {
                    seasonChips(group)
                }

                if let season {
                    seasonHeaderRow(season)
                    ForEach(season.records) { record in
                        DownloadEpisodeRow(record: record, watched: manager.isWatched(record)) {
                            router.playOffline(record)
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                manager.deleteDownload(id: record.id)
                            } label: {
                                Label(.downloadsManagerDeleteDownload, systemImage: "trash")
                            }
                        }
                    }
                }

                Color.clear.frame(height: 30)
            }
        }
    }

    private func seasonChips(_ group: DownloadSeriesGroup) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(group.seasons) { season in
                    let isSelected = season.seasonNumber == currentSeason(group)?.seasonNumber
                    Button {
                        selectedSeasonNumber = season.seasonNumber
                    } label: {
                        Text(season.isSpecials ? .detailSpecials : LocalizedStringResource.downloadsEntrySeason(LocaleFormat.integer(season.seasonNumber)))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(isSelected ? .siloOnSurface : .siloSecondaryText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(isSelected ? Color.siloChromeSelectedFill : Color.siloChromeRestingFill)
                                    .overlay(
                                        Capsule().stroke(
                                            isSelected ? Color.siloChromeSelectedBorder : Color.siloChromeRestingBorder,
                                            lineWidth: 1
                                        )
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .mouseDragScrolling()
        }
        .padding(.top, 14)
    }

    private func seasonHeaderRow(_ season: DownloadSeasonGroup) -> some View {
        HStack {
            Text(.downloadsOfflineSeriesEpisodes)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.siloOnSurface)
            Spacer()
            Text(.downloadsOfflineSeriesSeasonOnDevice(count: 
                season.episodeCount, LocaleFormat.integer(season.episodeCount), DownloadFormatting.bytes(season.totalBytes)
            ))
                .font(.system(size: 11.5))
                .foregroundColor(.siloOnSurface.opacity(0.38))
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }

    private func currentSeason(_ group: DownloadSeriesGroup) -> DownloadSeasonGroup? {
        if let selectedSeasonNumber,
           let match = group.seasons.first(where: { $0.seasonNumber == selectedSeasonNumber }) {
            return match
        }
        // Specials list first, but open on the first numbered season.
        return group.seasons.first { !$0.isSpecials } ?? group.seasons.first
    }

    private func heroEyebrow(_ group: DownloadSeriesGroup) -> String {
        let seasons = group.seasonCount
        let series = AppLanguage.string(.downloadsOfflineSeriesEyebrow, locale: locale)
        guard seasons > 1 else { return series }
        return [series, AppLanguage.string(.downloadsSeriesRowSeasons(seasons), locale: locale)].joined(separator: " · ")
    }

    private func playTarget(_ season: DownloadSeasonGroup?) -> DownloadRecord? {
        guard let season else { return nil }
        return season.records.first(where: { !manager.isWatched($0) }) ?? season.records.first
    }

    private func playTitle(_ record: DownloadRecord?, resumes: Bool) -> String {
        guard let record else { return AppLanguage.string(.commonPlay, locale: locale) }
        let resource: LocalizedStringResource
        if let tag = episodeTag(record) {
            resource = resumes ? .downloadsOfflinePlayResumeEpisode(tag) : .downloadsOfflinePlayPlayEpisode(tag)
        } else {
            resource = resumes ? .downloadsOfflinePlayResume : .commonPlay
        }
        return AppLanguage.string(resource, locale: locale)
    }

    private func episodeTag(_ record: DownloadRecord) -> String? {
        guard let episode = record.episodeNumber else { return nil }
        if let date = EpisodeLabel.airDate(labels: record.episodeLabels, airDate: record.airDate, locale: locale) {
            return date
        }
        if let season = record.seasonNumber, season > 0 {
            return EpisodeLabel.code(season: season, episode: episode, style: .dotted, locale: locale)
        }
        return AppLanguage.string(.calendarEpisodeShort(LocaleFormat.codeNumber(episode)), locale: locale)
    }
}

// MARK: - Leaf detail (movie, episode or audiobook)

/// Offline leaf detail for one downloaded movie, episode or audiobook, built
/// from the same hero as the online detail page: the downloaded backdrop (or
/// poster) and title logo, metadata, Play/Resume, then what this download
/// contains and a confirmed delete. Everything comes from the download bundle
/// on disk. A book plays in the audio player.
struct OfflineDownloadDetailView: View {
    let downloadId: String

    @Environment(AppRouter.self) private var router
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    private var manager: DownloadManager { DownloadManager.shared }

    @State private var manifest: OfflineManifest?
    @State private var confirmingDelete = false

    private var record: DownloadRecord? { manager.record(id: downloadId) }

    var body: some View {
        Group {
            if let record {
                content(record)
            } else {
                EmptyStateView(
                    icon: "arrow.down.circle",
                    title: AppLanguage.string(.downloadsOfflineDetailRemoved, locale: locale),
                    subtitle: nil
                )
                    .siloPageBackground()
            }
        }
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .siloNavigationBarBackgroundHidden()
        .task {
            if manifest == nil, let record { manifest = await manager.loadManifest(for: record) }
        }
        .siloToolbarColorSchemeDark()
    }

    private func content(_ record: DownloadRecord) -> some View {
        let backdrop = manager.backdropImageURL(for: record)?.absoluteString
        let poster = manager.posterImageURL(for: record)?.absoluteString
        return PhoneDetailPageSurface(
            backdropURL: backdrop ?? poster,
            backdropThumbhash: backdrop != nil ? manifest?.backdropThumbhash : record.posterThumbhash,
            enablesArtworkGlass: true
        ) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 32) {
                    hero(record, backdrop: backdrop, poster: poster)
                    downloadSection(record)
                        .padding(.horizontal, SiloTheme.safePadding)
                }
                .padding(.bottom, 40)
            }
            .ignoresSafeArea(edges: .top)
            .coordinateSpace(name: PhoneDetailScrollCoordinateSpace.name)
        }
        .alert(Text(.downloadsOfflineDetailDeleteTitle), isPresented: $confirmingDelete) {
            Button(role: .destructive) {
                manager.deleteDownload(id: record.id)
                dismiss()
            } label: {
                Text(.downloadsOfflineDetailDelete)
            }
            Button(role: .cancel) {} label: { Text(.commonCancel) }
        } message: {
            Text(.downloadsOfflineDetailDeleteMessage(DownloadFormatting.bytes(record.fileSize)))
        }
    }

    private func hero(_ record: DownloadRecord, backdrop: String?, poster: String?) -> some View {
        PhoneDetailHero(
            title: record.displayTitle(locale: locale),
            // A series logo would misname an episode, so only movies use one.
            logoUrl: record.type == "episode" ? nil : manager.logoImageURL(for: record)?.absoluteString,
            posterUrl: poster,
            posterThumbhash: record.posterThumbhash,
            backdropUrl: backdrop,
            backdropThumbhash: manifest?.backdropThumbhash,
            // The series and episode number already lead the metadata line.
            eyebrow: nil,
            sourceTokens: sourceTokens(record),
            ratingChip: ratingChip,
            overview: manifest?.overview,
            factsLine: factsLine(record),
            overlayData: nil,
            enablesArtworkParallax: true,
            // A book without a backdrop shows its cover, as its online page does.
            artworkStyle: record.isAudiobook && backdrop == nil
                ? .cover(aspectRatio: BookDetailKind.audiobook.coverAspectRatio,
                         placeholderSymbol: BookDetailKind.audiobook.placeholderSymbol)
                : .backdrop,
            actions: { actions(record) },
            belowOverview: { EmptyView() }
        )
    }

    private func actions(_ record: DownloadRecord) -> some View {
        VStack(spacing: 14) {
            PhonePrimaryPillButton(
                icon: "play.fill",
                title: playLabel(record),
                action: { play(record) },
                fullWidth: true,
                progress: resumeFraction(record)
            )

            PhoneLabeledActionRow {
                if resumeFraction(record) != nil {
                    PhoneLabeledAction(icon: "gobackward", label: AppLanguage.string(.detailStartOver, locale: locale), isToggle: false) {
                        play(record, fromStart: true)
                    }
                }
                PhoneLabeledAction(icon: "trash", label: AppLanguage.string(.downloadsOfflineDetailDelete, locale: locale), isToggle: false) {
                    confirmingDelete = true
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Plays the download: a book in the audio player, which opens its local
    /// file (and works offline), anything else in the offline video player.
    private func play(_ record: DownloadRecord, fromStart: Bool = false) {
        guard record.isAudiobook else {
            router.playOffline(record, fromStart: fromStart)
            return
        }
        audioStore.play(
            contentId: record.contentId,
            restart: fromStart,
            preview: AudioPlaybackPreview(
                contentId: record.contentId,
                title: record.displayTitle(locale: locale),
                subtitle: record.subtitle,
                posterUrl: manager.posterImageURL(for: record)?.absoluteString
            )
        )
    }

    /// What this copy on the device contains, in the online page's
    /// Details layout.
    private func downloadSection(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            PhoneSectionHeader(title: AppLanguage.string(.downloadsOfflineDetailSection, locale: locale))
            VStack(spacing: 0) {
                ForEach(Array(factRows(record).enumerated()), id: \.element.0) { index, row in
                    if index > 0 {
                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                            .frame(height: 1)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        Text(row.0.uppercased(with: locale))
                            .font(.system(size: 11, weight: .bold))
                            .tracking(1.2)
                            .foregroundColor(.siloOnSurface.opacity(0.5))
                            .frame(width: 100, alignment: .leading)
                        Text(row.1)
                            .font(.system(size: 14))
                            .foregroundColor(.siloOnSurface)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 12)
                }
            }
        }
    }

    // MARK: - Hero metadata

    /// Episodes lead with their episode number, then the series, so the
    /// hero's two-line metadata never truncates what identifies them.
    private func factsLine(_ record: DownloadRecord) -> [DetailHeroFactToken] {
        var tokens: [DetailHeroFactToken] = []
        if record.type == "episode" {
            if let tag = record.episodeTag(locale: locale, both: { .homeSeasonEpisode($0, $1) }) {
                tokens.append(.text(tag))
            }
            if let series = record.seriesTitle ?? manifest?.seriesTitle, !series.isEmpty {
                tokens.append(.text(series))
            }
        }
        // A book's subtitle is its author, or its year when the row was
        // imported without one; the year has its own token.
        if record.isAudiobook, let author = record.subtitle, !author.isEmpty,
           author != manifest?.year.map(String.init) {
            tokens.append(.text(author))
        }
        if let year = manifest?.year, year > 0 { tokens.append(.text(LocaleFormat.integer(year, locale: locale))) }
        if let runtime = MediaTextFormatting.runtime(minutes: runtimeMinutes(record)) {
            tokens.append(.text(runtime))
        }
        if let resolution = MediaTextFormatting.resolution(manifest?.resolution) { tokens.append(.text(resolution)) }
        if manifest?.hdr == true { tokens.append(.text("HDR")) }
        return tokens
    }

    /// The catalog runtime, or a book's length from its file.
    private func runtimeMinutes(_ record: DownloadRecord) -> Int? {
        if let runtime = manifest?.runtime { return runtime }
        guard record.isAudiobook, let seconds = manifest?.durationSeconds, seconds.isFinite, seconds > 0 else { return nil }
        return Int((seconds / 60).rounded())
    }

    private func sourceTokens(_ record: DownloadRecord) -> [String] {
        guard record.type != "episode", let genres = manifest?.genres, !genres.isEmpty else { return [] }
        return [genres.prefix(2).joined(separator: ", ")]
    }

    private var ratingChip: String? {
        guard let rating = manifest?.contentRating?.trimmingCharacters(in: .whitespaces),
              !rating.isEmpty else { return nil }
        return rating
    }

    // MARK: - Derived text

    private func factRows(_ record: DownloadRecord) -> [(String, String)] {
        func text(_ resource: LocalizedStringResource) -> String { AppLanguage.string(resource, locale: locale) }
        var rows: [(String, String)] = [(text(.downloadsOfflineDetailFactSize), DownloadFormatting.bytes(record.fileSize))]
        if let audio = manifest?.codecAudio, !audio.isEmpty {
            rows.append((text(.downloadsOfflineDetailFactAudio), audio.uppercased()))
        }
        if let subtitles = manifest?.subtitles, !subtitles.isEmpty {
            let langs = subtitles.compactMap { $0.language }.joined(separator: ", ")
            rows.append((
                text(.downloadsOfflineDetailFactSubtitles),
                langs.isEmpty ? text(.downloadsOfflineDetailSubtitleTracks(count: subtitles.count, LocaleFormat.integer(subtitles.count))) : langs
            ))
        }
        var quality: [String] = []
        if let resolution = manifest?.resolution, !resolution.isEmpty { quality.append(resolution) }
        if let codec = manifest?.codecVideo, !codec.isEmpty { quality.append(codec.uppercased()) }
        if manifest?.hdr == true { quality.append("HDR") }
        let qualityValue = manifest?.effectiveQuality ?? record.effectiveQuality ?? record.format
        quality.append(DownloadFormat(rawValue: qualityValue)?.displayName ?? qualityValue.capitalized)
        if let delivery = manifest?.deliveryFormat ?? record.deliveryFormat,
           delivery != "original",
           !delivery.isEmpty {
            quality.append(deliveryDisplayName(delivery))
        }
        if !quality.isEmpty { rows.append((text(.downloadsSettingsQuality), quality.joined(separator: " · "))) }
        if let date = record.downloadedAt {
            rows.append((text(.downloadsOfflineDetailFactDownloaded), date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: AppLanguage.formattingLocale))))
        }
        return rows
    }

    private func deliveryDisplayName(_ raw: String) -> String {
        switch raw {
        case "remux": return AppLanguage.string(.downloadsOfflineDetailDeliveryRemux, locale: locale)
        case "transcode": return AppLanguage.string(.downloadsOfflineDetailDeliveryTranscode, locale: locale)
        default: return raw.capitalized
        }
    }

    private func playLabel(_ record: DownloadRecord) -> String {
        // Within 5 s of the end a book starts over, so it isn't offered as a resume.
        guard let progress = manager.localProgress(forMediaItemId: record.leafMediaItemId),
              progress.position > 30,
              !record.isAudiobook || AudiobookProgress.playerStartPosition(progress.position, totalDuration: progress.duration) > 0
        else { return AppLanguage.string(.commonPlay, locale: locale) }
        return AppLanguage.string(.downloadsOfflinePlayResumeAt(PlayerTimeFormatter.formatHMS(progress.position)), locale: locale)
    }

    private func resumeFraction(_ record: DownloadRecord) -> Double? {
        guard let progress = manager.localProgress(forMediaItemId: record.leafMediaItemId),
              progress.position > 30, progress.duration > 0 else { return nil }
        let fraction = progress.position / progress.duration
        guard fraction < 0.98 else { return nil }
        return min(max(fraction, 0), 1)
    }
}

// MARK: - Playback

extension AppRouter {
    /// Presents the offline player for a downloaded record, resuming from its
    /// stored local progress unless `fromStart`.
    @MainActor
    func playOffline(_ record: DownloadRecord, fromStart: Bool = false) {
        guard record.isPlayableOffline else { return }
        let leafId = record.leafMediaItemId
        presentOfflinePlayer(
            downloadId: record.id,
            contentId: leafId,
            resumePosition: fromStart
                ? 0
                : DownloadManager.shared.localProgress(forMediaItemId: leafId)?.position
        )
    }
}

// MARK: - Shared hero

/// A compact cinematic header for the offline browse screens. The downloaded
/// poster's ThumbHash keeps its artwork identity available before local poster
/// data is ready.
private struct OfflineBrowseHero: View {
    let title: String
    let eyebrow: String
    let posterThumbhash: String?
    let posterFileURL: URL?
    let availability: String
    var isMonitored: Bool = false
    let playTitle: String
    let playProgress: Double?
    let onPlay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .bottom, spacing: 14) {
                DownloadPosterThumb(thumbhash: posterThumbhash, fileURL: posterFileURL, width: 72, corner: 10)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Text(eyebrow)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.siloSecondaryText)
                        if isMonitored {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.siloOnSurface)
                        }
                    }
                    Text(title)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(.siloOnSurface)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 12, weight: .semibold))
                Text(availability)
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundColor(.siloOnSurface)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.siloChromeSelectedFill)
                    .overlay(Capsule().stroke(Color.siloChromeSelectedBorder, lineWidth: 1))
            )

            Button(action: onPlay) {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                    Text(playTitle).fontWeight(.bold)
                }
                .font(.system(size: 15))
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background { PlaybackButtonBackground(progress: playProgress, base: .siloOnSurface) }
                .foregroundColor(.black)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .background(
            LinearGradient(
                colors: [Color.siloSurfaceVariant, Color.siloBackground],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}
#endif
