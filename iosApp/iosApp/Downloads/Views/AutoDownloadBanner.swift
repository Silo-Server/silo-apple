#if !os(tvOS)
import SwiftUI

/// The series page's one-line answer to "am I getting the next episode?",
/// shown while the series is auto-downloaded. Tapping it opens the options.
struct AutoDownloadBanner: View {
    let seriesId: String
    let seriesTitle: String
    let seasons: [Season]
    var selectedSeason: Season? = nil
    var episode: EpisodeListItem? = nil
    var episodeFileId: Int? = nil
    var versions: [FileVersion] = []
    var selectedVersionFileId: Int? = nil
    var selectedEditionId: String? = nil
    var lastVersionFileId: Int? = nil
    var lastFileInProgress = false
    var lastEditionKey: String? = nil
    var variants: [PlaybackVariant]? = nil
    var posterThumbhash: String? = nil
    var episodeLabels: String? = nil

    @State private var showOptions = false
    private var manager: DownloadManager { DownloadManager.shared }
    private var schedule: AutoDownloadSchedule { AutoDownloadSchedule.shared }

    var body: some View {
        // Shown for an existing monitor even when the server no longer
        // offers monitoring, like the Monitored list, so it can be stopped.
        if let subscription = manager.subscription(forSeriesId: seriesId) {
            let status = schedule.status(for: subscription)
            Button {
                showOptions = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: AutoDownloadStatusStyle.icon(for: status))
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(.siloOnSurface)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AutoDownloadRules.headline(status))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.siloOnSurface)
                            .lineLimit(1)
                        Text(AutoDownloadRules.ruleSummary(for: subscription))
                            .font(.footnote)
                            .foregroundColor(.siloSecondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.siloSecondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.09))
                )
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.downloadsMonitorListBannerAccessibility(
                AutoDownloadRules.headline(status),
                AutoDownloadRules.ruleSummary(for: subscription)
            )))
            .accessibilityHint(Text(.downloadsMonitorListBannerHint))
            .task(id: seriesId) { await schedule.refresh() }
            .sheet(isPresented: $showOptions) {
                SeriesDownloadSheet(
                    seriesId: seriesId,
                    seriesTitle: seriesTitle,
                    seasons: seasons,
                    selectedSeason: selectedSeason,
                    episode: episode,
                    episodeFileId: episodeFileId,
                    versions: versions,
                    selectedVersionFileId: selectedVersionFileId,
                    selectedEditionId: selectedEditionId,
                    lastVersionFileId: lastVersionFileId,
                    lastFileInProgress: lastFileInProgress,
                    lastEditionKey: lastEditionKey,
                    variants: variants,
                    posterThumbhash: posterThumbhash,
                    episodeLabels: episodeLabels,
                    startsOnMonitor: true
                )
            }
        }
    }
}
#endif
