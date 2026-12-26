#if !os(tvOS)
import SwiftUI

/// What a unit's card, title-page strip and buttons say about it.
@MainActor
struct DownloadUnitStatus {
    enum Tone { case plain, waiting, problem, done }

    let text: String
    let tone: Tone
    /// Work is going on, so the bar may show signs of life.
    let isRunning: Bool

    init(unit: DownloadUnit, at date: Date, locale: Locale) {
        let manager = DownloadManager.shared
        func string(_ resource: LocalizedStringResource) -> String { AppLanguage.string(resource, locale: locale) }
        func number(_ value: Int) -> String { LocaleFormat.integer(value, locale: locale) }
        let ready = unit.readyCount
        let total = number(unit.records.count)

        if unit.isFinished {
            self.init(string(unit.lead.isAudiobook ? .downloadsUnitReadyToListen : .downloadsUnitReadyToWatch), .done)
        } else if unit.active.isEmpty {
            // Only failures are left; a group's footer names them.
            if unit.isGroup {
                self.init(string(.downloadsUnitReadyCount(count: ready, number(ready), total)), .plain)
            } else {
                self.init(unit.lead.failureReason, .problem)
            }
        } else if unit.isPaused {
            self.init(string(unit.isGroup && ready > 0
                ? .downloadsUnitPausedCount(count: ready, number(ready), total) : .downloadsActiveRowPaused), .plain)
        } else if let wait = manager.wait(for: unit) {
            self.init(wait.label, wait == .deviceStorageLimit || wait == .deviceFull ? .problem : .waiting)
        } else if unit.active.allSatisfy({ $0.preparation?.state == "paused" }) {
            self.init(string(.downloadsPreparationPausedOnServer), .waiting)
        } else if unit.isGroup, ready > 0 {
            self.init(string(.downloadsUnitReadyCount(count: ready, number(ready), total)), .plain, isRunning: true)
        } else if !unit.isGroup, let rate = manager.transferRate(id: unit.lead.id, at: date),
                  let left = Self.timeLeft(unit.lead, bytesPerSecond: rate) {
            self.init(string(left), .plain, isRunning: true)
        } else if manager.waitsItsTurn(unit) {
            self.init(string(.downloadsUnitWaitingTurn), .plain)
        } else if unit.active.contains(where: { $0.localStatus == .downloading && $0.bytesDownloaded > 0 }) {
            self.init(string(.downloadsStatusDownloading), .plain, isRunning: true)
        } else {
            self.init(string(.downloadsUnitGettingReady), .plain, isRunning: true)
        }
    }

    private init(_ text: String, _ tone: Tone, isRunning: Bool = false) {
        self.text = text
        self.tone = tone
        self.isRunning = isRunning
    }

    /// Rounded up to whole minutes, once the transfer has a steady rate. A
    /// season has none: its later files may still need converting.
    private static func timeLeft(_ record: DownloadRecord, bytesPerSecond: Double) -> LocalizedStringResource? {
        let left = record.fileSize - record.bytesDownloaded
        guard record.localStatus == .downloading, left > 0, bytesPerSecond >= 50_000 else { return nil }
        let minutes = Int((Double(left) / bytesPerSecond / 60).rounded(.up))
        if minutes <= 1 { return .downloadsActiveRowUnderMinuteLeft }
        if minutes < 60 { return .downloadsActiveRowMinutesLeft(minutes) }
        return .downloadsActiveRowHoursMinutesLeft(minutes / 60, minutes % 60)
    }

    var color: Color {
        switch tone {
        case .plain: return .siloSecondaryText
        case .waiting: return .siloStatusWarning
        case .problem: return .siloErrorInk
        case .done: return .siloStatusLive
        }
    }
}

/// The one bar of a unit. While nothing measurable happens yet, a slow light
/// moves along it, so a download that is being prepared never looks stuck.
struct DownloadUnitBar: View {
    let fraction: Double
    let isRunning: Bool
    let isFinished: Bool
    /// Nothing is left but failures.
    var isFailed = false
    var height: CGFloat = 4
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsSweep: Bool { isRunning && !reduceMotion && fraction < 0.04 }

    private var fill: Color {
        if isFinished { return .siloStatusLive }
        if isFailed { return .siloErrorInk.opacity(0.75) }
        return .siloOnSurface.opacity(isRunning ? 1 : 0.5)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(fill)
                    .frame(width: isFinished ? geometry.size.width : max(isRunning || fraction > 0 ? 8 : 0, geometry.size.width * fraction))
                if showsSweep {
                    TimelineView(.animation) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
                        let width = geometry.size.width * 0.38
                        LinearGradient(colors: [.clear, .white.opacity(0.22), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: width)
                            .offset(x: -width + (geometry.size.width + width) * phase)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.45), value: fraction)
        .animation(.easeInOut(duration: 0.3), value: isFinished)
        .accessibilityHidden(true)
    }
}

/// Everything still on its way for one movie, book or series, as one card:
/// one bar, one pause button, and the episodes inside it.
struct DownloadUnitCard: View {
    let unit: DownloadUnit
    var selecting = false
    var selected = false
    var onSelectToggle: () -> Void = {}

    @State private var expanded = false
    @State private var confirmingCancel = false
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRouter.self) private var router
    private var manager: DownloadManager { DownloadManager.shared }

    var body: some View {
        // Redrawn each second while bytes arrive: a stalled transfer sends
        // nothing that would clear its last estimate.
        TimelineView(.periodic(from: .now, by: unit.active.contains { $0.localStatus == .downloading } ? 1 : 3600)) { context in
            card(at: context.date)
        }
    }

    private func card(at date: Date) -> some View {
        let status = DownloadUnitStatus(unit: unit, at: date, locale: locale)
        return VStack(spacing: 0) {
            if selecting {
                Button(action: onSelectToggle) { header(status) }.buttonStyle(.plain)
            } else {
                header(status)
                    .contentShape(Rectangle())
                    .onTapGesture { if unit.isGroup { toggleExpanded() } }
                failureFooter
                if expanded, unit.isGroup { episodes }
            }
        }
        .background(Color.siloGroupedCell)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
        #endif
        .contextMenu { if !selecting, !unit.isFinished { menuItems } }
        .alert(cancelTitle, isPresented: $confirmingCancel) {
            Button(role: .destructive) {
                // An episode that finished while this was open stays.
                let open = manager.downloadUnits.first { $0.id == unit.id }
                manager.deleteDownloads(ids: open?.cancellableIds ?? [])
            } label: {
                Text(unit.readyCount > 0 ? .downloadsUnitStopRemaining : .audiobookDetailCancelDownload)
            }
            Button(role: .cancel) {} label: { Text(.downloadsUnitKeepDownloading) }
        } message: {
            if unit.readyCount > 0 {
                Text(.downloadsUnitKeepsFinished(count: unit.readyCount, LocaleFormat.integer(unit.readyCount, locale: locale)))
            } else if unit.bytesDownloaded > 0 {
                Text(.downloadsCancelPromptDiscard(DownloadFormatting.bytes(unit.bytesDownloaded)))
            }
        }
    }

    // MARK: - Header

    private func header(_ status: DownloadUnitStatus) -> some View {
        HStack(spacing: 12) {
            if selecting { DownloadSelectionCircle(selected: selected) }
            poster
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.siloOnSurface)
                        if let scope {
                            Text(scope)
                                .font(.footnote)
                                .foregroundStyle(Color.siloSecondaryText)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                    if !selecting { controls }
                }
                DownloadUnitBar(
                    fraction: unit.fraction, isRunning: status.isRunning, isFinished: unit.isFinished,
                    isFailed: unit.active.isEmpty && !unit.isFinished
                )
                    .padding(.top, 7)
                HStack(spacing: 8) {
                    Text(status.text)
                        .foregroundStyle(status.color)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if !unit.isFinished, !unit.active.isEmpty, status.isRunning || unit.fraction > 0 {
                        Text(verbatim: LocaleFormat.percent(unit.percent))
                            .foregroundStyle(Color.siloSecondaryText)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(.easeOut(duration: 0.25), value: unit.percent)
                    }
                }
                .font(.caption.monospacedDigit())
                .padding(.top, 6)
            }
        }
        .padding(14)
        .accessibilityElement(children: .contain)
    }

    /// Any saved poster of the title: its episodes share the series'.
    private var posterURL: URL? {
        let siblings = unit.seriesId.map { manager.records(forSeriesId: $0) } ?? []
        return (unit.records + siblings).lazy
            .compactMap { manager.tilePosterImageURL(for: $0) }.first
    }

    private var poster: some View {
        let lead = unit.lead
        return DownloadPosterThumb(
            thumbhash: lead.tileThumbhash, fileURL: posterURL,
            width: lead.isAudiobook ? 60 : 44, aspectRatio: lead.isAudiobook ? 1 : 2.0 / 3.0
        )
        .background(alignment: .trailing) {
            // More episodes behind the first.
            if unit.isGroup {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(white: 0.2))
                        .padding(.vertical, 5).offset(x: 7)
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(white: 0.29))
                        .padding(.vertical, 2.5).offset(x: 3.5)
                }
            }
        }
        .padding(.trailing, unit.isGroup ? 7 : 0)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var controls: some View {
        if unit.isFinished {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.siloStatusLive)
                .frame(width: 44, height: 44)
                .transition(.opacity)
                .accessibilityHidden(true)
        } else if unit.active.isEmpty {
            if !unit.isGroup {
                Button { retry(unit.failed) } label: { glyph("arrow.clockwise") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.commonRetry))
            }
        } else {
            Button(action: togglePaused) { glyph(unit.isPaused ? "play.fill" : "pause.fill") }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(unit.isPaused ? .downloadsActiveRowResumeDownload : .downloadsActiveRowPauseDownload))
        }
        if unit.isGroup, !unit.isFinished {
            Button(action: toggleExpanded) {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    .frame(width: 28, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(expanded ? .downloadsUnitHideEpisodes : .downloadsUnitShowEpisodes))
        }
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(Color.siloOnSurface)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 32, height: 32)
            .background(Circle().fill(Color.white.opacity(0.09)))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    // MARK: - Failures and episodes

    /// Failures stay in their card. The rest of the season carries on.
    @ViewBuilder private var failureFooter: some View {
        let failed = unit.failed
        if !failed.isEmpty, unit.isGroup {
            divider
            HStack(spacing: 12) {
                Text(failureText(failed))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Color.siloErrorInk)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button { retry(failed) } label: {
                    Text(.commonRetry)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.siloErrorInk)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.siloErrorInk.opacity(0.16)))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
        }
    }

    private func failureText(_ failed: [DownloadRecord]) -> String {
        if failed.count == 1, let number = failed[0].episodeNumber ?? failed[0].requestEpisodeNumber {
            return AppLanguage.string(.downloadsUnitEpisodeFailed(LocaleFormat.codeNumber(number)), locale: locale)
        }
        return AppLanguage.string(
            .downloadsUnitEpisodesFailed(count: failed.count, LocaleFormat.integer(failed.count, locale: locale)), locale: locale
        )
    }

    private var episodes: some View {
        VStack(spacing: 0) {
            divider
            ForEach(unit.records) { record in
                DownloadUnitEpisodeRow(
                    record: record, progress: manager.progress(for: record), showsSeason: unit.seasonNumber == nil,
                    onPlay: { router.playOffline(record) },
                    onRetry: { retry([record]) }
                )
                .contextMenu { episodeMenu(record) }
            }
            .padding(.vertical, 2)
        }
        .transition(.opacity)
    }

    @ViewBuilder private func episodeMenu(_ record: DownloadRecord) -> some View {
        if record.localStatus == .paused {
            Button { manager.resumeDownload(id: record.id) } label: { Label(.downloadsActionResume, systemImage: "play") }
        } else if record.localStatus.isActive {
            Button { manager.pauseDownload(id: record.id) } label: { Label(.downloadsActionPause, systemImage: "pause") }
        }
        Button(role: .destructive) { manager.deleteDownload(id: record.id) } label: {
            record.localStatus.isActive
                ? Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
                : Label(.downloadsActionRemove, systemImage: "trash")
        }
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
    }

    // MARK: - Actions

    @ViewBuilder private var menuItems: some View {
        if !unit.active.isEmpty {
            Button(action: togglePaused) {
                unit.isPaused ? Label(.downloadsActionResume, systemImage: "play") : Label(.downloadsActionPause, systemImage: "pause")
            }
        }
        #if os(iOS)
        if manager.canShowProgressOnLockScreen {
            Button { manager.showProgressOnLockScreen() } label: {
                Label(.downloadsManagerLockScreenProgress, systemImage: "lock.iphone")
            }
        }
        #endif
        Button(role: .destructive) { confirmingCancel = true } label: {
            Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
        }
    }

    private func togglePaused() {
        withAnimation(.easeInOut(duration: 0.2)) { manager.togglePaused(unit) }
    }

    private func toggleExpanded() {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.32, bounce: 0)) { expanded.toggle() }
    }

    private func retry(_ records: [DownloadRecord]) {
        for record in records { manager.retryDownload(id: record.id) }
    }

    // MARK: - Text

    private var title: String {
        guard let seriesId = unit.seriesId else { return unit.lead.displayTitle(locale: locale) }
        return unit.lead.seriesTitle ?? manager.subscription(forSeriesId: seriesId)?.seriesTitle
            ?? AppLanguage.string(.downloadsEntrySeriesFallback, locale: locale)
    }

    private var scope: String? {
        guard unit.isSeries else { return unit.lead.displaySubtitle(locale: locale) }
        guard unit.isGroup else {
            return unit.lead.seriesTitle == nil ? nil : unit.lead.displayTitle(locale: locale)
        }
        if let season = unit.seasonNumber {
            return AppLanguage.string(season <= 0 ? .detailSpecials : .downloadsEntrySeason(LocaleFormat.integer(season)), locale: locale)
        }
        let seasons = Set(unit.records.compactMap(\.seasonNumber)).count
        return seasons > 1 ? AppLanguage.string(.downloadsSeriesRowSeasons(seasons), locale: locale) : nil
    }

    private var cancelTitle: Text {
        let left = unit.active.count + unit.failed.count
        return unit.readyCount > 0
            ? Text(.downloadsUnitStopTitle(count: left, LocaleFormat.integer(left, locale: locale)))
            : Text(.downloadsUnitCancelTitle(title))
    }
}

/// One episode inside its season's card. Only the ones moving show progress;
/// the rest wait quietly.
struct DownloadUnitEpisodeRow: View {
    let record: DownloadRecord
    let progress: Double
    let showsSeason: Bool
    let onPlay: () -> Void
    let onRetry: () -> Void
    @Environment(\.locale) private var locale

    private var isMoving: Bool {
        switch record.localStatus {
        case .downloading, .fetchingAssets: return true
        case .preparing: return record.preparation?.state == "running"
        default: return false
        }
    }

    var body: some View {
        Button {
            if record.isPlayableOffline { onPlay() } else if record.localStatus == .failed { onRetry() }
        } label: {
            HStack(spacing: 10) {
                Text(verbatim: number)
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .frame(minWidth: showsSeason ? 44 : 22, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    // Its manifest, still on the way, names it.
                    Text(record.shownTitle(locale: locale) ?? String(repeating: " ", count: 24))
                        .font(.subheadline)
                        .lineLimit(1)
                        .redacted(reason: record.title == nil ? .placeholder : [])
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(record.localStatus == .failed ? Color.siloErrorInk : .siloSecondaryText)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                DownloadStateGlyph(record: record, progress: progress, isMoving: isMoving)
                    .frame(width: 24, height: 24)
            }
            .foregroundStyle(record.isOnDevice || isMoving ? Color.siloOnSurface : .siloSecondaryText)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isMoving
            ? Text(.downloadsActionProgressValue(LocaleFormat.integer(Int(progress * 100)))) : Text(verbatim: ""))
    }

    private var number: String {
        guard let episode = record.episodeNumber ?? record.requestEpisodeNumber else { return "" }
        if showsSeason, let season = record.seasonNumber {
            return EpisodeLabel.code(season: season, episode: episode, style: .dotted, locale: locale)
        }
        return LocaleFormat.codeNumber(episode)
    }

    private var detail: String? {
        switch record.localStatus {
        case .completed, .revoked: return DownloadFormatting.bytes(record.fileSize)
        case .failed: return record.failureReason
        case .paused: return AppLanguage.string(.downloadsActiveRowPaused, locale: locale)
        default:
            guard isMoving else { return nil }
            return AppLanguage.string(record.localStatus == .preparing ? .downloadsUnitGettingReady : .downloadsStatusDownloading, locale: locale)
        }
    }
}

/// A download's state in one small mark: an empty ring while it waits, a
/// filling one while it moves, a check once it can play.
struct DownloadStateGlyph: View {
    let record: DownloadRecord
    let progress: Double
    let isMoving: Bool

    var body: some View {
        switch record.localStatus {
        case .completed, .revoked:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(Color.siloStatusLive)
        case .failed:
            Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.siloErrorInk)
        default:
            ZStack {
                Circle().stroke(Color.white.opacity(0.18), lineWidth: isMoving ? 2 : 1.5)
                if isMoving || record.localStatus == .paused {
                    Circle()
                        .trim(from: 0, to: max(0.05, progress))
                        .stroke(Color.siloOnSurface.opacity(isMoving ? 1 : 0.4), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.45), value: progress)
                }
            }
            .frame(width: isMoving ? 20 : 18, height: isMoving ? 20 : 18)
        }
    }
}
#endif
