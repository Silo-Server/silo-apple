#if os(tvOS)
import SwiftUI

// MARK: - Info pane

struct HUDInfoPane: View {
    let viewModel: PlayerViewModel
    @Binding var isAtTop: Bool
    let onMoveToTabs: () -> Void

    @Environment(\.locale) private var locale

    private static let topAnchor = "info.top"
    private static let bottomAnchor = "info.bottom"

    var body: some View {
        HUDScrollablePane(
            accessibilityLabel: .playerHudInfoDetails,
            // Top/bottom anchors so Down can page a long overview to its end
            // and Up returns to the top, then to the tabs. Without any targets
            // the pane was a dead focus stop that couldn't scroll at all.
            scrollTargetIDs: [Self.topAnchor, Self.bottomAnchor],
            isAtTop: $isAtTop,
            onMoveToTabs: onMoveToTabs
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topAnchor)
                HStack(alignment: .top, spacing: 48) {
                HUDPaneColumn(.playerHudTitle) {
                    if let series = viewModel.metadata.seriesTitle, !series.isEmpty {
                        Text(series.uppercased())
                            .font(.system(size: 16, weight: .semibold))
                            .tracking(1.8)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text(displayTitle)
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let episode = viewModel.metadata.episodeTag {
                        Text(episode)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    if !metaBits.isEmpty {
                        Text(metaBits.joined(separator: "  ·  "))
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.65))
                            .monospacedDigit()
                    }
                    if let overview = viewModel.metadata.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 4)
                    }
                }

                // What is reaching the screen, in a row each. The exact
                // figures are the Stats tab's.
                HUDPaneColumn(.playerHudNowPlayingHeading) {
                    HUDInfoNowPlayingRows(viewModel: viewModel)
                    HUDInfoCurrentChapterRow(viewModel: viewModel)
                }
                }
                Color.clear.frame(height: 0).id(Self.bottomAnchor)
            }
        }
    }

    private var displayTitle: String {
        viewModel.metadata.primaryTitle.isEmpty
            ? viewModel.title
            : viewModel.metadata.primaryTitle
    }

    private var metaBits: [String] {
        var bits: [String] = []
        if let year = viewModel.metadata.year { bits.append(LocaleFormat.integer(year, locale: locale)) }
        if viewModel.duration > 0 {
            bits.append(PlayerTimeFormatter.formatRuntime(viewModel.duration))
        }
        return bits
    }
}

/// The Info pane's "what am I watching" rows: picture, sound, subtitles and
/// how the file reaches the TV. Reads the stats in its own body, so their
/// once-a-second refresh re-renders these rows and not the whole pane.
struct HUDInfoNowPlayingRows: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        let stats = viewModel.playbackStats
        if let video = stats.video.summary {
            HUDLabelValueRow(label: .playerHudVideo, value: video)
        }
        if let audio = audioValue {
            HUDLabelValueRow(label: .playerHudAudio, value: audio)
        }
        HUDLabelValueRow(label: .playerHudSubtitles, value: subtitleValue)
        if let playMethod = stats.playMethod {
            HUDLabelValueRow(label: .playerHudPlayback, value: playMethod)
        }
    }

    /// The selected track as the Audio tab names it, with its format:
    /// "English · EAC3 5.1".
    private var audioValue: String? {
        guard let track = viewModel.audioTracks.first(where: { $0.trackId == viewModel.selectedAudioId }) else {
            return nil
        }
        let format = [TrackLabels.audioCodec(track.codec), track.channelCountLabel]
            .compactMap { $0 }
            .joined(separator: " ")
        return format.isEmpty ? track.primaryLabel : "\(track.primaryLabel) · \(format)"
    }

    private var subtitleValue: String {
        viewModel.subtitleTracks.first(where: { $0.trackId == viewModel.selectedSubtitleId })?.singleLineLabel
            ?? AppLanguage.string(.playerTracksSubtitlesOff, locale: locale)
    }
}

/// Reads `currentTime` in its own body so the rest of the Info pane doesn't
/// re-render on every playback clock tick.
struct HUDInfoCurrentChapterRow: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        if let chapter = currentChapterTitle {
            HUDLabelValueRow(label: .playerHudChapter, value: chapter)
        }
    }

    private var currentChapterTitle: String? {
        guard !viewModel.chapters.isEmpty,
              let current = viewModel.chapters.last(where: { $0.time <= viewModel.currentTime })
        else { return nil }
        return current.title ?? AppLanguage.string(.optionsChapterNumbered(LocaleFormat.integer(current.index + 1, locale: locale)), locale: locale)
    }
}

// MARK: - Stats pane

struct HUDStatsPane: View {
    let viewModel: PlayerViewModel
    @Binding var isAtTop: Bool
    let onMoveToTabs: () -> Void

    private static let topAnchor = "stats.top"
    private static let bottomAnchor = "stats.bottom"

    var body: some View {
        HUDScrollablePane(
            accessibilityLabel: .playerStatsTitle,
            scrollTargetIDs: scrollTargetIDs,
            isAtTop: $isAtTop,
            onMoveToTabs: onMoveToTabs
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topAnchor)
                PlaybackStatsPanel(
                    stats: viewModel.playbackStats,
                    usesTVTypography: true,
                    usesTwoColumnLayout: true
                )
                Color.clear.frame(height: 0).id(Self.bottomAnchor)
            }
        }
    }

    /// Paging targets. The pane opens scrolled to the top (Playback beside
    /// Stream), so the target list must start with a top anchor — without
    /// it the index nominally sits on the first section while the view
    /// shows the top, making the first Down skip a section and, worse, Up
    /// exit to the tab bar while Playback and Stream are still scrolled off
    /// above. The bottom anchor makes the tail of the last section
    /// reachable when it is taller than the viewport.
    private var scrollTargetIDs: [String] {
        var ids: [String] = [Self.topAnchor]
        if !viewModel.playbackStats.engineRows.isEmpty {
            ids.append(PlaybackStatsPanel.engineSectionID)
        }
        ids.append(Self.bottomAnchor)
        return ids
    }
}
#endif
