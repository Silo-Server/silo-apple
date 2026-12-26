#if !os(tvOS)
import SwiftUI

/// What a detail page downloads: a movie, an episode or a single-file book,
/// with the versions the page shows so Download saves the one on screen.
struct DownloadTarget {
    enum Kind {
        case movie(year: Int?)
        /// `subtitle` is stored with the record in English (D44); rows build
        /// the shown season and episode from the numbers. The labels and air
        /// date let the Downloads rows of a date-labeled series show the date.
        case episode(
            seriesId: String,
            subtitle: String?,
            seasonNumber: Int?,
            episodeNumber: Int?,
            episodeLabels: String?,
            airDate: String?
        )
        /// A single-file book, saved as it is: no quality or version choice.
        /// The server's resume point and book length seed offline resume.
        /// `bookId` is the book it is an edition of.
        case audiobook(bookId: String?, fileId: Int, author: String?, resumePosition: Double?, duration: Double?)
    }

    let contentId: String
    let kind: Kind
    let displayTitle: String
    let posterThumbhash: String?
    /// Full version metadata for the options sheet and the large-file guard.
    let versions: [FileVersion]
    let selectedVersionFileId: Int?
    let selectedEditionId: String?
    let lastVersionFileId: Int?
    let lastFileInProgress: Bool
    let lastEditionKey: String?
    let variants: [PlaybackVariant]?

    /// A movie or episode page, driven by the screen's `ItemDetail`.
    init(
        detail: ItemDetail,
        versions: [FileVersion],
        selectedVersionFileId: Int?,
        selectedEditionId: String?
    ) {
        contentId = detail.contentId
        if detail.type == "episode" {
            kind = .episode(
                seriesId: detail.seriesId ?? detail.contentId,
                subtitle: Self.episodeSubtitle(
                    seasonNumber: detail.seasonNumber,
                    episodeNumber: detail.episodeNumber,
                    fallback: detail.seriesTitle
                ),
                seasonNumber: detail.seasonNumber,
                episodeNumber: detail.episodeNumber,
                episodeLabels: detail.episodeLabels,
                airDate: detail.airDate
            )
        } else {
            kind = .movie(year: detail.year)
        }
        displayTitle = detail.title
        posterThumbhash = detail.posterThumbhash
        self.versions = versions
        self.selectedVersionFileId = selectedVersionFileId
        self.selectedEditionId = selectedEditionId
        lastVersionFileId = detail.userData?.lastFileId
        lastFileInProgress = detail.userData?.hasResumePoint ?? false
        lastEditionKey = detail.userData?.lastEditionKey
        variants = detail.playbackVariants
    }

    /// A book stored as one file, `part`. `title` is the page's cleaned
    /// title and `author` the row subtitle.
    init(audiobook detail: ItemDetail, part: FileVersion, title: String, author: String?) {
        contentId = detail.contentId
        kind = .audiobook(
            bookId: detail.workId,
            fileId: part.fileId,
            author: author,
            resumePosition: detail.userData?.positionSeconds,
            duration: detail.audiobook?.totalDurationSeconds.map(Double.init)
        )
        displayTitle = title
        posterThumbhash = detail.posterThumbhash
        versions = [part]
        selectedVersionFileId = part.fileId
        selectedEditionId = nil
        lastVersionFileId = nil
        lastFileInProgress = false
        lastEditionKey = nil
        variants = nil
    }

    /// A book has nothing to choose: one file, saved as it is.
    var offersOptions: Bool {
        if case .audiobook = kind { return false }
        return true
    }

    /// The version the detail screen displays, with Auto resolved the same
    /// way the selector shows it. Nil when the item has no version metadata;
    /// the server then picks the file.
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
}

/// A detail page's download actions and the prompts they raise. The page
/// owns one, attaches `downloadActionsHost` once, and every Download control
/// on it (the action row's button, the open Duo's More menu) drives it, so
/// the options sheet, the large-file warning and the cancel prompt have one
/// home whichever control asked for them.
@Observable
@MainActor
final class DownloadActions {
    /// A cancel waiting on its prompt, pinned to the record it was asked for.
    /// `contentId` is the page's lookup key, the episode's for an episode.
    struct PendingCancel: Equatable {
        let contentId: String
        let recordId: String
        let bytesDownloaded: Int64
    }

    /// A large download waiting on its prompt, pinned to the item and file
    /// whose size it names: the page can show another recording, and the
    /// connection can change Auto's file, before it is confirmed.
    struct LargeDownloadWarning {
        let target: DownloadTarget
        let fileId: Int?
        /// "This download is 6 GB."
        let message: String
    }

    var showsOptions = false
    /// Non-nil presents the pre-download confirmation.
    var largeDownloadWarning: LargeDownloadWarning?
    var pendingCancel: PendingCancel?
    /// The account may not download; non-nil shows why.
    var showsRestrictedReason = false
    /// Short-lived caption above the action row's button; non-nil shows it.
    private(set) var startNotice: LocalizedStringResource?
    private(set) var startFeedbackCount = 0
    private(set) var failFeedbackCount = 0
    /// The item of the last start that failed.
    private(set) var failedContentId: String?

    @ObservationIgnored private let lookupRecord: (String) -> DownloadRecord?
    @ObservationIgnored private let deleteRecord: (String) -> Void
    @ObservationIgnored private let saveBook: SaveBook

    /// `DownloadManager.downloadAudiobook`, in the order of its parameters.
    typealias SaveBook = (
        _ contentId: String, _ bookId: String?, _ fileId: Int, _ displayTitle: String?, _ author: String?,
        _ posterThumbhash: String?, _ resumePosition: Double?, _ bookDuration: Double?
    ) async throws -> Void

    /// The defaults go through `DownloadManager.shared`; tests pass their own.
    init(
        lookupRecord: ((String) -> DownloadRecord?)? = nil,
        deleteRecord: ((String) -> Void)? = nil,
        saveBook: SaveBook? = nil
    ) {
        self.lookupRecord = lookupRecord ?? { DownloadManager.shared.record(forContentId: $0) }
        self.deleteRecord = deleteRecord ?? { DownloadManager.shared.deleteDownload(id: $0) }
        self.saveBook = saveBook ?? {
            try await DownloadManager.shared.downloadAudiobook(
                contentId: $0, bookId: $1, fileId: $2, displayTitle: $3, author: $4,
                posterThumbhash: $5, resumePosition: $6, bookDuration: $7
            )
        }
    }

    private var manager: DownloadManager { DownloadManager.shared }

    func record(for target: DownloadTarget) -> DownloadRecord? {
        lookupRecord(target.contentId)
    }

    func isRegistering(_ target: DownloadTarget) -> Bool {
        manager.isRegistering(contentId: target.contentId)
    }

    /// One-tap entry: start immediately with defaults unless the size that
    /// would land on disk (the displayed version's size, or the max across
    /// candidates when that size is unknown) warrants confirming first.
    func download(_ target: DownloadTarget) {
        guard !isRegistering(target), record(for: target) == nil else { return }
        let fileId = target.displayedVersionFileId
        let estimate = DownloadSizeEstimate.estimate(versions: target.versions, fileId: fileId)
            ?? DownloadSizeEstimate.estimate(fileSizes: target.versions.compactMap(\.fileSize))
        if let message = estimate?.warningMessage(availableBytes: DownloadFilePaths.availableCapacity()) {
            largeDownloadWarning = LargeDownloadWarning(target: target, fileId: fileId, message: message)
            return
        }
        startWithDefaults(target, fileId: fileId)
    }

    /// Downloads what `warning` named, whatever the page shows by now.
    func confirmLargeDownload(_ warning: LargeDownloadWarning) {
        startWithDefaults(warning.target, fileId: warning.fileId)
    }

    /// Starts `fileId` at the global Downloads quality preference, clamped
    /// to what the server currently offers.
    func startWithDefaults(_ target: DownloadTarget, fileId: Int?) {
        start(target, options: DownloadRequestOptions(
            fileId: fileId,
            quality: DownloadSettings.shared.resolvedFormat(
                allowedFormats: manager.capability?.qualityPresets ?? []
            )
        ))
    }

    func start(_ target: DownloadTarget, options: DownloadRequestOptions) {
        Task {
            do {
                switch target.kind {
                case let .audiobook(bookId, fileId, author, resumePosition, duration):
                    try await saveBook(
                        target.contentId, bookId, fileId, target.displayTitle, author,
                        target.posterThumbhash, resumePosition, duration
                    )
                case let .episode(seriesId, subtitle, seasonNumber, episodeNumber, episodeLabels, airDate):
                    try await manager.downloadEpisode(
                        seriesId: seriesId,
                        episodeId: target.contentId,
                        displayTitle: target.displayTitle,
                        displaySubtitle: subtitle,
                        seasonNumber: seasonNumber,
                        episodeNumber: episodeNumber,
                        episodeLabels: episodeLabels,
                        airDate: airDate,
                        posterThumbhash: target.posterThumbhash,
                        fileId: options.fileId,
                        quality: options.quality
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
                // Only announce once registration reached the server — a
                // premature "started" over a failed create would be the
                // last the user ever hears of this download.
                startFeedbackCount += 1
                showNotice(.downloadsActionStarted)
            } catch DownloadError.registrationAlreadyInFlight {
                // The original request owns the manager-level Preparing state.
                // Do not announce a second success or replace it with an error.
            } catch {
                // A registration that fails before a record exists (offline,
                // 4xx) surfaces nowhere in Downloads, so it is announced here
                // or the tap silently evaporates.
                failedContentId = target.contentId
                failFeedbackCount += 1
                showNotice(.downloadsActionStartFailed)
            }
        }
    }

    func pause(_ record: DownloadRecord) {
        manager.pauseDownload(id: record.id)
    }

    func resume(_ record: DownloadRecord) {
        manager.resumeDownload(id: record.id)
    }

    func retry(_ record: DownloadRecord) {
        manager.retryDownload(id: record.id)
    }

    func delete(_ record: DownloadRecord) {
        deleteRecord(record.id)
    }

    func requestCancel(_ record: DownloadRecord, for target: DownloadTarget) {
        pendingCancel = PendingCancel(
            contentId: target.contentId,
            recordId: record.id,
            bytesDownloaded: record.bytesDownloaded
        )
    }

    /// Cancels the download the prompt was raised for, if it is still that
    /// record and still in progress: one that finished or was replaced while
    /// the prompt was up is kept.
    func confirmCancel() {
        guard let pending = pendingCancel else { return }
        pendingCancel = nil
        guard let current = lookupRecord(pending.contentId),
              current.id == pending.recordId,
              current.localStatus.isActive else { return }
        deleteRecord(current.id)
    }

    /// States what a cancel throws away; bytes are omitted when nothing has
    /// transferred yet.
    var cancelPrompt: LocalizedStringResource {
        if let bytes = pendingCancel?.bytesDownloaded, bytes > 0 {
            return .downloadsCancelPromptDiscard(DownloadFormatting.bytes(bytes))
        }
        return .downloadsCancelPrompt
    }

    private func showNotice(_ text: LocalizedStringResource) {
        withAnimation(.easeOut(duration: 0.2)) { startNotice = text }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeIn(duration: 0.3)) { startNotice = nil }
        }
    }
}

extension View {
    /// Presents what `actions` asks for: the options sheet for `target`, the
    /// large-file warning, the cancel prompt and the restricted-account
    /// reason. `alertsStartFailure` also raises an alert when a start fails,
    /// for pages whose Download control has no caption to say so. A failed
    /// start of what the page no longer shows always raises it.
    func downloadActionsHost(
        _ actions: DownloadActions,
        target: DownloadTarget?,
        alertsStartFailure: Bool = false
    ) -> some View {
        modifier(DownloadActionsHost(actions: actions, target: target, alertsStartFailure: alertsStartFailure))
    }
}

private struct DownloadActionsHost: ViewModifier {
    @Bindable var actions: DownloadActions
    let target: DownloadTarget?
    let alertsStartFailure: Bool

    @State private var showsStartFailure = false
    #if os(iOS)
    @Environment(AppRouter.self) private var router: AppRouter?
    /// The options sheet holds back the item detail's refit while it is up,
    /// like the page's other sheets.
    @State private var defersRefit = false
    #endif

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(.success, trigger: actions.startFeedbackCount)
            .sensoryFeedback(.error, trigger: actions.failFeedbackCount)
            .onChange(of: actions.failFeedbackCount) { _, _ in
                if alertsStartFailure || actions.failedContentId != target?.contentId { showsStartFailure = true }
            }
            #if os(iOS)
            .onChange(of: actions.showsOptions) { _, shows in
                if shows { deferRefit() }
            }
            .onDisappear { releaseRefit(refit: false) }
            #endif
            .sheet(isPresented: $actions.showsOptions, onDismiss: {
                #if os(iOS)
                releaseRefit(refit: true)
                #endif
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
                        onStart: { actions.start(target, options: $0) }
                    )
                }
            }
            .confirmationDialog(
                Text(actions.cancelPrompt),
                isPresented: Binding(
                    get: { actions.pendingCancel != nil },
                    set: { if !$0 { actions.pendingCancel = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(.downloadsActionDiscard, role: .destructive) { actions.confirmCancel() }
                Button(.downloadsActionKeep, role: .cancel) { actions.pendingCancel = nil }
            }
            // Keep the large-file gate separate from the cancel prompt. Two
            // confirmation dialogs on one view compete for the same SwiftUI
            // presentation host and can consume the tap without showing either.
            .alert(
                Text(.downloadsLargeTitle),
                isPresented: Binding(
                    get: { actions.largeDownloadWarning != nil },
                    set: { if !$0 { actions.largeDownloadWarning = nil } }
                ),
                presenting: actions.largeDownloadWarning
            ) { warning in
                Button(.downloadsLargeDownloadAnyway) { actions.confirmLargeDownload(warning) }
                if warning.target.offersOptions {
                    Button(.downloadsLargeChooseOptions) { actions.showsOptions = true }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { warning in
                Text(.downloadsLargeMessage(warning.message))
            }
            .alert(Text(.downloadsActionStartFailed), isPresented: $showsStartFailure) {
                Button(.shellNoticeOk, role: .cancel) {}
            }
            .downloadRestrictedReason(isPresented: $actions.showsRestrictedReason)
    }

    #if os(iOS)
    private func deferRefit() {
        guard !defersRefit, let router else { return }
        defersRefit = true
        router.itemDetailDeferredRefitCount += 1
    }

    private func releaseRefit(refit: Bool) {
        guard defersRefit, let router else { return }
        defersRefit = false
        router.itemDetailDeferredRefitCount = max(0, router.itemDetailDeferredRefitCount - 1)
        if refit { router.refitItemDetail() }
    }
    #endif
}

/// What a download's state offers, as menu items: Download before there is
/// one, then Pause or Resume and Cancel while it runs, Delete once it is
/// saved, Retry and Remove after it fails. The action row's Download control
/// shows them in its menu and the open Duo's More menu lists them.
struct DownloadMenuItems: View {
    let actions: DownloadActions
    let target: DownloadTarget

    var body: some View {
        let record = actions.record(for: target)
        if actions.isRegistering(target), record == nil {
            Button {} label: {
                Label(.downloadsCaptionPreparing, systemImage: "arrow.down.circle")
            }
            .disabled(true)
        } else if let record {
            switch record.localStatus {
            case .downloading:
                Button { actions.pause(record) } label: {
                    Label(.downloadsActionPause, systemImage: "pause")
                }
                cancelButton(record)
            case .paused:
                Button { actions.resume(record) } label: {
                    Label(.downloadsActionResume, systemImage: "play")
                }
                cancelButton(record)
            case .registering, .preparing, .queued, .fetchingAssets:
                cancelButton(record)
            case .completed, .revoked:
                Button(role: .destructive) { actions.delete(record) } label: {
                    Label(.downloadsActionDelete, systemImage: "trash")
                }
            case .failed:
                if target.offersOptions {
                    Button { actions.showsOptions = true } label: {
                        Label(.downloadsActionRetryWithOptions, systemImage: "arrow.clockwise")
                    }
                } else {
                    Button { actions.retry(record) } label: {
                        Label(.commonRetry, systemImage: "arrow.clockwise")
                    }
                }
                Button(role: .destructive) { actions.delete(record) } label: {
                    Label(.downloadsActionRemove, systemImage: "trash")
                }
            }
        } else {
            Button { actions.download(target) } label: {
                Label(.audiobookDetailDownload, systemImage: "arrow.down.to.line")
            }
        }
    }

    private func cancelButton(_ record: DownloadRecord) -> some View {
        Button(role: .destructive) { actions.requestCancel(record, for: target) } label: {
            Label(.audiobookDetailCancelDownload, systemImage: "xmark.circle")
        }
    }
}

/// Download control for the movie, episode and audiobook detail action
/// rows. Reads the live record straight from `DownloadManager.shared` (an
/// `@Observable` singleton), so it reflects download progress without the
/// detail view model having to thread any state through. Its actions and
/// prompts run through the page's `DownloadActions`.
///
/// Draws a bare glyph over a state-derived caption, sized like the
/// neighboring Favorite / Watchlist / Mark Seen actions.
struct DownloadActionButton: View {
    let actions: DownloadActions
    let target: DownloadTarget

    var body: some View {
        // One registry lookup per evaluation; the body re-runs on every
        // progress publish.
        let record = actions.record(for: target)
        content(record: record)
            .overlay(alignment: .top) { noticeCaption }
    }

    @ViewBuilder
    private func content(record: DownloadRecord?) -> some View {
        if actions.isRegistering(target), record == nil {
            circleLabel(icon: "arrow.down.circle", record: record, active: true, showSpinner: true)
                .accessibilityLabel(Text(.downloadsActionRegistering))
                .allowsHitTesting(false)
        } else if let record {
            Menu {
                DownloadMenuItems(actions: actions, target: target)
            } label: {
                label(for: record)
            }
            .accessibilityLabel(Text(accessibilityLabel(for: record.localStatus)))
            .accessibilityValue(
                record.localStatus == .downloading || record.localStatus == .paused
                    ? progressAccessibilityValue(record)
                    : Text(verbatim: "")
            )
        } else {
            Button { actions.download(target) } label: {
                circleLabel(icon: "arrow.down.to.line", record: nil, active: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.audiobookDetailDownload))
            .contextMenu {
                if target.offersOptions {
                    Button { actions.showsOptions = true } label: {
                        Label(.downloadsActionOptions, systemImage: "slider.horizontal.3")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func label(for record: DownloadRecord) -> some View {
        switch record.localStatus {
        case .downloading:
            progressLabel(record: record, paused: false)
        case .paused:
            progressLabel(record: record, paused: true)
        case .registering, .preparing, .queued, .fetchingAssets:
            circleLabel(icon: "arrow.down.circle", record: record, active: true, showSpinner: true)
        case .completed:
            circleLabel(icon: "checkmark.circle.fill", record: record, active: true, tint: .green)
        case .revoked:
            circleLabel(icon: "checkmark.circle", record: record, active: true, tint: .yellow)
        case .failed:
            circleLabel(icon: "exclamationmark.triangle", record: record, active: true, tint: .orange)
        }
    }

    private func accessibilityLabel(for status: LocalDownloadStatus) -> LocalizedStringResource {
        switch status {
        case .downloading: return .downloadsStatusDownloading
        case .paused: return .downloadsActionPausedLabel
        case .registering, .preparing, .queued, .fetchingAssets: return .downloadsActionPreparingLabel
        case .completed: return .audiobookDetailDownloaded
        case .revoked: return .downloadsActionRevokedLabel
        case .failed: return .downloadsActionFailedLabel
        }
    }

    // MARK: - Labels

    @ViewBuilder
    private var noticeCaption: some View {
        if let startNotice = actions.startNotice {
            Text(startNotice)
                .font(.siloCaption)
                .foregroundStyle(Color.siloOnSurface)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .siloGlass(in: Capsule())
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
        if actions.isRegistering(target), record == nil { return .downloadsCaptionPreparing }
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
#endif
