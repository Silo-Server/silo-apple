import SwiftUI

extension ItemDetail {
    @MainActor var requestOptionsRoute: Route? {
        guard RequestsFeatureStore.shared.selectionsSupported,
              type == "movie" || type == "series", let tmdbId, let id = Int(tmdbId), id > 0 else { return nil }
        return .requestDetail(mediaType: type == "movie" ? .movie : .series, tmdbId: id)
    }
}

/// A single form owns the version, seasons and settings. Changing scope
/// drops all picks before fetching the matching offer.
struct RequestOptionsView: View {
    let model: RequestDetailViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var draft: RequestPlanDraft?
    @State private var editing: String?
    @State private var loading = false
    @State private var failure: String?
    /// The offer and request the draft was built from.
    @State private var installed: RequestEditorKey.Source?

    static var title: LocalizedStringResource {
        .requestsPlanTitle
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text(model.detail?.title ?? "").font(.title2.bold()).lineLimit(2)
                Spacer()
                Button(.commonDone) { if !model.isSubmitting { dismiss() } }
                    .modifier(SubmissionLock(isSubmitting: model.isSubmitting))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: formSpacing) {
                    if model.staleOptions {
                        Text(.errorPreconditionFailed).foregroundStyle(.orange)
                        if let message = model.unconfirmedSubmissionMessage {
                            Text(message).foregroundStyle(.orange)
                        }
                    } else {
                        if draft?.choicesChanged == true {
                            Text(.errorPreconditionFailed).foregroundStyle(.orange)
                        }
                        if let message = model.actionErrorMessage {
                            Text(message).foregroundStyle(.orange)
                        }
                    }
                    if editing == nil { existingRequests }
                    if let draft {
                        if editing != nil || model.canRequestFromOptions {
                            editor(draft)
                        }
                    }
                    if loading || (draft == nil && failure == nil && model.usesOffers && model.primaryAction == .request) {
                        ProgressView()
                    }
                    if let failure {
                        Text(failure).foregroundStyle(.secondary)
                        Button(.commonRetry) { edit { Task { await model.load() } } }
                    }
                    // Outside the editor, so a failed read still has a way back.
                    if editing != nil {
                        Button(.commonBack) { edit { editing = nil } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .modifier(SubmissionLock(isSubmitting: model.isSubmitting))
            }
        }
        .padding()
        #if os(iOS)
        .tint(.siloOnSurface)
        #elseif os(macOS)
        .frame(minWidth: 450, minHeight: 480)
        #elseif os(tvOS)
        .frame(width: 1120, height: 860)
        .font(.system(size: 28, weight: .medium))
        .buttonStyle(TVPillButtonStyle(kind: .secondary, focusTreatment: .compact, stabilizesFocusMotion: true))
        #endif
        .interactiveDismissDisabled(model.isSubmitting)
        .task(id: RequestEditorKey(
            source: .init(revision: model.offerRevision, editing: editing), isSubmitting: model.isSubmitting)) {
            // A new offer waits until the draft being sent has its answer.
            let source = RequestEditorKey.Source(revision: model.offerRevision, editing: editing)
            guard !model.isSubmitting, installed != source else { return }
            let isRefresh = installed?.editing == editing && installed != nil
            if let editing {
                if !isRefresh {
                    installed = nil
                    draft = nil
                }
                await load(scope: [], editing: editing)
                if Task.isCancelled { return }
            } else {
                reset(keeping: isRefresh ? draft : nil)
            }
            installed = source
        }
        .task(id: SeasonOfferKey(seasons: draft?.seasons, revision: installed?.revision)) {
            guard let scope = draft?.seasons, !scope.isEmpty else { return }
            await load(scope: scope, editing: nil)
        }
    }

    private var formSpacing: CGFloat {
        #if os(tvOS)
        10
        #else
        18
        #endif
    }

    private struct RequestEditorKey: Equatable {
        struct Source: Equatable {
            let revision: Int
            let editing: String?
        }
        let source: Source
        let isSubmitting: Bool
    }

    /// Named seasons need their own offer, again after the title's changed.
    private struct SeasonOfferKey: Equatable {
        let seasons: [Int]?
        let revision: Int?
    }

    /// tvOS keeps the controls enabled while a request is sent, so the draft
    /// itself refuses changes.
    private func edit(_ change: () -> Void) {
        if !model.isSubmitting { change() }
    }

    /// `previous` holds choices made against an offer this one replaces.
    private func reset(keeping previous: RequestPlanDraft?) {
        failure = model.offerFailed ? AppLanguage.string(.requestsErrorNetwork) : nil
        loading = false
        draft = model.initialDraft.map { carrying(previous, onto: $0) }
    }

    private func carrying(_ previous: RequestPlanDraft?, onto new: RequestPlanDraft) -> RequestPlanDraft {
        previous?.carried(
            onto: new, requestable: Set((model.detail?.requestableSeasons ?? []).map(\.seasonNumber))) ?? new
    }

    private func load(scope: [Int], editing: String?) async {
        loading = true
        failure = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let source = model.usesOffers ? try await model.readOptions(seasons: scope, editing: editing) : .legacy
            try Task.checkCancellation()
            if editing != nil {
                draft = carrying(draft, onto: RequestPlanDraft(title: source, isSeries: false))
            } else {
                draft?.install(source, for: scope)
            }
        } catch {
            guard !Task.isCancelled else { return }
            if editing != nil { draft = nil }
            failure = RequestErrorCopy.message(for: error)
        }
    }

    @ViewBuilder private var existingRequests: some View {
        if model.managesSelections {
            ForEach(model.offer?.selections ?? []) { selection in
                VStack(alignment: .leading, spacing: 10) {
                    let display = RequestDisplayState(state: nil, status: selection.status, outcome: .active)
                    let version = RequestVersionLabel.text(selection.version, results: selection.resultLabels)
                    let copy = [version, RequestSeasonSummary.text(for: selection.seasons, locale: locale)]
                        .compactMap { $0 }.joined(separator: " · ")
                    Text(version + " · " + display.label).font(.headline)
                    seasonSummary(selection.seasons)
                    if let own = model.titleRecords.first(where: { $0.id == selection.id }) {
                        recordDetails(own)
                    }
                    if selection.requestedByViewer {
                        if model.canCancel(selection) {
                            Button(.requestsActionCancel, role: .destructive) {
                                Task { await model.changeSelection(selection) }
                            }
                            .accessibilityLabel(AppLanguage.string(.requestsActionCancel) + " · " + copy)
                        }
                    } else {
                        let action: LocalizedStringResource =
                            selection.following ? .requestsActionStopNotify : .requestsActionNotify
                        Button(action) { Task { await model.changeSelection(selection) } }
                            .accessibilityLabel(AppLanguage.string(action) + " · " + copy)
                    }
                }
                Divider()
            }
        }
        ForEach(model.titleRecords) { record in
            if !hasSelection(record) && (model.canEdit(record) || record.options?.isEmpty == false || record.targets?.isEmpty == false) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(RequestVersionLabel.text(record.requestedVersion, includes: record.includedVersions, results: record.resultLabels)
                        + " · " + RequestProgress(record: record).shortLabel).font(.headline)
                    seasonSummary(record.seasons)
                    recordDetails(record)
                }
                Divider()
            }
        }
    }

    private func hasSelection(_ record: MediaRequest) -> Bool {
        model.managesSelections && model.offer?.selections?.contains { $0.id == record.id } == true
    }

    private func optionHeading(version: String?, destination: String?, field: String) -> String {
        RequestOption.heading(
            version: version,
            displayVersion: version.map { RequestVersionLabel.text($0) },
            destination: destination.map { localized(.init(destination: $0)) },
            label: localized(.init(field: field))
        )
    }

    private func localized(_ label: RequestOptionLabel) -> String {
        let resource: LocalizedStringResource
        switch label {
        case .qualityProfile: resource = .requestsPlanQualityProfile
        case .libraryFolder: resource = .requestsPlanLibraryFolder
        case .folder(let index): resource = .requestsPlanFolderNumber(LocaleFormat.integer(index, locale: locale))
        case .destination(let index): resource = .requestsPlanDestinationNumber(LocaleFormat.integer(index, locale: locale))
        case .verbatim(let text): return text
        }
        return AppLanguage.string(resource, locale: locale)
    }

    @ViewBuilder private func recordDetails(_ record: MediaRequest) -> some View {
        ForEach(Array((record.options ?? []).enumerated()), id: \.offset) { _, field in
            let heading = optionHeading(version: field.version, destination: field.destination, field: field.label)
            Text(heading + " · " + localized(.init(field: field.label, value: field.valueLabel)))
        }
        ForEach(Array((record.targets ?? []).enumerated()), id: \.offset) { _, target in
            Text(target.summary(results: record.resultLabels))
        }
        if let reason = record.outcomeReason { Text(reason) }
        if model.canEdit(record) {
            Button(.requestsPlanSettings) {
                edit {
                    draft = nil
                    editing = record.id
                }
            }
            .accessibilityLabel(RequestRowCopy.action(.requestsPlanSettings, on: record))
        }
    }

    @ViewBuilder private func seasonSummary(_ seasons: [Int]?) -> some View {
        if let summary = RequestSeasonSummary.text(for: seasons, locale: locale) {
            Text(summary)
        }
    }

    @ViewBuilder private func editor(_ plan: RequestPlanDraft) -> some View {
        if editing != nil {
            Text(RequestVersionLabel.text(plan.title.requestedVersion, includes: plan.title.includedVersions, results: plan.title.resultLabels)).font(.headline)
        } else {
            versionChoices(plan)
            if plan.isSeries { seasonChoices(plan) }
        }
        if let source = plan.current {
            let selected = source.availableVersions.first { $0.version == plan.version }
            if selected?.requiresApproval == true {
                Text(.requestsPlanNeedsApproval)
                    .foregroundStyle(.secondary)
            }
            if let selected {
                fields(selected.options, profiles: selected.profiles)
            } else if plan.version == nil && !source.requiresVersion && !plan.requireVersion {
                fields(source.options, profiles: source.profiles)
            }
            if editing != nil && source.options.isEmpty {
                Text(.requestsShortUnavailable)
            } else {
                Button {
                    guard let settings = plan.settings else { return }
                    Task { await model.submit(settings: settings, seasons: plan.seasons, editing: editing) }
                } label: {
                    Label(editing == nil ? .requestsActionRequest : .commonSave, systemImage: editing == nil ? "plus" : "checkmark")
                        #if os(iOS)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Capsule().fill(Color.white))
                        .contentShape(Capsule())
                        #endif
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #elseif os(tvOS)
                .buttonStyle(SiloPrimaryButtonStyle())
                #else
                .buttonStyle(.borderedProminent)
                #endif
                .disabled(loading || plan.settings == nil
                    || model.isHeld(settings: plan.settings, seasons: plan.seasons, editing: editing))
            }
        }
    }

    @ViewBuilder private func versionChoices(_ plan: RequestPlanDraft) -> some View {
        let source = plan.title.upgrade == true ? plan.title : plan.current
        if let source, !source.availableVersions.isEmpty {
            Text(.detailVersion).font(.headline)
            if !source.requiresVersion && !plan.requireVersion {
                choice(RequestVersionLabel.text(nil), selected: plan.version == nil) { draft?.chooseVersion(nil) }
            }
            ForEach(source.availableVersions, id: \.version) { entry in
                choice(RequestVersionLabel.text(entry.version, includes: entry.includes), selected: plan.version == entry.version) {
                    if plan.title.upgrade == true {
                        loading = false
                        failure = nil
                    }
                    draft?.chooseVersion(entry.version)
                }
            }
        } else if source?.requiresVersion == true || plan.requireVersion {
            Text(.requestsShortUnavailable)
        }
    }

    @ViewBuilder private func seasonChoices(_ plan: RequestPlanDraft) -> some View {
        let seasons = plan.upgradeSeasons.map { eligible in
            (model.detail?.seasons ?? []).filter { eligible.contains($0.seasonNumber) }
        } ?? model.detail?.requestableSeasons ?? []
        if !seasons.isEmpty {
            Text(.requestsDetailSeasons(seasons.count)).font(.headline)
            if plan.upgradeSeasons == nil && !plan.requireSeason {
                choice(AppLanguage.string(.requestsPlanAutomaticSeasons), selected: plan.seasons.isEmpty) { selectSeasons([]) }
            }
            ForEach(seasons) { season in
                let selected = plan.seasons.contains(season.id)
                choice(AppLanguage.string(.detailSeason(LocaleFormat.integer(season.id))), selected: selected) {
                    let next = selected ? plan.seasons.filter { $0 != season.id } : plan.seasons + [season.id]
                    selectSeasons(next)
                }
            }
        }
    }

    private func selectSeasons(_ seasons: [Int]) {
        failure = nil
        loading = false
        draft?.selectSeasons(seasons)
    }

    @ViewBuilder private func fields(_ options: [RequestOption], profiles: [RequestCopyProfile]?) -> some View {
        ForEach((profiles ?? []).filter { !$0.editable }, id: \.version) { profile in
            Label(RequestVersionLabel.text(profile.version) + " · " + (profile.label ?? AppLanguage.string(.requestsPlanDefaultProfile)),
                  systemImage: "lock.fill")
        }
        ForEach(options) { field in
            let label = optionHeading(version: field.version, destination: field.destination, field: field.label)
            if field.singleProfile == true, let only = field.choices.first, field.default == only.value {
                Label(label + " · " + localized(.init(field: field.label, value: only.label)), systemImage: "lock.fill")
            } else {
                Text(label).font(.headline)
                ForEach(field.choices, id: \.value) { item in
                    let title = localized(.init(field: field.label, value: item.label))
                    choice(title, selected: (draft?.picks[field.key] ?? field.default) == item.value) {
                        draft?.pick(item.value, for: field.key)
                    }
                }
            }
        }
    }

    private func choice(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { edit(action) } label: {
            Label(label, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .buttonStyle(SiloSecondaryButtonStyle())
        .background(Capsule().fill(selected ? Color.siloChromeSelectedFill : Color.clear))
        #elseif os(macOS)
        .buttonStyle(.bordered)
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Blocks the sheet while a submission runs. On tvOS disabled controls leave
/// the focus graph and nothing would hold focus, so they only dim there and
/// the model ignores presses.
private struct SubmissionLock: ViewModifier {
    let isSubmitting: Bool

    func body(content: Content) -> some View {
        #if os(tvOS)
        content.opacity(isSubmitting ? 0.5 : 1)
        #else
        content.disabled(isSubmitting)
        #endif
    }
}
