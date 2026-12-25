#if !os(tvOS)
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The series Download action. "One Time" downloads an episode, a season,
/// or every episode now. "Monitor" keeps a series downloading: All
/// Episodes, Future Episodes, or Last Season. Both start at the quality
/// set in Settings and can override it. The monitor's retention fields
/// (`delete_watched`, `max_storage_bytes`) are enforced on the device; the
/// server only soft-gates registration.
struct SeriesDownloadSheet: View {
    let seriesId: String
    let seriesTitle: String
    var seasons: [Season] = []
    /// The season the series page shows, offered for a one-time download.
    var selectedSeason: Season? = nil
    /// The episode the series page highlights, with the version its
    /// selector shows.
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
    /// The series' episode labels; "air_date" names episodes by date.
    var episodeLabels: String? = nil
    /// Opens on Monitor, for callers about an existing monitor.
    var startsOnMonitor = false

    enum Kind: Hashable { case oneTime, monitor }

    private enum OneTime: Hashable { case episode, season, all }

    /// A monitor row. `custom` stands for a specific-seasons monitor
    /// another client created; it can be kept, not chosen.
    private enum Rule: Hashable {
        case mode(SubscriptionMode)
        case custom
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.browseLibraryId) private var libraryId
    private var manager: DownloadManager { DownloadManager.shared }
    private var schedule: AutoDownloadSchedule { AutoDownloadSchedule.shared }

    @State private var kind: Kind = .oneTime
    @State private var oneTime: OneTime = .episode
    @State private var rule: Rule = .mode(.future)
    @State private var deleteWatched = DownloadSettings.shared.defaultDeleteWatched
    @State private var maxStorageBytes: Int64 = 0
    @State private var oneTimeQuality = DownloadFormat.original.rawValue
    @State private var monitorQuality = DownloadFormat.original.rawValue
    @State private var fileId: Int?
    /// The edition picked here or on the page; Auto stays within it.
    @State private var editionId: String?
    @State private var loadedWatchDetail: WatchDetail?
    @State private var loadedWatchDetailLibraryId: Int?
    @State private var loadedWatchDetailOwner: SessionOwner?
    @State private var watchDetailRequestGeneration: UInt64 = 0
    @State private var space: DownloadSpace?
    @State private var loadedSeasons: [Season] = []
    @State private var prefilled = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var confirmingStop = false

    private var existing: DownloadSubscription? { manager.subscription(forSeriesId: seriesId) }
    /// An existing monitor stays reachable, so it can be stopped, even when
    /// the server no longer offers monitoring.
    /// A new monitor also needs a rule the sheet can offer: a server that
    /// advertises only specific seasons has none.
    private var canShowMonitor: Bool { (manager.canMonitorSeries && !ruleRows.isEmpty) || existing != nil }
    private var isMonitoring: Bool { existing?.active == true }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker(selection: $kind) {
                        Text(.downloadsSeriesSheetOneTime).tag(Kind.oneTime)
                        if canShowMonitor {
                            Text(.downloadsSeriesSheetMonitor).tag(Kind.monitor)
                        }
                    } label: {
                        Text(.audiobookDetailDownload)
                    }
                    .pickerStyle(.segmented)

                    Text(kind == .oneTime
                         ? .downloadsSeriesSheetOneTimeHint
                         : LocalizedStringResource.downloadsSeriesSheetMonitorHint(Self.deviceName))
                        .font(.footnote)
                        .foregroundColor(.siloSecondaryText)
                        .padding(.horizontal, 4)

                    if kind == .oneTime {
                        optionList(oneTimeRows.map { row in
                            Option(id: AnyHashable(row), title: title(for: row), detail: detail(for: row),
                                   selected: oneTime == row, enabled: isAvailable(row)) { oneTime = row }
                        })
                        if showsEditionPicker {
                            editionPickerSection
                        }
                        if showsVersionPicker {
                            versionPickerSection
                        }
                        card {
                            qualityRow(selection: $oneTimeQuality, locked: oneTimeQualityLocked)
                        }
                    } else {
                        optionList(ruleRows.map { row in
                            Option(id: AnyHashable(row), title: title(for: row), detail: detail(for: row),
                                   selected: rule == row, enabled: true) { rule = row }
                        })
                        settingsCard
                        if existing != nil {
                            Button(role: .destructive) { confirmingStop = true } label: { Text(.downloadsSeriesSheetStopMonitoring) }
                                .font(.system(size: 15.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.top, 2)
                                .disabled(isWorking)
                        }
                    }

                    if !summary.isEmpty {
                        Text(summary)
                            .font(.subheadline)
                            .foregroundColor(.siloSecondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 16)
                .animation(.easeInOut(duration: 0.2), value: kind)
                .animation(.easeInOut(duration: 0.2), value: oneTime)
            }
            .scrollIndicators(.visible)
            .safeAreaInset(edge: .bottom) { primaryButton }
            .navigationTitle(seriesTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .siloSheetBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.page)
        #endif
        .onChange(of: manager.availableFormats) { _, _ in clampQualities() }
        .onChange(of: versions.map(\.fileId)) { _, _ in syncVersionSelection() }
        .onChange(of: episode?.contentId) { _, _ in
            loadedWatchDetail = nil
            loadedWatchDetailLibraryId = nil
            loadedWatchDetailOwner = nil
            fileId = selectedVersionFileId
            editionId = selectedEditionId
            syncVersionSelection()
        }
        .onChange(of: libraryId) { _, _ in
            loadedWatchDetail = nil
            loadedWatchDetailLibraryId = nil
            loadedWatchDetailOwner = nil
        }
        .task(id: episodeVersionLoadKey) {
            await loadEpisodeVersionsIfNeeded()
        }
        .task {
            prefill()
            space = .current()
            async let capabilityLoad: Void = manager.refreshCapability()
            async let seasonsLoad: Void = loadSeasonsIfNeeded()
            _ = await (capabilityLoad, seasonsLoad)
            guard !Task.isCancelled else { return }
            clampQualities()
            clampOneTimeScope()
            await schedule.refresh(evenWithoutMonitors: true)
        }
        .alert(
            kind == .oneTime ? Text(.downloadsSeriesSheetDownloadFailed) : Text(.downloadsSeriesSheetSaveFailed),
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button(role: .cancel) {} label: { Text(.downloadsSeriesSheetOk) }
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
        .alert(Text(.downloadsSeriesSheetStopTitle(seriesTitle)), isPresented: $confirmingStop) {
            Button(role: .destructive, action: stopMonitoring) { Text(.downloadsSeriesSheetStop) }
            Button(role: .cancel) {} label: { Text(.downloadsManagerKeep) }
        } message: {
            Text(.downloadsSeriesSheetStopMessage(Self.deviceName))
        }
    }

    // MARK: - Rows

    private struct Option: Identifiable {
        let id: AnyHashable
        let title: String
        let detail: String
        let selected: Bool
        let enabled: Bool
        let select: () -> Void
    }

    private func optionList(_ options: [Option]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                if index > 0 { Divider().overlay(Color.siloDivider).padding(.leading, 52) }
                Button(action: option.select) {
                    HStack(spacing: 14) {
                        Image(systemName: option.selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22))
                            .foregroundColor(option.selected ? .siloOnSurface : .siloSecondaryText.opacity(0.6))
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title)
                                .font(.system(size: 16.5, weight: .semibold))
                                .foregroundColor(.siloOnSurface)
                            if !option.detail.isEmpty {
                                Text(option.detail)
                                    .font(.footnote)
                                    .foregroundColor(.siloSecondaryText)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .opacity(option.enabled ? 1 : 0.45)
                }
                .buttonStyle(.plain)
                .disabled(!option.enabled)
                .accessibilityAddTraits(option.selected ? .isSelected : [])
            }
        }
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    /// The presets this user may download in, in the server's order, plus
    /// `kept` when it isn't one, so an existing monitor's stored quality
    /// stays representable.
    private func qualityChoices(keeping kept: String?) -> [DownloadFormat] {
        var formats = manager.availableFormats
        if formats.isEmpty { formats = [.original] }
        if let kept, let stored = DownloadFormat(rawValue: kept), !formats.contains(stored) {
            formats.append(stored)
        }
        return formats
    }

    /// A one-time or new-monitor choice the server no longer offers falls
    /// back to the Settings default, so the menu never shows a quality the
    /// request wouldn't use. An existing monitor keeps its stored quality.
    private func clampQualities() {
        let allowed = manager.capability?.qualityPresets ?? []
        let preferred = DownloadSettings.shared.resolvedFormat(allowedFormats: allowed)
        if !allowed.contains(oneTimeQuality) { oneTimeQuality = preferred }
        if existing == nil, !allowed.contains(monitorQuality) { monitorQuality = preferred }
    }

    private func qualityLabel(_ raw: String) -> String {
        guard let format = DownloadFormat(rawValue: raw) else { return raw }
        return manager.capability?.label(for: format) ?? format.displayName
    }

    /// A quality menu. `locked` shows Original alone, for a server that
    /// downloads seasons or monitors only in original quality.
    private func qualityRow(selection: Binding<String>, locked: Bool, keeping kept: String? = nil) -> some View {
        let choices = qualityChoices(keeping: kept)
        let isMenu = !locked && choices.count > 1
        return HStack {
            // The menu carries its own "Quality" label for VoiceOver.
            Text(.downloadsSettingsQuality)
                .foregroundColor(.siloOnSurface)
                .accessibilityHidden(isMenu)
            Spacer()
            if !isMenu {
                Text(locked ? DownloadFormat.original.displayName : qualityLabel(selection.wrappedValue))
                    .foregroundColor(.siloSecondaryText)
                    .padding(.trailing, 10)
                    .padding(.vertical, 7)
            } else {
                Picker(selection: selection) {
                    ForEach(choices, id: \.self) { format in
                        Text(qualityLabel(format.rawValue)).tag(format.rawValue)
                    }
                } label: {
                    Text(.downloadsSettingsQuality)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.siloSecondaryText)
                // At its natural width: sharing the row with the label wraps
                // a value like "1 Mbps · up to 480p" out of the row.
                .fixedSize()
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .accessibilityElement(children: isMenu ? .contain : .combine)
    }

    private var settingsCard: some View {
        card {
            qualityRow(selection: $monitorQuality, locked: !manager.canChooseMonitorQuality,
                       keeping: existing.map { $0.quality ?? DownloadFormat.original.rawValue })
            Divider().overlay(Color.siloDivider).padding(.leading, 16)
            Toggle(isOn: $deleteWatched) { Text(.downloadsSettingsDeleteWatched) }
                .tint(.siloSwitchOn)
                .foregroundColor(.siloOnSurface)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            Divider().overlay(Color.siloDivider).padding(.leading, 16)
            HStack {
                // The menu carries its own "Storage limit" label for VoiceOver.
                Text(.downloadsSeriesSheetStorageLimit)
                    .foregroundColor(.siloOnSurface)
                    .accessibilityHidden(true)
                Spacer()
                Picker(selection: $maxStorageBytes) {
                    ForEach(storageLimitOptions, id: \.self) { bytes in
                        (bytes == 0 ? Text(.downloadsSeriesSheetStorageLimitNone) : Text(AutoDownloadRules.limitText(bytes)))
                            .tag(bytes)
                    }
                } label: {
                    Text(.downloadsSeriesSheetStorageLimit)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(.siloSecondaryText)
                // At its natural width, like the Quality menu.
                .fixedSize()
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
        }
    }

    /// One Time needs an available row; Monitor needs the server to still
    /// offer monitoring (an existing monitor can only be stopped).
    private var primaryEnabled: Bool {
        switch kind {
        case .oneTime: return oneTimeRows.contains(oneTime) && isAvailable(oneTime)
        case .monitor: return manager.canMonitorSeries && ruleRows.contains(rule)
        }
    }

    private var primaryButton: some View {
        VStack(spacing: 8) {
            if kind == .oneTime, let warning = sizeWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            Button(action: kind == .oneTime ? downloadOnce : saveMonitor) {
                Group {
                    if isWorking {
                        ProgressView().tint(.black)
                    } else {
                        Text(primaryTitle).fontWeight(.bold)
                    }
                }
                .font(.system(size: 17))
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Color.siloOnSurface)
                .foregroundColor(.black)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isWorking || !primaryEnabled)
            .opacity(primaryEnabled ? 1 : 0.5)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(.bar)
    }

    // MARK: - Version & Edition

    struct EpisodeVersionLoadFence: Equatable {
        let generation: UInt64
        let episodeId: String
        let libraryId: Int?
        let owner: SessionOwner?
        let writeToken: UInt64

        func matches(
            generation: UInt64,
            episodeId: String?,
            libraryId: Int?,
            owner: SessionOwner?,
            wasInvalidated: Bool
        ) -> Bool {
            self.generation == generation
                && episodeId == self.episodeId
                && libraryId == self.libraryId
                && owner == self.owner
                && !wasInvalidated
        }
    }

    private struct EpisodeVersionLoadKey: Equatable {
        let episodeId: String?
        let libraryId: Int?
        let owner: SessionOwner?
        let needsFallback: Bool
    }

    /// Drops a pinned file ID once a non-empty version list no longer contains
    /// it, so Auto stays checked instead of leaving no version row selected.
    static func sanitizedFileId(_ fileId: Int?, in versions: [FileVersion]) -> Int? {
        guard let fileId else { return nil }
        guard !versions.isEmpty else { return fileId }
        return versions.contains(where: { $0.fileId == fileId }) ? fileId : nil
    }

    /// Locks the opening edition so Auto never re-ranks across cuts while the
    /// sheet stays open.
    static func openingEditionId(
        currentEditionId: String?,
        versions: [FileVersion],
        selectedFileId: Int?,
        lastFileId: Int?,
        lastFileInProgress: Bool,
        preferredQualityId: String?,
        lastEditionKey: String?,
        variants: [PlaybackVariant]?
    ) -> String? {
        guard currentEditionId == nil, !versions.isEmpty else { return currentEditionId }
        let opening = DetailVersionSelection.displayVersion(
            versions: versions,
            selectedFileId: sanitizedFileId(selectedFileId, in: versions),
            lastFileId: lastFileId,
            lastFileInProgress: lastFileInProgress,
            preferredQualityId: preferredQualityId,
            editionId: nil,
            lastEditionKey: lastEditionKey,
            variants: variants
        )
        return PlaybackEditions.edition(forFileId: opening?.fileId, in: versions)?.id
    }

    /// Resolves the file ID sent with one-time episode, season, and series
    /// requests, falling back to a pre-loaded pin or `fallbackEpisodeFileId`
    /// while version metadata is still loading.
    static func resolvedRequestFileId(
        versions: [FileVersion],
        selectedFileId: Int?,
        fallbackEpisodeFileId: Int?,
        lastFileId: Int?,
        lastFileInProgress: Bool,
        preferredQualityId: String?,
        editionId: String?,
        lastEditionKey: String?,
        variants: [PlaybackVariant]?
    ) -> Int? {
        let effectiveFileId = sanitizedFileId(selectedFileId, in: versions)
        let resolved = DetailVersionSelection.displayVersion(
            versions: versions,
            selectedFileId: effectiveFileId,
            lastFileId: lastFileId,
            lastFileInProgress: lastFileInProgress,
            preferredQualityId: preferredQualityId,
            editionId: editionId,
            lastEditionKey: lastEditionKey,
            variants: variants
        )
        return resolved?.fileId ?? effectiveFileId ?? fallbackEpisodeFileId
    }

    private var episodeVersionLoadKey: EpisodeVersionLoadKey {
        EpisodeVersionLoadKey(
            episodeId: episode?.contentId,
            libraryId: libraryId,
            owner: SessionOwner.current(),
            needsFallback: episode != nil && versions.isEmpty
        )
    }

    private var fallbackWatchDetail: WatchDetail? {
        guard let episode,
              loadedWatchDetail?.contentId == episode.contentId,
              loadedWatchDetailLibraryId == libraryId,
              loadedWatchDetailOwner == SessionOwner.current() else { return nil }
        return loadedWatchDetail
    }

    private var effectiveVersions: [FileVersion] {
        versions.isEmpty ? (fallbackWatchDetail?.versions ?? []) : versions
    }

    private var effectiveLastVersionFileId: Int? {
        versions.isEmpty ? fallbackWatchDetail?.userData?.lastFileId : lastVersionFileId
    }

    private var effectiveLastFileInProgress: Bool {
        versions.isEmpty ? (fallbackWatchDetail?.userData?.hasResumePoint ?? false) : lastFileInProgress
    }

    private var effectiveLastEditionKey: String? {
        versions.isEmpty ? fallbackWatchDetail?.userData?.lastEditionKey : lastEditionKey
    }

    private var effectiveVariants: [PlaybackVariant]? {
        versions.isEmpty ? fallbackWatchDetail?.playbackVariants : variants
    }

    private var editions: [PlaybackEditions.Edition] {
        PlaybackEditions.editions(from: effectiveVersions, variants: effectiveVariants)
    }

    private var effectiveVersion: FileVersion? {
        resolvedVersion(fileId: fileId)
    }

    private func resolvedVersion(fileId: Int?) -> FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: effectiveVersions,
            selectedFileId: fileId,
            lastFileId: effectiveLastVersionFileId,
            lastFileInProgress: effectiveLastFileInProgress,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: editionId,
            lastEditionKey: effectiveLastEditionKey,
            variants: effectiveVariants
        )
    }

    private var currentEdition: PlaybackEditions.Edition? {
        DetailPlaybackFormatting.currentEdition(
            versions: effectiveVersions,
            currentVersion: effectiveVersion
        )
    }

    private var scopedVersions: [FileVersion] {
        DetailPlaybackFormatting.versionSelectorVersions(
            versions: effectiveVersions,
            currentVersion: effectiveVersion
        )
    }

    private var canChooseVersionForScope: Bool {
        oneTime == .episode || manager.canChooseBatchVersion
    }

    private var showsEditionPicker: Bool {
        canChooseVersionForScope && editions.count > 1
    }

    private var showsVersionPicker: Bool {
        canChooseVersionForScope && scopedVersions.count > 1
    }

    private var effectiveRequestFileId: Int? {
        Self.resolvedRequestFileId(
            versions: effectiveVersions,
            selectedFileId: fileId,
            fallbackEpisodeFileId: episodeFileId,
            lastFileId: effectiveLastVersionFileId,
            lastFileInProgress: effectiveLastFileInProgress,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: editionId,
            lastEditionKey: effectiveLastEditionKey,
            variants: effectiveVariants
        )
    }

    private var sizeWarning: String? {
        guard oneTime == .episode else {
            // A season's size is unknown here, but a full device takes none of it.
            return space?.fits(expected: 0) == false ? AppLanguage.string(.downloadsFailureStorageFull, locale: locale) : nil
        }
        return DownloadSizeEstimate.estimate(versions: effectiveVersions, fileId: effectiveVersion?.fileId)?
            .warning(space: space)?.text
    }

    private var editionPickerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader(.downloadsOptionsEdition)
            optionList(editions.map { edition in
                Option(
                    id: AnyHashable("edition-\(edition.id)"),
                    title: PlaybackEditions.displayLabel(edition.label, locale: locale),
                    detail: text(.downloadsOptionsVersionCount(
                        count: edition.versions.count,
                        LocaleFormat.integer(edition.versions.count, locale: locale)
                    )),
                    selected: currentEdition?.id == edition.id,
                    enabled: true
                ) {
                    editionId = edition.id
                    fileId = nil
                }
            })
        }
    }

    private var versionPickerSection: some View {
        let includeSize = oneTime == .episode
        let rows = DownloadVersionOptions.rows(
            from: scopedVersions,
            includeSize: includeSize,
            locale: locale
        )
        let autoDetail = DownloadVersionOptions.autoDetail(
            for: resolvedVersion(fileId: nil),
            in: scopedVersions,
            includeSize: includeSize,
            locale: locale
        )
        let checkedFileId = Self.sanitizedFileId(fileId, in: scopedVersions)
        var options: [Option] = [
            Option(
                id: AnyHashable("version-auto"),
                title: text(.playerVersionsAuto),
                detail: autoDetail,
                selected: checkedFileId == nil,
                enabled: true
            ) { fileId = nil },
        ]
        options.append(contentsOf: rows.map { row in
            Option(
                id: AnyHashable("version-\(row.version.fileId)"),
                title: row.title,
                detail: row.detail ?? "",
                selected: checkedFileId == row.version.fileId,
                enabled: true
            ) { fileId = row.version.fileId }
        })
        return VStack(alignment: .leading, spacing: 6) {
            sectionHeader(.detailVersion)
            optionList(options)
        }
    }

    private func sectionHeader(_ resource: LocalizedStringResource) -> some View {
        Text(resource)
            .font(.footnote.weight(.medium))
            .foregroundColor(.siloSecondaryText)
            .padding(.horizontal, 4)
    }

    // MARK: - One time

    private var allSeasons: [Season] {
        (seasons.isEmpty ? loadedSeasons : seasons).sorted { $0.seasonNumber < $1.seasonNumber }
    }

    /// The season a one-time season download takes: the one the page
    /// shows, else the newest regular season.
    private var oneTimeSeason: Season? {
        selectedSeason ?? allSeasons.last { $0.seasonNumber > 0 && $0.isSpecials != true }
    }

    private var oneTimeRows: [OneTime] {
        var rows: [OneTime] = []
        if episode != nil { rows.append(.episode) }
        if manager.canDownloadSeason, oneTimeSeason != nil { rows.append(.season) }
        rows.append(.all)
        return rows
    }

    private var episodeDownloaded: Bool {
        episode.map {
            manager.isDownloaded(contentId: $0.contentId) || manager.isInFlight(contentId: $0.contentId)
                || manager.isRegistering(contentId: $0.contentId)
        } ?? false
    }

    private func isAvailable(_ row: OneTime) -> Bool {
        switch row {
        case .episode: return episode != nil && !episodeDownloaded
        case .season: return manager.canDownloadSeason && oneTimeSeason != nil
        case .all: return true
        }
    }

    private func clampOneTimeScope() {
        guard !oneTimeRows.contains(oneTime) || !isAvailable(oneTime) else { return }
        oneTime = oneTimeRows.first(where: isAvailable) ?? .all
    }

    private func text(_ resource: LocalizedStringResource) -> String {
        AppLanguage.string(resource, locale: locale)
    }

    private func title(for row: OneTime) -> String {
        switch row {
        case .episode:
            guard let episode else { return text(.downloadsSeriesSheetThisEpisode) }
            let code = EpisodeLabel.text(
                season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                style: .caption, labels: episodeLabels, airDate: episode.airDate, locale: locale
            )
            if let title = episode.title { return EpisodeCardCaption.titled(code: code, title: title, locale: locale) }
            // An untitled game named by its air date shows the date alone,
            // not its synthetic "Episode 296".
            if EpisodeLabel.isNamedByDate(labels: episodeLabels, airDate: episode.airDate) { return code }
            let name = text(.detailEpisode(LocaleFormat.integer(episode.episodeNumber, locale: locale)))
            return EpisodeCardCaption.titled(code: code, title: name, locale: locale)
        case .season: return oneTimeSeason?.displayName(locale: locale) ?? text(.downloadsSeriesSheetSeason)
        case .all: return text(.downloadsSeriesSheetAllEpisodes)
        }
    }

    private func detail(for row: OneTime) -> String {
        switch row {
        case .episode:
            if let episode, manager.isDownloaded(contentId: episode.contentId) {
                return text(.downloadsSeriesSheetOnDevice(Self.deviceName))
            }
            if episodeDownloaded { return text(.downloadsStatusDownloading) }
            return text(.downloadsSeriesSheetThisEpisodeOnly)
        case .season:
            let count = oneTimeSeason?.episodeCount ?? 0
            return text(.downloadsSeriesRowEpisodes(count: count, LocaleFormat.integer(count)))
        case .all:
            return text(.downloadsSeriesSheetEverySeason)
        }
    }

    /// A season or series download on a server that takes them only in
    /// original quality.
    private var oneTimeQualityLocked: Bool { oneTime != .episode && !manager.canChooseBatchQuality }

    private var oneTimeEffectiveQuality: String {
        oneTimeQualityLocked ? DownloadFormat.original.rawValue : oneTimeQuality
    }

    private func downloadOnce() {
        let targetScope = oneTime
        let targetFileId = effectiveRequestFileId
        let targetQuality = oneTimeQuality
        let targetBatchQuality = oneTimeEffectiveQuality
        let targetEpisode = episode
        let targetSeason = oneTimeSeason
        isWorking = true
        Task {
            do {
                switch targetScope {
                case .episode:
                    guard let targetEpisode else { break }
                    try await manager.downloadEpisode(
                        seriesId: seriesId,
                        episodeId: targetEpisode.contentId,
                        // Stored English (D44); rows show it in the app language.
                        displayTitle: targetEpisode.title ?? DownloadRecord.storedEpisodeName(targetEpisode.episodeNumber),
                        displaySubtitle: "S\(targetEpisode.seasonNumber) · E\(targetEpisode.episodeNumber)", // i18n-ignore: stored English (D44)
                        seasonNumber: targetEpisode.seasonNumber,
                        episodeNumber: targetEpisode.episodeNumber,
                        episodeLabels: episodeLabels,
                        airDate: targetEpisode.airDate,
                        posterThumbhash: posterThumbhash,
                        fileId: targetFileId,
                        quality: targetQuality
                    )
                case .season:
                    guard let targetSeason else { break }
                    // Every episode follows the selected version template when supported.
                    try await manager.downloadSeason(
                        seriesId: seriesId, seasonNumber: targetSeason.seasonNumber, fileId: targetFileId,
                        quality: targetBatchQuality, seriesTitle: seriesTitle, posterThumbhash: posterThumbhash)
                case .all:
                    try await manager.downloadSeries(
                        seriesId: seriesId, fileId: targetFileId, quality: targetBatchQuality,
                        seriesTitle: seriesTitle, posterThumbhash: posterThumbhash)
                }
                dismiss()
            } catch DownloadError.registrationAlreadyInFlight {
                // The original request owns the Preparing state.
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    // MARK: - Monitor

    private var ruleRows: [Rule] {
        let advertised = manager.monitoringModes.isEmpty ? SubscriptionMode.allCases : manager.monitoringModes
        // An existing monitor's rule stays listed, so it can be kept, even
        // when the server no longer advertises it.
        let current = existing.flatMap { SubscriptionMode(rawValue: $0.mode) }
        var rows = [SubscriptionMode.all, .future, .latestSeason]
            .filter { advertised.contains($0) || $0 == current }
            .map(Rule.mode)
        if current == .specificSeasons { rows.append(.custom) }
        return rows
    }

    /// The season "Last Season" starts from: the monitor's own when it
    /// already uses that rule, else the newest regular season.
    private var latestSeasonNumber: Int? {
        if let existing, existing.mode == SubscriptionMode.latestSeason.rawValue, let target = existing.targetSeason {
            return target
        }
        return allSeasons.filter { $0.seasonNumber > 0 && $0.isSpecials != true }.map(\.seasonNumber).max()
    }

    private func title(for row: Rule) -> String {
        switch row {
        case .mode(let mode): return mode.displayName
        case .custom: return text(.downloadsSeriesSheetCustom)
        }
    }

    private func detail(for row: Rule) -> String {
        switch row {
        case .mode(.all): return text(.downloadsSeriesSheetRuleAll)
        case .mode(.future): return text(.downloadsSeriesSheetRuleFuture)
        case .mode(.latestSeason):
            guard let latestSeasonNumber else { return text(.downloadsSeriesSheetRuleLatest) }
            return text(.downloadsSeriesSheetRuleLatestFrom(LocaleFormat.integer(latestSeasonNumber)))
        case .mode(.specificSeasons), .custom:
            return AutoDownloadRules.seasonList(existing?.seasonNumbers ?? [])
        }
    }

    /// Common caps, plus the stored value when it doesn't match one, so a
    /// limit another client wrote stays as it is unless the user picks
    /// another.
    private var storageLimitOptions: [Int64] {
        var options = [0, 10, 25, 50, 100].map { Int64($0) * DownloadSettings.bytesPerGB }
        if !options.contains(maxStorageBytes) {
            options.append(maxStorageBytes)
            options.sort()
        }
        return options
    }

    private var monitorHasChanges: Bool {
        guard let existing, existing.active else { return true }
        return Self.rule(for: existing) != rule
            || existing.deleteWatched != deleteWatched
            || existing.maxStorageBytes != maxStorageBytes
            || monitorQualityChange(from: existing) != nil
    }

    /// The quality to send, or nil when it stays as stored. An unchanged
    /// quality is never resent: the server rechecks transcode permission
    /// for any quality it receives.
    private func monitorQualityChange(from existing: DownloadSubscription?) -> String? {
        guard manager.canChooseMonitorQuality else { return nil }
        guard let existing else { return monitorQuality }
        return (existing.quality ?? DownloadFormat.original.rawValue) == monitorQuality ? nil : monitorQuality
    }

    private static func rule(for subscription: DownloadSubscription) -> Rule {
        let mode = SubscriptionMode(rawValue: subscription.mode) ?? .future
        return mode == .specificSeasons ? .custom : .mode(mode)
    }

    private func saveMonitor() {
        guard monitorHasChanges else {
            dismiss()
            return
        }
        isWorking = true
        Task {
            do {
                switch (rule, existing) {
                case (.custom, let existing?):
                    try await manager.updateSubscription(
                        id: existing.id, deleteWatched: deleteWatched, maxStorageBytes: maxStorageBytes, active: true,
                        quality: monitorQualityChange(from: existing))
                case (.mode(let mode), let existing?):
                    // An unchanged rule isn't resent: the server may no longer
                    // accept it as a new choice.
                    try await manager.updateSubscription(
                        id: existing.id, mode: rule == Self.rule(for: existing) ? nil : mode,
                        deleteWatched: deleteWatched, maxStorageBytes: maxStorageBytes, active: true,
                        quality: monitorQualityChange(from: existing))
                case (.mode(let mode), nil):
                    try await manager.createSubscription(
                        seriesId: seriesId, seriesTitle: seriesTitle, mode: mode, seasonNumbers: nil,
                        deleteWatched: deleteWatched, maxStorageBytes: maxStorageBytes,
                        quality: monitorQualityChange(from: nil))
                case (.custom, nil):
                    break
                }
                schedule.subscriptionsChanged()
                dismiss()
            } catch {
                // Keep the sheet up so the choice isn't lost.
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func stopMonitoring() {
        guard let existing else { return }
        Task {
            await manager.deleteSubscription(id: existing.id)
            schedule.subscriptionsChanged()
            dismiss()
        }
    }

    // MARK: - Shared

    private var primaryTitle: String {
        switch kind {
        case .oneTime: return text(.audiobookDetailDownload)
        case .monitor: return text(isMonitoring ? .commonSave : .downloadsSeriesSheetStartMonitoring)
        }
    }

    /// One plain sentence on what happens next.
    private var summary: String {
        switch kind {
        case .oneTime:
            if oneTime == .episode { return "" }
            if oneTimeQualityLocked { return text(.downloadsSeriesSheetBatchOriginal) }
            return oneTimeQuality == DownloadFormat.original.rawValue
                ? "" : text(.downloadsSeriesSheetSkipUnconvertible)
        case .monitor:
            let mode: SubscriptionMode
            switch rule {
            case .mode(let picked): mode = picked
            case .custom: mode = .specificSeasons
            }
            let quality = manager.canChooseMonitorQuality ? monitorQuality : DownloadFormat.original.rawValue
            var sentence = quality == DownloadFormat.original.rawValue
                ? text(.downloadsSeriesSheetMonitorOriginal)
                : text(.downloadsSeriesSheetMonitorQuality(DownloadFormat(rawValue: quality)?.displayName ?? quality))
            if let next = AutoDownloadRules.nextEpisode(
                mode: mode,
                targetSeason: mode == .latestSeason ? latestSeasonNumber : nil,
                seasonNumbers: existing?.seasonNumbers,
                upcoming: schedule.upcoming(forSeriesId: seriesId),
                excluding: manager.knownEpisodeIds(forSeriesId: seriesId)
            ) {
                sentence = AutoDownloadRules.headline(.next(next)) + ". " + sentence
            }
            return sentence
        }
    }

    static var deviceName: String {
        #if os(iOS)
        UIDevice.current.model
        #else
        "Mac"
        #endif
    }

    private func prefill() {
        guard !prefilled else { return }
        prefilled = true
        fileId = selectedVersionFileId
        editionId = selectedEditionId
        syncVersionSelection()
        let preferred = DownloadSettings.shared.resolvedFormat(allowedFormats: manager.capability?.qualityPresets ?? [])
        oneTimeQuality = preferred
        monitorQuality = preferred
        if let existing {
            monitorQuality = existing.quality ?? DownloadFormat.original.rawValue
            rule = Self.rule(for: existing)
            deleteWatched = existing.deleteWatched
            maxStorageBytes = existing.maxStorageBytes
        } else if !ruleRows.contains(rule), let first = ruleRows.first {
            // The server may not offer Future Episodes.
            rule = first
        }
        if canShowMonitor, startsOnMonitor || isMonitoring {
            kind = .monitor
        }
        if !isAvailable(oneTime), let first = oneTimeRows.first(where: isAvailable) {
            oneTime = first
        }
    }

    private func syncVersionSelection() {
        fileId = Self.sanitizedFileId(fileId, in: effectiveVersions)
        editionId = Self.openingEditionId(
            currentEditionId: editionId,
            versions: effectiveVersions,
            selectedFileId: fileId,
            lastFileId: effectiveLastVersionFileId,
            lastFileInProgress: effectiveLastFileInProgress,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            lastEditionKey: effectiveLastEditionKey,
            variants: effectiveVariants
        )
    }

    private func loadEpisodeVersionsIfNeeded() async {
        watchDetailRequestGeneration &+= 1
        guard let episode, versions.isEmpty, fallbackWatchDetail == nil else { return }
        let fence = EpisodeVersionLoadFence(
            generation: watchDetailRequestGeneration,
            episodeId: episode.contentId,
            libraryId: libraryId,
            owner: SessionOwner.current(),
            writeToken: ResponseCache.shared.writeToken
        )
        let cacheKey = CacheKey.itemWatchDetail(fence.episodeId, libraryId: fence.libraryId)
        if let detail = try? await MetadataRequestPool.shared.watchDetail(
            contentId: fence.episodeId,
            libraryId: fence.libraryId
        ) {
            guard !Task.isCancelled,
                  fence.matches(
                      generation: watchDetailRequestGeneration,
                      episodeId: self.episode?.contentId,
                      libraryId: self.libraryId,
                      owner: SessionOwner.current(),
                      wasInvalidated: ResponseCache.shared.wasInvalidated(cacheKey, after: fence.writeToken)
                  ) else { return }
            loadedWatchDetail = detail
            loadedWatchDetailLibraryId = fence.libraryId
            loadedWatchDetailOwner = fence.owner
            syncVersionSelection()
        }
    }

    private func loadSeasonsIfNeeded() async {
        guard seasons.isEmpty, loadedSeasons.isEmpty else { return }
        if let response = try? await SiloAPI.shared.seasons(seriesId: seriesId) {
            loadedSeasons = response.seasons
        }
    }
}
#endif
