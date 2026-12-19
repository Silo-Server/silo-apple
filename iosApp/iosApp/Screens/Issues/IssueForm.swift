import SwiftUI

extension IssueCategory {
    var label: LocalizedStringResource {
        switch self {
        case .video: .webIssuesCategoryVideo
        case .audio: .webIssuesCategoryAudio
        case .subtitles: .webIssuesCategorySubtitles
        case .metadata: .webIssuesCategoryMetadata
        case .version: .webIssuesCategoryVersion
        case .other: .webIssuesCategoryOtherProblem
        }
    }
}

extension View {
    func issueForm(_ draft: Binding<IssueDraft?>, onDismiss: @escaping () -> Void = {}) -> some View {
        sheet(item: draft, onDismiss: onDismiss) { draft in
            IssueForm(draft: draft)
                #if os(macOS)
                .frame(minWidth: 460, idealWidth: 530, minHeight: 520, idealHeight: 620)
                #endif
        }
    }
}

struct IssueLoading: View {
    var body: some View {
        ProgressView()
            #if os(tvOS)
            .focusable()
            #endif
    }
}

struct IssueEditor: View {
    let label: LocalizedStringResource
    @Binding var text: String

    var body: some View {
        #if os(tvOS)
        TextField(label, text: $text)
        #else
        TextField(label, text: $text, axis: .vertical)
            .lineLimit(3...8)
        #endif
        if IssueText.trim(text).unicodeScalars.count > IssueText.limit {
            Text(.webIssuesReportNoteTooLong(IssueText.limit)).foregroundStyle(.red)
        } else if text.utf8.contains(0) {
            Text(.errorValidationFailed).foregroundStyle(.red)
        }
    }
}

private struct IssueForm: View {
    @Bindable var draft: IssueDraft
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            List {
                if draft.sent != nil {
                    Section {
                        Label(.webIssuesReportSentTitle, systemImage: "checkmark.circle.fill")
                        #if !os(tvOS)
                        if draft.session.ready, let id = draft.sent, IssueReport.validID(id) {
                            NavigationLink {
                                IssueDetail(session: draft.session, id: id, onWithdraw: { dismiss() })
                            } label: {
                                Text(.webIssuesReportSentView)
                            }
                        }
                        #endif
                    }
                } else if draft.checking || draft.session.access == .checking {
                    IssueLoading()
                } else if draft.ready {
                    fields
                    #if os(macOS)
                    historyLink
                    #endif
                } else {
                    Text(.webIssuesDetailLoadFailed)
                    Button(.commonRetry) { attempt += 1 }
                }
                if draft.sending {
                    IssueLoading()
                } else {
                    Button(draft.sent == nil ? .commonCancel : .commonDone) { dismiss() }
                }
            }
            .navigationTitle(.webIssuesReportTitle)
            .siloNavigationTitleDisplayMode(.inline)
            #if os(iOS)
            .toolbar {
                if draft.ready && draft.sent == nil {
                    ToolbarItem(placement: .primaryAction) {
                        historyLink
                    }
                }
            }
            #endif
        }
        .interactiveDismissDisabled(draft.sending)
        .onChange(of: draft.session.active, initial: true) { _, active in
            if !active { dismiss() }
        }
        .task(id: attempt) { await draft.refresh() }
    }

    #if !os(tvOS)
    private var historyLink: some View {
        NavigationLink {
            IssueHistory(session: draft.session)
        } label: {
            Text(.webIssuesDetailBack)
        }
        .disabled(draft.sending)
    }
    #endif

    @ViewBuilder private var fields: some View {
        Section {
            ForEach(draft.session.status.choices, id: \.self) { choice in
                Button { draft.category = choice } label: {
                    HStack {
                        Text(choice.label)
                        Spacer()
                        if choice == draft.selected { Image(systemName: "checkmark") }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(choice == draft.selected ? .isSelected : [])
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                Text(subject).font(.headline)
                Text(.webIssuesReportCategoryLabel)
            }
        }
        .disabled(draft.sending)
        Section {
            if !draft.subject.versions.isEmpty {
                Picker(selection: $draft.fileId) {
                    Text(.webIssuesVersionAll).tag(String?.none)
                    ForEach(draft.subject.versions) { version in
                        Text(version.label).tag(Optional(version.id))
                    }
                } label: { Text(.webIssuesReportVersionLabel) }
            }
            IssueEditor(label: draft.selected == .other ? .webIssuesReportNoteLabelRequired : .webIssuesReportNoteLabel,
                        text: $draft.note)
            if draft.selected == .other && IssueText.trim(draft.note).isEmpty {
                Text(.webIssuesReportNoteRequiredHint).font(.footnote)
            }
        }
        .disabled(draft.sending)
        Section {
            Text(draft.subject.playback == nil ? .webIssuesReportTitleIncluded : .webIssuesReportPlaybackIncluded)
            if let shared = draft.session.status.shares(draft.selected) {
                Text(shared ? .webIssuesReportDescriptionTracker : .webIssuesReportDescription)
            }
            if let failure = draft.failure { Text(failure).foregroundStyle(.red) }
            Button(draft.sending ? .webIssuesReportSending : .webIssuesReportSend) {
                Task { await draft.send() }
            }
            .disabled(!draft.canSend)
        }
    }

    private var subject: String {
        let title = draft.subject.title
        guard let playback = draft.subject.playback else { return title }
        let time = LocaleFormat.clock(seconds: Int(playback.positionMs / 1000), locale: locale)
        return AppLanguage.string(.webIssuesReportSubjectAtPosition(title, time), locale: locale)
    }
}

#if os(tvOS)
extension IssueDraft {
    static func selected(_ item: TVActionPopoverItem, from subjects: @autoclosure () -> [IssueSubject]) -> IssueDraft? {
        guard item.id.hasPrefix("issue."), let session = IssueStore.shared.available,
              let subject = subjects().first(where: { $0.id == item.id }) else { return nil }
        return IssueDraft(subject, session: session)
    }
}

extension IssueSubject {
    @MainActor static func menuItem(_ subjects: [Self], locale: Locale) -> TVActionPopoverItem? {
        guard IssueStore.shared.available != nil, let first = subjects.first else { return nil }
        let multiple = subjects.count > 1
        let title = AppLanguage.string(.webIssuesReportTitle, locale: locale)
        return TVActionPopoverItem(id: multiple ? "issues" : first.id, title: title, systemImage: "exclamationmark.bubble",
            children: multiple ? subjects.map { TVActionPopoverItem(id: $0.id, title: $0.title) } : nil)
    }
}
#else
struct IssueMenu: View {
    let subjects: [IssueSubject]
    @Binding var draft: IssueDraft?

    var body: some View {
        if let session = IssueStore.shared.available, let first = subjects.first {
            if subjects.count == 1 {
                Button { draft = IssueDraft(first, session: session) } label: { label }
            } else {
                Menu {
                    ForEach(subjects) { subject in
                        Button(subject.title) { draft = IssueDraft(subject, session: session) }
                    }
                } label: { label }
            }
        }
    }

    private var label: some View {
        Label(.webIssuesReportTitle, systemImage: "exclamationmark.bubble")
    }
}
#endif

struct PlaybackIssueButton: View {
    let viewModel: PlayerViewModel
    @State private var draft: IssueDraft?
    @State private var resume: (() -> Void)?
    @State private var opening: Task<Void, Never>?

    var body: some View {
        Group {
            if let session = IssueStore.shared.session, viewModel.canReportPlayback {
                Button {
                    guard opening == nil, let subject = viewModel.playbackIssue() else { return }
                    opening = Task {
                        defer { opening = nil }
                        guard await viewModel.ownsIssue(subject, session: session) else { return }
                        resume = viewModel.pauseForIssue(session: session)
                        draft = IssueDraft(subject, session: session)
                    }
                } label: {
                    Label(.webIssuesReportTitle, systemImage: "exclamationmark.bubble")
                }
                .disabled(opening != nil || !session.ready)
                .onDisappear { opening?.cancel() }
            }
        }
        .issueForm($draft) {
            resume?()
            resume = nil
        }
    }
}
