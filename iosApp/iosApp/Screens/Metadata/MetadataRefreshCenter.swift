#if os(iOS)
import SwiftUI

/// Follow accepted work for the life of the session, including after the sheet closes.
@MainActor
@Observable
final class MetadataRefreshCenter {
    struct Notice: Identifiable {
        let id = UUID()
        let text: String
        var running = false
        var failed = false
    }

    private var active: [UUID: Notice] = [:]
    private var transient: Notice?
    var notice: Notice? { transient ?? active.values.first }
    private(set) var translations: [String: APIv2MetadataTranslationJob] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var dismiss: Task<Void, Never>?
    private let client = SiloAPI.shared.apiV2Client

    func reset() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        translations.removeAll()
        active.removeAll()
        dismiss?.cancel()
        transient = nil
    }

    func show(_ text: String, failed: Bool = false) {
        dismiss?.cancel()
        transient = Notice(text: text, failed: failed)
        dismiss = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { transient = nil }
        }
    }

    func refresh(_ target: MetadataCurationTarget, mode: MetadataRefreshMode, access: MetadataAccess) {
        guard access.isCurrent && access.canCurate else { return }
        run(target, access: access, message: .curationRefreshing(target.displayTitle)) {
            var job = try await self.client.refreshAdminItemMetadata(id: target.contentId, mode: mode,
                                                                     libraryId: target.libraryId, auth: access.auth)
            let id = job.id
            while !job.isTerminal {
                job = try await self.poll(after: job.retryAfter ?? 5, access: access) {
                    try await self.client.adminJob(id: id, auth: access.auth)
                }
            }
            guard access.isCurrent, !Task.isCancelled else { return }
            if job.isSuccess {
                let updated = job.itemResult?.detailContentId ?? job.itemResult?.refreshContentId
                MetadataCurationCache.invalidate(target, replacedBy: updated)
                self.show(AppLanguage.string(.curationRefreshed(target.displayTitle)))
            } else {
                self.show(job.failure?.displayMessage ?? AppLanguage.string(.curationRefreshFailed), failed: true)
            }
        }
    }

    func track(_ job: APIv2MetadataTranslationJob, target: MetadataCurationTarget, access: MetadataAccess) {
        guard access.isCurrent, job.contentId == target.contentId, !job.id.isEmpty else { return }
        translations[target.contentId] = job
        run(target, access: access, message: .curationTranslating(target.displayTitle)) {
            defer {
                if access.isCurrent, self.translations[target.contentId]?.id == job.id {
                    self.translations[target.contentId] = nil
                }
            }
            var current = job
            while current.isActive {
                let jobs = try await self.poll(after: 3, access: access) {
                    try await self.client.adminMetadataTranslationJobs(id: target.contentId, auth: access.auth)
                }
                guard access.isCurrent, !Task.isCancelled else { return }
                guard let match = Self.match(job, in: jobs) else {
                    MetadataCurationCache.invalidate(target)
                    self.show(AppLanguage.string(.curationEndTranslation), failed: true)
                    return
                }
                current = match
                if self.translations[target.contentId]?.id == job.id { self.translations[target.contentId] = match }
            }
            guard access.isCurrent, !Task.isCancelled else { return }
            MetadataCurationCache.invalidate(target, translationCompleted: current.status == "completed")
            if current.status == "completed" {
                self.show(AppLanguage.string(.curationTranslated(target.displayTitle)))
            } else {
                self.show(current.errorMessage ?? AppLanguage.string(.curationTranslationFailed), failed: true)
            }
        }
    }

    static func match(_ job: APIv2MetadataTranslationJob, in jobs: [APIv2MetadataTranslationJob]) -> APIv2MetadataTranslationJob? {
        jobs.first { $0.id == job.id && $0.contentId == job.contentId }
    }

    private func run(_ target: MetadataCurationTarget, access: MetadataAccess, message: LocalizedStringResource,
                     operation: @escaping @MainActor () async throws -> Void) {
        let key = UUID()
        active[key] = Notice(text: AppLanguage.string(message), running: true)
        tasks[key] = Task {
            let reminder = Task {
                try await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled, active[key] != nil, access.isCurrent else { return }
                active[key] = nil
                show(AppLanguage.string(.curationStillRunning(target.displayTitle)))
            }
            defer {
                reminder.cancel()
                tasks[key] = nil
                active[key] = nil
            }
            guard !Task.isCancelled, access.isCurrent else { return }
            do {
                try await operation()
            } catch {
                guard !Task.isCancelled, access.isCurrent else { return }
                if case APIv2Error.problem(let problem) = error,
                   let field = problem.errors?.first(where: { $0.location == "body.mode" }) {
                    show(AppLanguage.string(field.code == "reordered_series" ? .curationResetSeries : .curationResetUnsupported), failed: true)
                } else {
                    show(ErrorState(error).message, failed: true)
                }
            }
        }
    }

    /// Only retry reads. Sleeping tasks resume after suspension and recheck their owner.
    private func poll<T>(after interval: TimeInterval, access: MetadataAccess,
                         read: () async throws -> T) async throws -> T {
        var delay = max(1, interval)
        while true {
            try await Task.sleep(for: .seconds(delay))
            guard await client.isCurrentOwner(access.auth), !Task.isCancelled else { throw CancellationError() }
            do { return try await read() }
            catch {
                guard !Task.isCancelled, await client.isCurrentOwner(access.auth) else { throw CancellationError() }
                let state = ErrorState(error)
                if !(error is DecodingError), !(error is CancellationError), state.isTransient {
                    delay = max(interval, min(60, delay * 2))
                    continue
                }
                // A rejected status read says nothing about the accepted write.
                // Keep its ID and retry the read on the next foreground transition.
                show(state.message, failed: true)
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    break
                }
                try Task.checkCancellation()
                delay = max(1, interval)
            }
        }
    }
}

struct MetadataNoticeView: View {
    let notice: MetadataRefreshCenter.Notice

    var body: some View {
        HStack {
            if notice.running {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: notice.failed ? "exclamationmark.triangle" : "checkmark.circle")
            }
            Text(notice.text).font(.subheadline)
        }
        .statusPillChrome()
        .accessibilityElement(children: .combine)
        .padding()
        .allowsHitTesting(false)
        .task(id: notice.id) { AccessibilityNotification.Announcement(notice.text).post() }
    }
}
#endif
