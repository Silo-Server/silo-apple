#if !os(tvOS)
import SwiftUI

/// The ring around a title page's Download button while its download is on
/// the way. Before there is progress to show, a short arc circles it.
struct DownloadProgressRing: View {
    let progress: Double
    let isPaused: Bool
    /// What holds the download back, so the ring doesn't pretend to work on it.
    var wait: DownloadManager.Wait? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let startingLimit = 0.04

    /// "42%", or "Starting…" or "Waiting…" while there is nothing to count yet.
    static func caption(_ progress: Double, wait: DownloadManager.Wait?) -> LocalizedStringResource {
        if progress >= startingLimit { return .verbatim(LocaleFormat.percent(min(99, Int(progress * 100)))) }
        return wait == nil ? .downloadsNotificationStarting : .downloadsActiveRowWaiting
    }

    private var symbol: String {
        if isPaused { return "play.fill" }
        return wait == .deviceFull ? "exclamationmark" : "arrow.down"
    }

    var body: some View {
        let isStarting = !isPaused && wait == nil && progress < Self.startingLimit
        ZStack {
            Circle().stroke(Color.white.opacity(0.22), lineWidth: 2.5)
            if isStarting, !reduceMotion {
                TimelineView(.animation) { context in
                    let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    arc(to: 0.24).rotationEffect(.degrees(turn * 360))
                }
            } else {
                arc(to: max(isStarting ? 0.18 : 0.02, progress))
                    .opacity(isPaused || wait != nil ? 0.45 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: progress)
            }
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)
                .contentTransition(.symbolEffect(.replace))
        }
        .padding(1.25)
    }

    private func arc(to end: Double) -> some View {
        Circle()
            .trim(from: 0, to: end)
            .stroke(Color.siloOnSurface, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }
}

/// The series action row's Download control. The page opens
/// `SeriesDownloadSheet` from it, which downloads once or monitors the
/// series.
struct SeriesDownloadButton: View {
    let seriesId: String
    /// The series is auto-downloaded; the glyph fills.
    let isMonitored: Bool
    let action: () -> Void

    /// Filled, borderless circle over a caption, matching
    /// `PhoneLabeledAction`'s metrics.
    var body: some View {
        let unit = DownloadManager.shared.downloadUnit(forSeriesId: seriesId)
        let active = unit?.active.isEmpty == false ? unit : nil
        let wait = active.flatMap(DownloadManager.shared.wait)
        Button(action: action) {
            VStack(spacing: 6) {
                Group {
                    if let active {
                        DownloadProgressRing(progress: active.fraction, isPaused: active.isPaused, wait: wait)
                    } else {
                        Image(systemName: isMonitored ? "arrow.down.circle.fill" : "arrow.down.to.line")
                            .font(.system(size: 19, weight: .regular))
                            .foregroundColor(Color.siloOnSurface)
                    }
                }
                .frame(width: 42, height: 42)
                .background(Circle().fill(Color.white.opacity(isMonitored || active != nil ? 0.18 : 0.10)))
                Text(active.map { caption($0, wait: wait) } ?? .audiobookDetailDownload)
                    .siloScaledFont(size: 10, weight: .medium, relativeTo: .caption2)
                    .foregroundColor(Color.siloOnSurface.opacity(isMonitored || active != nil ? 0.92 : 0.6))
                    .phoneActionCaption()
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.audiobookDetailDownload))
        .accessibilityValue(accessibilityValue(active, wait: wait))
    }

    private func caption(_ unit: DownloadUnit, wait: DownloadManager.Wait?) -> LocalizedStringResource {
        unit.isPaused ? .downloadsStatusPaused : DownloadProgressRing.caption(unit.fraction, wait: wait)
    }

    private func accessibilityValue(_ unit: DownloadUnit?, wait: DownloadManager.Wait?) -> Text {
        if let wait { return Text(verbatim: wait.label) }
        if let unit { return Text(.downloadsActionProgressValue(LocaleFormat.integer(unit.percent))) }
        return isMonitored ? Text(.downloadsMonitorStatusMonitoring) : Text(verbatim: "")
    }
}

/// One line above a season's episodes while it downloads: how many can be
/// watched already, and a bar.
struct SeasonDownloadStrip: View {
    let seriesId: String
    let seasonNumber: Int?
    @Environment(\.locale) private var locale
    private var manager: DownloadManager { DownloadManager.shared }

    /// Every episode of the season that is here or on its way: beside the
    /// season's list, ones saved by an earlier request count too.
    private var unit: DownloadUnit? {
        guard let seasonNumber else { return nil }
        let season = manager.records(forSeriesId: seriesId)
            .filter { ($0.seasonNumber ?? $0.requestSeasonNumber) == seasonNumber }
        guard season.contains(where: \.localStatus.isActive) else { return nil }
        return DownloadUnit(id: .series(seriesId), members: season) { manager.progress(for: $0) }
    }

    var body: some View {
        if let unit {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                strip(unit, status: DownloadUnitStatus(unit: unit, at: context.date, locale: locale))
            }
            .transition(.opacity)
        }
    }

    private func strip(_ unit: DownloadUnit, status: DownloadUnitStatus) -> some View {
        HStack(spacing: 4) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(text(unit, status: status))
                        .foregroundStyle(status.tone == .plain ? Color.siloOnSurface : status.color)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if status.isRunning || unit.fraction > 0 {
                        Text(verbatim: LocaleFormat.percent(unit.percent))
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
                .font(.footnote.weight(.medium).monospacedDigit())
                DownloadUnitBar(fraction: unit.fraction, isRunning: status.isRunning, isFinished: false, height: 3)
            }
            .accessibilityElement(children: .combine)
            Button { manager.togglePaused(unit) } label: {
                Image(systemName: unit.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.siloOnSurface)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.white.opacity(0.1)))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(unit.isPaused ? .downloadsActiveRowResumeDownload : .downloadsActiveRowPauseDownload))
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        // Dark first, so the track stays readable over bright artwork.
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.28))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.09)))
        }
    }

    private func text(_ unit: DownloadUnit, status: DownloadUnitStatus) -> String {
        guard status.isRunning, unit.isGroup, unit.readyCount > 0, let seasonNumber, seasonNumber > 0 else { return status.text }
        return AppLanguage.string(.downloadsUnitSeasonStrip(
            count: unit.readyCount, LocaleFormat.integer(seasonNumber, locale: locale),
            LocaleFormat.integer(unit.readyCount, locale: locale), LocaleFormat.integer(unit.records.count, locale: locale)
        ), locale: locale)
    }
}
#endif
