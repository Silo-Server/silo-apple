#if !os(tvOS)
import SwiftUI

/// Download control for the movie, episode and audiobook detail action
/// rows. Reads the
/// live record straight from `DownloadManager.shared` (an `@Observable`
/// singleton), so it reflects download progress without the detail view
/// model having to thread any state through.
///
/// Draws a bare glyph over a state-derived caption, sized like the
/// neighboring Favorite / Watchlist / Mark Seen actions.
struct DownloadActionButton: View {
    private enum Kind {
        case movie
        case episode
        /// A single-file book, saved as it is: no quality or version choice.
        /// The server's resume point and book length seed offline resume.
        case audiobook(fileId: Int, resumePosition: Double?, duration: Double?)
    }

    private let contentId: String
    private let kind: Kind
    private let seriesId: String?
    private let displayTitle: String
    /// Stored with the record in English (D44); rows build the shown
    /// season and episode from `seasonNumber` and `episodeNumber`.
    private let displaySubtitle: String?
    private let seasonNumber: Int?
    private let episodeNumber: Int?
    /// The series' episode labels and the episode's air date, stored so the
    /// Downloads rows of a date-labeled series show the date.
    private let episodeLabels: String?
    private let airDate: String?
    private let year: Int?
    private let posterThumbhash: String?
    /// Full version metadata for the options sheet and the large-file guard.
    private let versions: [FileVersion]
    private let selectedVersionFileId: Int?
    private let selectedEditionId: String?
    private let lastVersionFileId: Int?
    private let lastFileInProgress: Bool
    private let lastEditionKey: String?
    private let variants: [PlaybackVariant]?
    /// Owned by the detail screen so its overflow menu can open the same
    /// options sheet.
    @Binding private var showOptions: Bool

    private var manager: DownloadManager { DownloadManager.shared }
    private var record: DownloadRecord? { manager.record(forContentId: contentId) }
    private var isRegistrationPending: Bool { manager.isRegistering(contentId: contentId) }
    @State private var confirmingCancel = false
    /// Guard text for the pre-download confirmation; non-nil presents it.
    @State private var largeDownloadWarning: String?
    /// The file the large-download warning describes, so confirming it
    /// downloads that file even if the connection changed Auto's meanwhile.
    @State private var warnedFileId: Int?
    /// Short-lived caption above the button; non-nil shows it.
    @State private var startNotice: LocalizedStringResource?
    @State private var startFeedbackCount = 0
    @State private var failFeedbackCount = 0

    /// Detail action-row button, driven by the screen's `ItemDetail`.
    init(
        detail: ItemDetail,
        versions: [FileVersion],
        selectedVersionFileId: Int?,
        selectedEditionId: String?,
        showOptions: Binding<Bool>
    ) {
        contentId = detail.contentId
        kind = detail.type == "episode" ? .episode : .movie
        seriesId = detail.seriesId
        displayTitle = detail.title
        displaySubtitle = Self.episodeSubtitle(
            seasonNumber: detail.seasonNumber,
            episodeNumber: detail.episodeNumber,
            fallback: detail.seriesTitle
        )
        seasonNumber = detail.seasonNumber
        episodeNumber = detail.episodeNumber
        episodeLabels = detail.episodeLabels
        airDate = detail.airDate
        year = detail.year
        posterThumbhash = detail.posterThumbhash
        self.versions = versions
        self.selectedVersionFileId = selectedVersionFileId
        self.selectedEditionId = selectedEditionId
        lastVersionFileId = detail.userData?.lastFileId
        lastFileInProgress = detail.userData?.hasResumePoint ?? false
        lastEditionKey = detail.userData?.lastEditionKey
        variants = detail.playbackVariants
        _showOptions = showOptions
    }

    /// Audiobook action-row button for a book stored as one file, `part`.
    /// `title` is the page's cleaned title and `author` the row subtitle.
    init(
        audiobook detail: ItemDetail,
        part: FileVersion,
        title: String,
        author: String?
    ) {
        contentId = detail.contentId
        kind = .audiobook(
            fileId: part.fileId,
            resumePosition: detail.userData?.positionSeconds,
            duration: detail.audiobook?.totalDurationSeconds.map(Double.init)
        )
        seriesId = nil
        displayTitle = title
        displaySubtitle = author
        seasonNumber = nil
        episodeNumber = nil
        episodeLabels = nil
        airDate = nil
        year = nil
        posterThumbhash = detail.posterThumbhash
        versions = [part]
        selectedVersionFileId = part.fileId
        selectedEditionId = nil
        lastVersionFileId = nil
        lastFileInProgress = false
        lastEditionKey = nil
        variants = nil
        _showOptions = .constant(false)
    }

    /// A book has nothing to choose: one file, saved as it is.
    private var offersOptions: Bool {
        if case .audiobook = kind { return false }
        return true
    }

    var body: some View {
        // One registry lookup per evaluation; the body re-runs on every
        // progress publish.
        let record = self.record
        content(record: record)
            .overlay(alignment: .top) { noticeCaption }
            .sensoryFeedback(.success, trigger: startFeedbackCount)
            .sensoryFeedback(.error, trigger: failFeedbackCount)
            .sheet(isPresented: $showOptions) {
                DownloadOptionsSheet(
                    title: displayTitle,
                    versions: versions,
                    selectedVersionFileId: selectedVersionFileId,
                    selectedEditionId: selectedEditionId,
                    lastVersionFileId: lastVersionFileId,
                    lastFileInProgress: lastFileInProgress,
                    lastEditionKey: lastEditionKey,
                    variants: variants,
                    onStart: startDownload
                )
            }
            .confirmationDialog(
                Text(cancelPrompt(for: record)),
                isPresented: $confirmingCancel,
                titleVisibility: .visible
            ) {
                Button(.downloadsActionDiscard, role: .destructive, action: delete)
                Button(.downloadsActionKeep, role: .cancel) {}
            }
            // Keep the large-file gate separate from the cancel menu. Two
            // confirmation dialogs on one control compete for the same SwiftUI
            // presentation host and can consume the tap without showing either.
            .alert(
                Text(.downloadsLargeTitle),
                isPresented: Binding(
                    get: { largeDownloadWarning != nil },
                    set: { if !$0 { largeDownloadWarning = nil } }
                )
            ) {
                Button(.downloadsLargeDownloadAnyway) { startWithDefaults(fileId: warnedFileId) }
                if offersOptions {
                    Button(.downloadsLargeChooseOptions) { showOptions = true }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: {
                if let largeDownloadWarning {
                    Text(.downloadsLargeMessage(largeDownloadWarning))
                } else {
                    Text(.downloadsLargeMessageDefault)
                }
            }
    }

    @ViewBuilder
    private func content(record: DownloadRecord?) -> some View {
        if isRegistrationPending, record == nil {
            circleLabel(icon: "arrow.down.circle", record: record, active: true, showSpinner: true)
                .accessibilityLabel(Text(.downloadsActionRegistering))
                .allowsHitTesting(false)
        } else {
            switch record?.localStatus {
            case .none:
                Button(action: handleDownloadTap) {
                    circleLabel(icon: "arrow.down.to.line", record: record, active: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.audiobookDetailDownload))
                .contextMenu {
                    if offersOptions {
                        Button { showOptions = true } label: {
                            Label(.downloadsActionOptions, systemImage: "slider.horizontal.3")
                        }
                    }
                }

            case .downloading:
                Menu {
                    Button(action: pause) {
                        Label(.downloadsActionPause, systemImage: "pause")
                    }
                    Button(role: .destructive) { confirmingCancel = true } label: {
                        Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
                    }
                } label: {
                    progressLabel(record: record, paused: false)
                }
                .accessibilityLabel(Text(.downloadsStatusDownloading))
                .accessibilityValue(progressAccessibilityValue(record))

            case .paused:
                Menu {
                    Button(action: resume) {
                        Label(.downloadsActionResume, systemImage: "play")
                    }
                    Button(role: .destructive) { confirmingCancel = true } label: {
                        Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
                    }
                } label: {
                    progressLabel(record: record, paused: true)
                }
                .accessibilityLabel(Text(.downloadsActionPausedLabel))
                .accessibilityValue(progressAccessibilityValue(record))

            case .registering, .preparing, .queued, .fetchingAssets:
                Menu {
                    Button(role: .destructive) { confirmingCancel = true } label: {
                        Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
                    }
                } label: {
                    circleLabel(icon: "arrow.down.circle", record: record, active: true, showSpinner: true)
                }
                .accessibilityLabel(Text(.downloadsActionPreparingLabel))

            case .completed:
                Menu {
                    Button(role: .destructive, action: delete) {
                        Label(.downloadsActionDelete, systemImage: "trash")
                    }
                } label: {
                    circleLabel(icon: "checkmark.circle.fill", record: record, active: true, tint: .green)
                }
                .accessibilityLabel(Text(.audiobookDetailDownloaded))

            case .revoked:
                Menu {
                    Button(role: .destructive, action: delete) {
                        Label(.downloadsActionDelete, systemImage: "trash")
                    }
                } label: {
                    circleLabel(icon: "checkmark.circle", record: record, active: true, tint: .yellow)
                }
                .accessibilityLabel(Text(.downloadsActionRevokedLabel))

            case .failed:
                Menu {
                    if offersOptions {
                        Button { showOptions = true } label: {
                            Label(.downloadsActionRetryWithOptions, systemImage: "arrow.clockwise")
                        }
                    } else if let id = record?.id {
                        Button { manager.retryDownload(id: id) } label: {
                            Label(.commonRetry, systemImage: "arrow.clockwise")
                        }
                    }
                    Button(role: .destructive, action: delete) {
                        Label(.downloadsActionRemove, systemImage: "trash")
                    }
                } label: {
                    circleLabel(icon: "exclamationmark.triangle", record: record, active: true, tint: .orange)
                }
                .accessibilityLabel(Text(.downloadsActionFailedLabel))
            }
        }
    }

    // MARK: - Actions

    /// One-tap entry: start immediately with defaults unless the size that
    /// would land on disk (the displayed version's size, or the max across
    /// candidates when that size is unknown) warrants confirming first.
    private func handleDownloadTap() {
        guard !isRegistrationPending, record == nil else { return }
        let fileId = displayedVersionFileId
        let estimate = DownloadSizeEstimate.estimate(versions: versions, fileId: fileId)
            ?? DownloadSizeEstimate.estimate(fileSizes: versions.compactMap(\.fileSize))
        let available = DownloadFilePaths.availableCapacity()
        if let warning = estimate?.warningMessage(availableBytes: available) {
            warnedFileId = fileId
            largeDownloadWarning = warning
            return
        }
        startWithDefaults(fileId: fileId)
    }

    /// The version the detail screen displays, with Auto resolved the same
    /// way the selector shows it, + the global Downloads quality preference,
    /// clamped to what the server currently offers.
    private func startWithDefaults(fileId: Int?) {
        startDownload(DownloadRequestOptions(
            fileId: fileId,
            quality: DownloadSettings.shared.resolvedFormat(
                allowedFormats: manager.capability?.qualityPresets ?? []
            )
        ))
    }

    /// One-tap gives no sheet dismissal to mark the moment, so pair a
    /// success haptic with a short-lived caption above the button.
    private func announceStart() {
        startFeedbackCount += 1
        showNotice(.downloadsActionStarted)
    }

    /// A registration that fails before a record exists (offline, 4xx)
    /// surfaces nowhere in Downloads, so the failure must be announced here
    /// or the tap silently evaporates.
    private func announceStartFailure() {
        failFeedbackCount += 1
        showNotice(.downloadsActionStartFailed)
    }

    private func showNotice(_ text: LocalizedStringResource) {
        withAnimation(.easeOut(duration: 0.2)) { startNotice = text }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeIn(duration: 0.3)) { startNotice = nil }
        }
    }

    private func startDownload(_ options: DownloadRequestOptions) {
        Task {
            do {
                switch kind {
                case let .audiobook(fileId, resumePosition, duration):
                    try await manager.downloadAudiobook(
                        contentId: contentId,
                        fileId: fileId,
                        displayTitle: displayTitle,
                        author: displaySubtitle,
                        posterThumbhash: posterThumbhash,
                        resumePosition: resumePosition,
                        bookDuration: duration
                    )
                case .episode:
                    try await manager.downloadEpisode(
                        seriesId: seriesId ?? contentId,
                        episodeId: contentId,
                        displayTitle: displayTitle,
                        displaySubtitle: displaySubtitle,
                        seasonNumber: seasonNumber,
                        episodeNumber: episodeNumber,
                        episodeLabels: episodeLabels,
                        airDate: airDate,
                        posterThumbhash: posterThumbhash,
                        fileId: options.fileId,
                        quality: options.quality
                    )
                case .movie:
                    try await manager.downloadMovie(
                        contentId: contentId,
                        displayTitle: displayTitle,
                        year: year,
                        posterThumbhash: posterThumbhash,
                        fileId: options.fileId,
                        quality: options.quality
                    )
                }
                // Only announce once registration reached the server — a
                // premature "started" over a failed create would be the
                // last the user ever hears of this download.
                announceStart()
            } catch DownloadError.registrationAlreadyInFlight {
                // The original request owns the manager-level Preparing state.
                // Do not announce a second success or replace it with an error.
            } catch {
                announceStartFailure()
            }
        }
    }

    /// Nil when the item has no version metadata; the server then picks
    /// the file.
    private var displayedVersionFileId: Int? {
        DownloadRequestOptions.fileId(
            versions: versions,
            selectedFileId: selectedVersionFileId,
            lastFileId: lastVersionFileId,
            lastFileInProgress: lastFileInProgress,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: selectedEditionId,
            lastEditionKey: lastEditionKey,
            variants: variants
        )
    }

    private func pause() {
        if let id = record?.id { manager.pauseDownload(id: id) }
    }

    private func resume() {
        if let id = record?.id { manager.resumeDownload(id: id) }
    }

    private func delete() {
        if let id = record?.id { manager.deleteDownload(id: id) }
    }

    /// States what a destructive cancel throws away; bytes are omitted when
    /// nothing has transferred yet.
    private func cancelPrompt(for record: DownloadRecord?) -> LocalizedStringResource {
        if let bytes = record?.bytesDownloaded, bytes > 0 {
            return .downloadsCancelPromptDiscard(DownloadFormatting.bytes(bytes))
        }
        return .downloadsCancelPrompt
    }

    private static func episodeSubtitle(
        seasonNumber: Int?,
        episodeNumber: Int?,
        fallback: String?
    ) -> String? {
        let season = seasonNumber.map { "S\($0)" }
        let episode = episodeNumber.map { "E\($0)" }
        let tag = [season, episode].compactMap { $0 }.joined(separator: " · ")
        return tag.isEmpty ? fallback : tag
    }

    // MARK: - Labels

    @ViewBuilder
    private var noticeCaption: some View {
        if let startNotice {
            Text(startNotice)
                .font(.siloCaption)
                .foregroundColor(.siloOnSurface)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .fixedSize()
                .offset(y: -36)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
        }
    }

    /// Filled, borderless circle over a caption, sized to match
    /// `PhoneLabeledAction` exactly so the row sits on one baseline.
    private func labeledGlyph<Glyph: View>(
        record: DownloadRecord?,
        active: Bool,
        @ViewBuilder glyph: () -> Glyph
    ) -> some View {
        VStack(spacing: 6) {
            glyph()
                .frame(width: 42, height: 42)
                .background(
                    Circle().fill(Color.white.opacity(active ? 0.18 : 0.10))
                )
            Text(captionText(for: record))
                .siloScaledFont(size: 10, weight: .medium, relativeTo: .caption2)
                .foregroundColor(captionTint(for: record?.localStatus))
                .phoneActionCaption()
        }
        .frame(maxWidth: .infinity, minHeight: 58)
        .contentShape(Rectangle())
    }

    /// A static "Download" caption under a green tick would misreport the
    /// state, so the caption tracks the record like the glyph does.
    private func captionText(for record: DownloadRecord?) -> LocalizedStringResource {
        if isRegistrationPending, record == nil { return .downloadsCaptionPreparing }
        switch record?.localStatus {
        case .none: return .audiobookDetailDownload
        case .downloading: return .downloadsStatusDownloading
        case .paused: return .downloadsStatusPaused
        case .registering, .preparing, .queued, .fetchingAssets: return .downloadsCaptionPreparing
        case .completed, .revoked: return .audiobookDetailDownloaded
        case .failed: return .downloadsStatusFailed
        }
    }

    private func captionTint(for status: LocalDownloadStatus?) -> Color {
        switch status {
        case .completed, .revoked: return .green.opacity(0.9)
        case .failed: return .orange.opacity(0.9)
        case .none: return Color.white.opacity(0.6)
        default: return Color.white.opacity(0.85)
        }
    }

    private func circleLabel(
        icon: String,
        record: DownloadRecord?,
        active: Bool,
        tint: Color = .white,
        showSpinner: Bool = false
    ) -> some View {
        labeledGlyph(record: record, active: active) {
            if showSpinner {
                ProgressView().controlSize(.small).tint(.white)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundColor(tint)
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
            }
        }
    }

    private func progressLabel(record: DownloadRecord?, paused: Bool) -> some View {
        let fraction = record?.progressFraction ?? 0
        return labeledGlyph(record: record, active: true) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.22), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.02, fraction))
                    .stroke(
                        Color.white.opacity(paused ? 0.55 : 1),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                progressCenter(fraction: fraction, paused: paused)
            }
            .frame(width: 21, height: 21)
        }
    }

    @ViewBuilder
    private func progressCenter(fraction: Double, paused: Bool) -> some View {
        if paused {
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(.white)
        } else {
            Text(verbatim: LocaleFormat.integer(progressPercent(fraction)))
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(.white)
        }
    }

    private func progressAccessibilityValue(_ record: DownloadRecord?) -> Text {
        Text(.downloadsActionProgressValue(LocaleFormat.integer(progressPercent(record?.progressFraction ?? 0))))
    }

    private func progressPercent(_ fraction: Double) -> Int {
        Int((min(max(fraction, 0), 1) * 100).rounded())
    }
}

#if os(iOS)
/// Shared state and action driver for Download buttons hosted inside an iOS
/// `Menu` / `ControlGroup` (where `.sheet`, `.alert`, and `.confirmationDialog`
/// cannot attach directly to the button). Attach `.downloadMenuHost(...)` to
/// the detail page so all sheets and confirmations present reliably.
@Observable
@MainActor
final class DownloadMenuController {
    enum DestructiveAction: Equatable {
        /// Cancelling an active transfer; never deletes a download that finished
        /// before confirmation completed.
        case cancelInProgress
        /// Deleting a completed or revoked offline copy.
        case deleteFinished
        /// Removing a failed download record.
        case removeFailed

        func allows(_ status: LocalDownloadStatus) -> Bool {
            switch self {
            case .cancelInProgress:
                return status.isActive
            case .deleteFinished:
                return status == .completed || status == .revoked
            case .removeFailed:
                return status == .failed
            }
        }
    }

    struct PendingDeletion: Equatable {
        let contentId: String
        let recordId: String
        let action: DestructiveAction
        let bytesDownloaded: Int64
    }

    var pendingDeletion: PendingDeletion?
    var largeDownloadWarning: String?
    var warnedFileId: Int?
    var isShowingStartFailureAlert = false
    var startFeedbackCount = 0
    var failFeedbackCount = 0

    @ObservationIgnored private let lookupRecord: (String) -> DownloadRecord?
    @ObservationIgnored private let isRegisteringCheck: (String) -> Bool
    @ObservationIgnored private let performDelete: (String) -> Void

    init(
        lookupRecord: ((String) -> DownloadRecord?)? = nil,
        isRegisteringCheck: ((String) -> Bool)? = nil,
        performDelete: ((String) -> Void)? = nil
    ) {
        self.lookupRecord = lookupRecord ?? { DownloadManager.shared.record(forContentId: $0) }
        self.isRegisteringCheck = isRegisteringCheck ?? { DownloadManager.shared.isRegistering(contentId: $0) }
        self.performDelete = performDelete ?? { DownloadManager.shared.deleteDownload(id: $0) }
    }

    struct Target {
        enum Kind {
            case movie(year: Int?)
            case audiobook(fileId: Int, author: String?, resumePosition: Double?, duration: Double?)
        }

        let contentId: String
        let kind: Kind
        let displayTitle: String
        let posterThumbhash: String?
        let versions: [FileVersion]
        let selectedVersionFileId: Int?
        let selectedEditionId: String?
        let lastVersionFileId: Int?
        let lastFileInProgress: Bool
        let lastEditionKey: String?
        let variants: [PlaybackVariant]?

        var offersOptions: Bool {
            if case .audiobook = kind { return false }
            return true
        }

        var displayedVersionFileId: Int? {
            DownloadRequestOptions.fileId(
                versions: versions,
                selectedFileId: selectedVersionFileId,
                lastFileId: lastVersionFileId,
                lastFileInProgress: lastFileInProgress,
                preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
                editionId: selectedEditionId,
                lastEditionKey: lastEditionKey,
                variants: variants
            )
        }

        static func movie(
            detail: ItemDetail,
            versions: [FileVersion],
            selectedVersionFileId: Int?,
            selectedEditionId: String?
        ) -> Target {
            Target(
                contentId: detail.contentId,
                kind: .movie(year: detail.year),
                displayTitle: detail.title,
                posterThumbhash: detail.posterThumbhash,
                versions: versions,
                selectedVersionFileId: selectedVersionFileId,
                selectedEditionId: selectedEditionId,
                lastVersionFileId: detail.userData?.lastFileId,
                lastFileInProgress: detail.userData?.hasResumePoint ?? false,
                lastEditionKey: detail.userData?.lastEditionKey,
                variants: detail.playbackVariants
            )
        }

        static func audiobook(
            detail: ItemDetail,
            part: FileVersion,
            title: String,
            author: String?
        ) -> Target {
            Target(
                contentId: detail.contentId,
                kind: .audiobook(
                    fileId: part.fileId,
                    author: author,
                    resumePosition: detail.userData?.positionSeconds,
                    duration: detail.audiobook?.totalDurationSeconds.map(Double.init)
                ),
                displayTitle: title,
                posterThumbhash: detail.posterThumbhash,
                versions: [part],
                selectedVersionFileId: part.fileId,
                selectedEditionId: nil,
                lastVersionFileId: nil,
                lastFileInProgress: false,
                lastEditionKey: nil,
                variants: nil
            )
        }
    }

    private var manager: DownloadManager { DownloadManager.shared }

    func record(for contentId: String) -> DownloadRecord? {
        lookupRecord(contentId)
    }

    func isRegistrationPending(for contentId: String) -> Bool {
        isRegisteringCheck(contentId)
    }

    func primaryControlLabel(for contentId: String) -> (title: LocalizedStringResource, systemImage: String) {
        let record = self.record(for: contentId)
        if isRegistrationPending(for: contentId), record == nil {
            return (.downloadsCaptionPreparing, "arrow.down.circle")
        }
        switch record?.localStatus {
        case .none:
            return (.audiobookDetailDownload, "arrow.down.to.line")
        case .downloading:
            return (.downloadsActionPause, "pause.circle.fill")
        case .paused:
            return (.downloadsActionResume, "play.circle.fill")
        case .registering, .preparing, .queued, .fetchingAssets:
            return (.downloadsCaptionPreparing, "arrow.down.circle")
        case .completed:
            return (.audiobookDetailDownloaded, "checkmark.circle.fill")
        case .revoked:
            return (.audiobookDetailDownloaded, "checkmark.circle")
        case .failed:
            return (.commonRetry, "arrow.clockwise")
        }
    }

    func handlePrimaryTap(target: Target, openOptions: () -> Void) {
        let record = self.record(for: target.contentId)
        if isRegistrationPending(for: target.contentId), record == nil { return }
        switch record?.localStatus {
        case .none:
            let fileId = target.displayedVersionFileId
            let estimate = DownloadSizeEstimate.estimate(versions: target.versions, fileId: fileId)
                ?? DownloadSizeEstimate.estimate(fileSizes: target.versions.compactMap(\.fileSize))
            let available = DownloadFilePaths.availableCapacity()
            if let warning = estimate?.warningMessage(availableBytes: available) {
                warnedFileId = fileId
                largeDownloadWarning = warning
                return
            }
            startWithDefaults(target: target, fileId: fileId)
        case .downloading:
            if let id = record?.id { manager.pauseDownload(id: id) }
        case .paused:
            if let id = record?.id { manager.resumeDownload(id: id) }
        case .registering, .preparing, .queued, .fetchingAssets:
            if let record {
                requestConfirmation(for: record, action: .cancelInProgress)
            }
        case .completed, .revoked:
            if let record {
                requestConfirmation(for: record, action: .deleteFinished)
            }
        case .failed:
            if target.offersOptions {
                openOptions()
            } else if let id = record?.id {
                manager.retryDownload(id: id)
            }
        }
    }

    func startWithDefaults(target: Target, fileId: Int?) {
        startDownload(
            target: target,
            options: DownloadRequestOptions(
                fileId: fileId,
                quality: DownloadSettings.shared.resolvedFormat(
                    allowedFormats: manager.capability?.qualityPresets ?? []
                )
            )
        )
    }

    func startDownload(target: Target, options: DownloadRequestOptions) {
        Task {
            do {
                switch target.kind {
                case let .audiobook(fileId, author, resumePosition, duration):
                    try await manager.downloadAudiobook(
                        contentId: target.contentId,
                        fileId: fileId,
                        displayTitle: target.displayTitle,
                        author: author,
                        posterThumbhash: target.posterThumbhash,
                        resumePosition: resumePosition,
                        bookDuration: duration
                    )
                case let .movie(year):
                    try await manager.downloadMovie(
                        contentId: target.contentId,
                        displayTitle: target.displayTitle,
                        year: year,
                        posterThumbhash: target.posterThumbhash,
                        fileId: options.fileId,
                        quality: options.quality
                    )
                }
                startFeedbackCount += 1
            } catch DownloadError.registrationAlreadyInFlight {
                // Original request owns preparing state.
            } catch {
                failFeedbackCount += 1
                isShowingStartFailureAlert = true
            }
        }
    }

    /// Captures the target record's identity and eligibility before opening a
    /// destructive confirmation dialog so a completed or replacement download
    /// cannot be deleted if state changes while confirmation is open.
    func requestConfirmation(for capturedRecord: DownloadRecord, action: DestructiveAction) {
        guard let current = record(for: capturedRecord.contentId),
              current.id == capturedRecord.id,
              action.allows(current.localStatus) else {
            return
        }
        pendingDeletion = PendingDeletion(
            contentId: current.contentId,
            recordId: current.id,
            action: action,
            bytesDownloaded: current.bytesDownloaded
        )
    }

    /// Confirms the pending deletion only if the current record still matches
    /// the captured identity and remains eligible for the requested action.
    @discardableResult
    func confirmPendingDeletion() -> Bool {
        guard let pending = pendingDeletion else { return false }
        pendingDeletion = nil
        return deleteIfEligible(
            contentId: pending.contentId,
            recordId: pending.recordId,
            action: pending.action
        )
    }

    /// Deletes the record only when the live registry still holds `recordId`
    /// for `contentId` in a status eligible for `action`.
    @discardableResult
    func deleteIfEligible(
        contentId: String,
        recordId: String,
        action: DestructiveAction
    ) -> Bool {
        guard let current = record(for: contentId),
              current.id == recordId,
              action.allows(current.localStatus) else {
            return false
        }
        performDelete(current.id)
        return true
    }

    var confirmationTitle: LocalizedStringResource {
        guard let pending = pendingDeletion else { return .downloadsCancelPrompt }
        switch pending.action {
        case .cancelInProgress:
            if pending.bytesDownloaded > 0 {
                return .downloadsCancelPromptDiscard(DownloadFormatting.bytes(pending.bytesDownloaded))
            }
            return .downloadsCancelPrompt
        case .deleteFinished:
            return .downloadsActionDelete
        case .removeFailed:
            return .downloadsActionRemove
        }
    }

    func confirmationDestructiveLabel(for pending: PendingDeletion) -> LocalizedStringResource {
        switch pending.action {
        case .cancelInProgress:
            return .downloadsActionDiscard
        case .deleteFinished:
            return .downloadsActionDelete
        case .removeFailed:
            return .downloadsActionRemove
        }
    }
}

extension View {
    /// Hosts `DownloadOptionsSheet`, cancel/delete confirmation, and the
    /// large-file warning alert for a `DownloadMenuController` driven from a
    /// toolbar `Menu` / `ControlGroup`.
    func downloadMenuHost(
        controller: DownloadMenuController,
        target: DownloadMenuController.Target?,
        showOptions: Binding<Bool>
    ) -> some View {
        modifier(DownloadMenuHostModifier(
            controller: controller,
            target: target,
            showOptions: showOptions
        ))
    }
}

private struct DownloadMenuHostModifier: ViewModifier {
    @Bindable var controller: DownloadMenuController
    let target: DownloadMenuController.Target?
    @Binding var showOptions: Bool

    @Environment(AppRouter.self) private var router: AppRouter?
    @State private var hasDeferredRefitForOptionsSheet = false

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(.success, trigger: controller.startFeedbackCount)
            .sensoryFeedback(.error, trigger: controller.failFeedbackCount)
            .onChange(of: showOptions) { _, presented in
                guard presented, let target, target.offersOptions else { return }
                deferRefitForOptionsSheet()
            }
            .onDisappear {
                releaseOptionsSheetRefitDeferral(refit: !showOptions)
            }
            .sheet(isPresented: $showOptions, onDismiss: {
                releaseOptionsSheetRefitDeferral(refit: true)
            }) {
                if let target, target.offersOptions {
                    DownloadOptionsSheet(
                        title: target.displayTitle,
                        versions: target.versions,
                        selectedVersionFileId: target.selectedVersionFileId,
                        selectedEditionId: target.selectedEditionId,
                        lastVersionFileId: target.lastVersionFileId,
                        lastFileInProgress: target.lastFileInProgress,
                        lastEditionKey: target.lastEditionKey,
                        variants: target.variants,
                        onStart: { controller.startDownload(target: target, options: $0) }
                    )
                }
            }
            .confirmationDialog(
                Text(controller.confirmationTitle),
                isPresented: Binding(
                    get: { controller.pendingDeletion != nil },
                    set: { if !$0 { controller.pendingDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = controller.pendingDeletion {
                    Button(controller.confirmationDestructiveLabel(for: pending), role: .destructive) {
                        controller.confirmPendingDeletion()
                    }
                }
                Button(.downloadsActionKeep, role: .cancel) {
                    controller.pendingDeletion = nil
                }
            }
            .alert(
                Text(.downloadsLargeTitle),
                isPresented: Binding(
                    get: { controller.largeDownloadWarning != nil },
                    set: { if !$0 { controller.largeDownloadWarning = nil } }
                )
            ) {
                if let target {
                    Button(.downloadsLargeDownloadAnyway) {
                        controller.startWithDefaults(target: target, fileId: controller.warnedFileId)
                    }
                    if target.offersOptions {
                        Button(.downloadsLargeChooseOptions) {
                            deferRefitForOptionsSheet()
                            showOptions = true
                        }
                    }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: {
                if let warning = controller.largeDownloadWarning {
                    Text(.downloadsLargeMessage(warning))
                } else {
                    Text(.downloadsLargeMessageDefault)
                }
            }
            .alert(
                Text(.downloadsActionStartFailed),
                isPresented: $controller.isShowingStartFailureAlert
            ) {
                Button(.shellNoticeOk, role: .cancel) {}
            }
    }

    private func deferRefitForOptionsSheet() {
        guard !hasDeferredRefitForOptionsSheet else { return }
        hasDeferredRefitForOptionsSheet = true
        router?.itemDetailDeferredRefitCount += 1
    }

    private func releaseOptionsSheetRefitDeferral(refit: Bool) {
        if hasDeferredRefitForOptionsSheet {
            hasDeferredRefitForOptionsSheet = false
            if let router {
                router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
            }
        }
        if refit {
            router?.refitItemDetail()
        }
    }
}
#endif
#endif
