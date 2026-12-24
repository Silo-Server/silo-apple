#if !os(tvOS)
import SwiftUI

// MARK: - Movie row

/// A standalone movie or audiobook.
struct DownloadMovieRow: View {
    let record: DownloadRecord
    let watched: Bool
    var selecting: Bool = false
    var selected: Bool = false
    var onTap: () -> Void = {}
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                if selecting { DownloadSelectionCircle(selected: selected) }
                // A book's square cover takes the poster's height.
                DownloadPosterThumb(
                    thumbhash: record.posterThumbhash,
                    fileURL: DownloadManager.shared.posterImageURL(for: record),
                    width: record.isAudiobook ? 60 : 40,
                    aspectRatio: record.isAudiobook ? 1 : 2.0 / 3.0
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.displayTitle(locale: locale))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.siloOnSurface)
                        .lineLimit(1)
                    Text(meta)
                        .font(.subheadline)
                        .foregroundColor(.siloSecondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var meta: String {
        var parts: [String] = []
        if let sub = record.displaySubtitle(locale: locale), !sub.isEmpty { parts.append(sub) }
        parts.append(DownloadFormatting.bytes(record.fileSize))
        if watched {
            parts.append(AppLanguage.string(record.isAudiobook ? .detailAudiobookFinished : .downloadsRowWatchedLower, locale: locale))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Series row (collapses to one card, expands in place)

struct DownloadSeriesRow: View {
    let group: DownloadSeriesGroup
    var selecting: Bool = false
    var selected: Bool = false
    let isWatched: (DownloadRecord) -> Bool
    var onSelectToggle: () -> Void = {}
    /// Tapping the header opens the offline series browse screen.
    let onOpenSeries: () -> Void
    var onPlayEpisode: (DownloadRecord) -> Void = { _ in }
    var onDeleteEpisode: (DownloadRecord) -> Void = { _ in }

    @State private var expanded = false
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            header
            if expanded && !selecting {
                ForEach(group.seasons) { season in
                    Divider().overlay(Color.siloDivider)
                    seasonHeader(season)
                    ForEach(season.records) { record in
                        DownloadEpisodeRow(record: record, watched: isWatched(record)) {
                            onPlayEpisode(record)
                        }
                        .contextMenu {
                            Button(role: .destructive) { onDeleteEpisode(record) } label: {
                                Label(.downloadsManagerDeleteDownload, systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if selecting { DownloadSelectionCircle(selected: selected) }
            posterStack
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(group.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.siloOnSurface)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if group.isMonitored { monitorBadge }
                }
                Text(subtitleLine)
                    .font(.subheadline)
                    .foregroundColor(.siloSecondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if !selecting {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.siloSecondaryText)
                        .frame(width: 26, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? Text(.downloadsSeriesRowCollapse) : Text(.downloadsSeriesRowExpand))
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture(perform: headerTap)
    }

    private func headerTap() {
        if selecting {
            onSelectToggle()
        } else {
            onOpenSeries()
        }
    }

    /// The series poster with two cards peeking out behind it, marking the
    /// row as a group of episodes.
    private var posterStack: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .frame(width: 40, height: 54)
                .offset(x: 7)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.18))
                .frame(width: 40, height: 57)
                .offset(x: 3.5)
            DownloadPosterThumb(
                thumbhash: group.posterThumbhash,
                fileURL: DownloadManager.shared.seriesPosterImageURL(for: group),
                width: 40
            )
        }
        .frame(width: 47, height: 60, alignment: .leading)
    }

    /// Antenna glyph after the title of a monitored series — the same
    /// glyph as the Monitored row.
    private var monitorBadge: some View {
        Image(systemName: "antenna.radiowaves.left.and.right")
            .font(.footnote.weight(.semibold))
            .foregroundColor(.siloSecondaryText)
            .accessibilityLabel(Text(.downloadsSeriesRowMonitored))
    }

    private var subtitleLine: String {
        let seasons = group.seasonCount
        let seasonPart: LocalizedStringResource?
        if seasons > 1 {
            seasonPart = LocalizedStringResource.downloadsSeriesRowSeasons(seasons)
        } else if let first = group.seasons.first {
            seasonPart = first.isSpecials ? LocalizedStringResource.detailSpecials : .downloadsEntrySeason(LocaleFormat.integer(first.seasonNumber))
        } else {
            seasonPart = nil
        }
        var parts = [text(.downloadsSeriesRowEpisodes(count: group.episodeCount, LocaleFormat.integer(group.episodeCount)))]
        if let seasonPart { parts.append(text(seasonPart)) }
        parts.append(DownloadFormatting.bytes(group.totalBytes))
        if group.allWatched {
            parts.append(text(.downloadsSeriesRowAllWatched))
        } else if group.watchedCount > 0 {
            parts.append(text(.downloadsSeriesRowWatchedCount(count: group.watchedCount, LocaleFormat.integer(group.watchedCount))))
        }
        return parts.joined(separator: " · ")
    }

    private func text(_ resource: LocalizedStringResource) -> String {
        AppLanguage.string(resource, locale: locale)
    }

    private func seasonHeader(_ season: DownloadSeasonGroup) -> some View {
        HStack {
            Text(season.isSpecials ? .detailSpecials : LocalizedStringResource.downloadsEntrySeason(LocaleFormat.integer(season.seasonNumber)))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.siloOnSurface)
            Spacer()
            Text(.downloadsSeriesRowSeasonEpisodes(count: season.episodeCount, LocaleFormat.integer(season.episodeCount), DownloadFormatting.bytes(season.totalBytes)))
                .font(.system(size: 11.5))
                .foregroundColor(.siloSecondaryText)
        }
        .padding(.horizontal, 16)
        .padding(.top, 9)
        .padding(.bottom, 5)
    }
}

// MARK: - Episode row (inside an expanded series / reclaim sheet)

struct DownloadEpisodeRow: View {
    let record: DownloadRecord
    let watched: Bool
    var onPlay: () -> Void = {}
    @Environment(\.locale) private var locale

    /// An episode's saved poster is its still. Only this device's progress is
    /// known offline, so an episode without any reads as untouched.
    private var hidesStill: Bool {
        let progress = DownloadManager.shared.localProgress(forMediaItemId: record.leafMediaItemId)
        let state = EpisodeWatchState(played: watched, positionSeconds: progress?.position)
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: state)
    }

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 11) {
                DownloadArtworkImage(
                    thumbhash: record.posterThumbhash,
                    fileURL: DownloadManager.shared.posterImageURL(for: record)
                )
                    .episodeSpoilerBlur(hidesStill)
                    .frame(width: 54, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        Image(systemName: "play.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.9))
                    )
                    .opacity(watched ? 0.5 : 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.siloOnSurface)
                        .lineLimit(1)
                        .opacity(watched ? 0.55 : 1)
                    Text(meta)
                        .font(.system(size: 11.5))
                        .foregroundColor(.siloSecondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: watched ? "checkmark" : "play.circle")
                    .font(.system(size: watched ? 13 : 18, weight: watched ? .semibold : .regular))
                    .foregroundColor(watched ? .siloOnSurface.opacity(0.5) : .siloOnSurface)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var title: String {
        // "E2 · Title", or the air date for a date-labeled series (sports).
        if record.episodeNumber != nil,
           let code = record.episodeTag(locale: locale, both: { _, episode in .calendarEpisodeShort(episode) }) {
            return EpisodeCardCaption.titled(code: code, title: record.displayTitle(locale: locale), locale: locale)
        }
        return record.displayTitle(locale: locale)
    }

    private var meta: String {
        let size = DownloadFormatting.bytes(record.fileSize)
        return watched ? [AppLanguage.string(.downloadsRowWatched, locale: locale), size].joined(separator: " · ") : size
    }
}
#endif
