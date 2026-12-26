#if !os(tvOS)
import SwiftUI

enum IssueFilter: String, CaseIterable {
    case all, open, resolved, dismissed

    var label: LocalizedStringResource {
        switch self {
        case .all: .webIssuesListFilterAll
        case .open: .webIssuesStatusOpen
        case .resolved: .webIssuesStatusResolved
        case .dismissed: .webIssuesStatusDismissed
        }
    }
}

struct IssuePage {
    private(set) var reports: [IssueReport] = []
    private(set) var cursor: String?
    private var seen = Set<String>()
    private var indices = [String: Int]()

    mutating func append(_ page: APIv2CatalogReadCollection<IssueReport>) {
        for report in page.items {
            if let index = indices[report.id] {
                reports[index] = report
            } else {
                indices[report.id] = reports.count
                reports.append(report)
            }
        }
        guard let next = page.page?.nextCursor, page.page?.hasMore == true,
              !next.isEmpty, seen.insert(next).inserted else {
            cursor = nil
            return
        }
        cursor = next
    }
}

private extension IssueReport {
    var stateLabel: LocalizedStringResource {
        IssueFilter(rawValue: status)?.label ?? .webIssuesActivityUpdated
    }

    func title(locale: Locale) -> String {
        guard let target = details?.target else { return AppLanguage.string(.webIssuesReceiptTitle, locale: locale) }
        let title = target.title ?? AppLanguage.string(.webIssuesTargetUntitled, locale: locale)
        guard let season = target.seasonNumber else { return title }
        let detail: String
        if target.kind == "episode", let number = target.episodeNumber {
            detail = IssueSubject.episodeLabel(season: season, episode: number, title: target.episodeTitle, locale: locale)
        } else {
            detail = EpisodeLabel.seasonName(season, locale: locale)
        }
        return AppLanguage.string(.webIssuesTargetTitleWithDetail(title, detail), locale: locale)
    }
}

private struct IssueHeading: View {
    let report: IssueReport
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(report.title(locale: locale)).font(.headline)
            Text(.webIssuesListRowDetailNoTarget(AppLanguage.string(report.category.label, locale: locale),
                                                 report.createdAt.formatted(date: .abbreviated, time: .omitted)))
                .foregroundStyle(.secondary)
            Text(report.stateLabel).font(.subheadline.weight(.medium))
        }
        .padding(.vertical, 4)
    }
}

struct IssueHistory: View {
    let session: IssueSession
    @State private var filter: IssueFilter = .all
    @State private var page = IssuePage()
    @State private var failed = false
    @State private var loading = true
    @State private var request = 0

    var body: some View {
        Group {
            if session.ready {
                reports
            } else if session.access == .failed {
                Button(.commonRetry) { Task { await session.checkAudience() } }
            } else {
                IssueLoading()
            }
        }
        .navigationTitle(.webIssuesPageTitle)
    }

    private var reports: some View {
        List {
            Picker(selection: $filter) {
                ForEach(IssueFilter.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: { Text(.webIssuesListFilterLabel) }

            ForEach(page.reports) { report in
                NavigationLink {
                    IssueDetail(session: session, id: report.id)
                } label: {
                    IssueHeading(report: report)
                }
            }
            if loading {
                IssueLoading()
            } else if failed {
                Text(.webIssuesListLoadFailed)
                Button(.commonRetry) { request += 1 }
            } else if page.cursor != nil {
                Button(.webIssuesListLoadMore) { request += 1 }
            } else if page.reports.isEmpty {
                if filter == .all {
                    Text(.webIssuesListEmptyTitle).font(.headline)
                    Text(.webIssuesListEmptyDetail)
                } else {
                    Text(.webIssuesListNoMatches)
                }
            }
        }
        .onChange(of: filter) { _, _ in reset() }
        .onDisappear { page = IssuePage() }
        .refreshable { reset() }
        .task(id: request) {
            let stamp = request
            let selected = filter
            loading = true
            failed = false
            do {
                let response = try await session.perform {
                    try await $0.issues(status: selected == .all ? nil : selected.rawValue, cursor: page.cursor, auth: $1)
                }
                guard stamp == request, selected == filter else { return }
                page.append(response)
            } catch {
                guard !Task.isCancelled, stamp == request else { return }
                failed = true
            }
            loading = false
        }
    }

    private func reset() {
        page = IssuePage()
        request += 1
    }
}

struct IssueDetail: View {
    let session: IssueSession
    let id: String
    var onWithdraw: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var report: IssueReport?
    @State private var comment = ""
    @State private var message: LocalizedStringResource?
    @State private var missing = false
    @State private var failed = false
    @State private var busy = false
    @State private var confirming = false
    @State private var refresh = 0

    var body: some View {
        List {
            if session.access == .checking {
                IssueLoading()
            } else if session.access == .failed {
                Button(.commonRetry) { Task { await session.checkAudience() } }
            } else if let report {
                IssueHeading(report: report)
                Section {
                    LabeledContent { Text(report.updatedAt.formatted()) } label: { Text(.webIssuesDetailUpdated) }
                    if let date = report.resolvedAt {
                        LabeledContent { Text(date.formatted()) } label: {
                            Text(report.status == "dismissed" ? .webIssuesDetailDismissedAt : .webIssuesDetailResolvedAt)
                        }
                    }
                }
                if let details = report.details {
                    facts(details)
                    if session.status.commentsSupported == true {
                        editor(shared: details.commentsSharedWithTracker == true)
                    }
                    if report.status == "open" {
                        Button(.webIssuesDetailFixedForMe) { act(.resolve) }
                        Text(.webIssuesDetailFixedForMeHint).font(.footnote)
                    } else if report.status == "resolved" || report.status == "dismissed" {
                        Button(.webIssuesDetailReopen) { act(.reopen) }
                    }
                } else {
                    Text(.webIssuesReceiptDetail)
                }
                Button(.webIssuesDetailWithdraw, role: .destructive) { confirming = true }
                    .confirmationDialog(.webIssuesDetailWithdrawConfirmTitle, isPresented: $confirming, titleVisibility: .visible) {
                        Button(.webIssuesDetailWithdraw, role: .destructive) { act(.withdraw) }
                        Button(.commonCancel, role: .cancel) {}
                    } message: { Text(.webIssuesDetailWithdrawHint) }
            } else if missing {
                Text(.webIssuesDetailNotFound)
                Button(.commonDone) { dismiss() }
            } else if failed {
                Text(.webIssuesDetailLoadFailed)
                Button(.commonRetry) { refresh += 1 }
            } else {
                IssueLoading()
            }
            if let message { Text(message) }
        }
        .disabled(busy)
        .navigationTitle(.webIssuesPageTitle)
        .refreshable { if !busy { refresh += 1 } }
        .onChange(of: session.access) { _, access in
            if access == .granted {
                if !busy { refresh += 1 }
            } else {
                report = nil
                confirming = false
            }
        }
        .task(id: refresh) { await load() }
    }

    @ViewBuilder private func facts(_ details: IssueReport.Details) -> some View {
        Section {
            if let version = details.version {
                LabeledContent { Text(version.label ?? AppLanguage.string(.webIssuesVersionUnnamed)) } label: { Text(.webIssuesDetailVersion) }
            } else if ["movie", "episode"].contains(details.target.kind) {
                LabeledContent { Text(.webIssuesVersionAll) } label: { Text(.webIssuesDetailVersion) }
            }
            if let ms = details.positionMs {
                LabeledContent { Text(LocaleFormat.clock(seconds: Int(ms / 1000))) } label: { Text(.webIssuesDetailPosition) }
            }
            if details.playbackAttached == true { Text(.webIssuesDetailPlaybackAttached) }
            if let text = details.description, !text.isEmpty {
                Text(.webIssuesDetailYourDescription).font(.headline)
                Text(text)
            }
            if let note = details.resolutionNote, !note.isEmpty {
                Text(.webIssuesDetailAdminNote).font(.headline)
                Text(note)
            }
        }
        if let activity = details.activity, !activity.isEmpty {
            Section {
                ForEach(activity) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.webIssuesActivityByline(event.byline(locale), event.createdAt.formatted()))
                            .foregroundStyle(.secondary)
                        if event.kind == "status" { Text(event.change) }
                        if let body = event.body, !body.isEmpty { Text(body) }
                    }
                }
            } header: { Text(.webIssuesDetailTimeline) }
        }
    }

    private func editor(shared: Bool) -> some View {
        let trimmed = IssueText.trim(comment)
        return Section {
            IssueEditor(label: .webIssuesDetailCommentLabel, text: $comment)
            Text(shared ? .webIssuesDetailCommentSharedWithTracker : .webIssuesDetailCommentPlaceholder)
                .font(.footnote)
            Button(.webIssuesDetailCommentSend) { act(.comment(trimmed, disclosed: shared)) }
                .disabled(trimmed.isEmpty || !IssueText.valid(trimmed))
        }
    }

    private func load() async {
        report = nil
        guard session.ready else { return }
        failed = false
        missing = false
        do {
            let updated = try await session.perform { try await $0.issue(id, auth: $1) }
            report = updated
            if updated.details == nil { comment = "" }
        } catch {
            if !Task.isCancelled {
                missing = error as? IssueFailure == .missing
                failed = !missing
            }
        }
    }

    private func act(_ action: IssueAction) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let response = try await session.perform { try await $0.updateIssue(id, action: action, auth: $1) }
                switch response {
                case .withdrawn: close()
                case .commented:
                    comment = ""
                    await load()
                case .report(let updated):
                    report = updated
                    if action == .resolve && updated.status == "open" { message = .webIssuesDetailFixedThanks }
                }
            } catch {
                if action == .withdraw && error as? IssueFailure == .missing {
                    close()
                    return
                }
                // Never replay a comment when the response could have been lost.
                message = action == .reopen && error as? IssueFailure == .conflict
                    ? .webIssuesDetailReopenConflict
                    : IssueFailure.message(error, fallback: .webIssuesDetailActionFailed)
                await load()
            }
        }
    }

    private func close() {
        if let onWithdraw { onWithdraw() } else { dismiss() }
    }
}

private extension IssueReport.Activity {
    func byline(_ locale: Locale) -> String {
        if author == "admin", let authorName, !authorName.isEmpty { return authorName }
        let label: LocalizedStringResource = switch author {
        case "admin": .webIssuesActivityAuthorAdmin
        case "you": .webIssuesActivityAuthorYou
        default: .webIssuesActivityAuthorSystem
        }
        return AppLanguage.string(label, locale: locale)
    }

    var change: LocalizedStringResource {
        switch statusTo {
        case "open": .webIssuesActivityReopened
        case "resolved": .webIssuesActivityResolved
        case "dismissed": .webIssuesActivityDismissed
        default: .webIssuesActivityUpdated
        }
    }
}

struct IssueLink: Equatable {
    let id: String?

    init?(path: String) {
        if path.isEmpty || path == "/" {
            id = nil
        } else {
            let segment = String(path.dropFirst())
            guard path.first == "/", IssueReport.validID(segment) else { return nil }
            id = segment
        }
    }

    var url: URL? {
        var components = URLComponents()
        components.scheme = SiloURLScheme.current
        components.host = "issues"
        components.path = id.map { "/" + $0 } ?? ""
        return components.url
    }
}

struct IssueDestination: View {
    let id: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let session = IssueStore.shared.session {
                if let id {
                    IssueDetail(session: session, id: id)
                } else {
                    IssueHistory(session: session)
                }
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
    }
}
#endif
