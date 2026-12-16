#if os(iOS)
import SwiftUI

struct FixMatchSheet: View {
    @State private var model: FixMatchViewModel
    @State private var confirm = false
    @Environment(\.dismiss) private var dismiss

    init(target: MetadataCurationTarget, access: MetadataAccess) {
        _model = State(initialValue: FixMatchViewModel(target: target, access: access))
    }

    var body: some View {
        NavigationStack {
            List {
                currentItem
                searchOptions
                results
            }
            .searchable(text: Binding(get: { model.queryText }, set: model.editQuery),
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(.curationSearchTitlePlaceholder))
            .onSubmit(of: .search) { model.triggerSearch() }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Text(.curationFixMatchTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } }
            }
            // Active search replaces the navigation bar, including its toolbar items.
            .safeAreaInset(edge: .bottom) {
                if model.selectedCandidate != nil {
                    Button {
                        if model.isCurrentlyMatched { confirm = true } else { apply() }
                    } label: {
                        Text(.curationApplyMatchDefault).frame(maxWidth: .infinity)
                    }
                    .siloPrimaryButton(isLoading: model.isApplying)
                    .controlSize(.large)
                    .disabled(!model.canApply)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
            }
            .disabled(model.isApplying)
            .alert(Text(.curationReplaceMatchAlertTitle), isPresented: $confirm, presenting: model.selectedCandidate) { _ in
                Button(.curationReplaceMatchConfirm, role: .destructive) { apply() }
                Button(.commonCancel, role: .cancel) {}
            } message: { candidate in
                Text(.curationReplaceMessage(model.currentDisplayTitle, candidate.displayTitle))
            }
        }
        .interactiveDismissDisabled(model.isApplying)
        .task { await model.loadInitial() }
        .onDisappear { model.cancelPendingWork() }
    }

    private var currentItem: some View {
        Section {
            HStack {
                if let url = model.currentPosterUrl {
                    AsyncImageView(url: url, contentMode: .fill)
                        .frame(width: 48, height: 72).clipShape(.rect(cornerRadius: 6))
                }
                VStack(alignment: .leading) {
                    Text(model.currentDisplayTitle).font(.headline)
                    if let year = model.currentYear { Text(verbatim: String(year)) }
                    Text(model.currentExternalIdBadges.map { $0.0 + " " + $0.1 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.libraryOptions.count > 1 {
                Picker(selection: Binding(get: { model.selectedLibraryId }, set: model.switchLibrary)) {
                    ForEach(model.libraryOptions) { Text($0.name).tag(Optional($0.id)) }
                } label: { Text(.curationLibraryScopeLabel) }
            }
            if !model.localPaths.isEmpty {
                DisclosureGroup {
                    ForEach(model.localPaths, id: \.self) { path in
                        Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                            .contextMenu {
                                Button(.curationCopyPathLabel, systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
                            }
                    }
                } label: {
                    Text(model.effectiveMediaType == "series" && model.itemFiles.isEmpty
                         ? LocalizedStringResource.curationLocalFoldersHeader : .curationLocalFilesHeader)
                }
            }
        } header: {
            Text(model.isCurrentlyMatched ? LocalizedStringResource.curationCurrentlyMatchedHeader : .curationUnmatchedLabel)
        }
    }

    private var searchOptions: some View {
        Section {
            TextField(text: $model.yearText, prompt: Text(.curationFieldYear)) { Text(.curationFieldYear) }
                .keyboardType(.numberPad)
            DisclosureGroup {
                TextField(text: $model.imdbIdText) { Text(.curationFieldImdbId) }
                TextField(text: $model.tmdbIdText) { Text(.curationFieldTmdbId) }
                if model.effectiveMediaType == "series" {
                    TextField(text: $model.tvdbIdText) { Text(.curationFieldTvdbId) }
                }
                ForEach($model.customProviders) { $entry in
                    HStack {
                        TextField(text: $entry.key) { Text(.curationProviderKeyPlaceholder) }
                        TextField(text: $entry.value) { Text(.curationProviderValuePlaceholder) }
                        Button(role: .destructive) { model.removeCustomProvider(id: entry.id) } label: {
                            Image(systemName: "minus.circle")
                        }.buttonStyle(.borderless).accessibilityLabel(Text(.curationRemoveValue(entry.key)))
                    }
                }
                Button(.curationAddProviderIdButton, systemImage: "plus", action: model.addCustomProvider)
            } label: { Text(.curationExternalIdsDisclosure) }
            Button(.curationSearchButton, systemImage: "magnifyingglass", action: model.triggerSearch)
                .disabled(model.isSearching)
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onSubmit { model.triggerSearch() }
        .disabled(model.isLoadingInitial || model.isSearching)
    }

    @ViewBuilder private var results: some View {
        if model.isLoadingInitial || model.isSearching {
            ProgressView { Text(model.isLoadingInitial ? LocalizedStringResource.curationLoadingHints : .curationSearchingMatches) }
        } else if let error = model.errorMessage {
            Text(error).foregroundStyle(Color.siloErrorInk)
        } else if model.candidates.isEmpty && model.hasCompletedSearch {
            ContentUnavailableView {
                Label(.curationNoMatchesTitle, systemImage: "magnifyingglass")
            } description: { Text(.curationNoMatchesMessage) }
        } else {
            if model.isTruncated { Text(.curationTruncatedResultsNotice).font(.footnote) }
            ForEach(model.candidates) { item in
                Button {
                    model.selectedCandidate = item
                } label: {
                    HStack(alignment: .top) {
                        if let url = item.imageUrl {
                            AsyncImageView(url: url, contentMode: .fill)
                                .frame(width: 54, height: 81).clipShape(.rect(cornerRadius: 6))
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.displayTitle).font(.headline)
                            if let secondary = item.secondaryTitle { Text(secondary).font(.subheadline) }
                            Text(([item.year > 0 ? String(item.year) : nil, item.formattedMatchScore].compactMap { $0 }
                                + item.sources).joined(separator: " · ")).font(.caption)
                            if let overview = item.overview { Text(overview).font(.footnote).lineLimit(3) }
                            Text(item.formattedMatchReasons.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item == model.selectedCandidate { Image(systemName: "checkmark") }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item == model.selectedCandidate ? .isSelected : [])
            }
        }
    }

    private func apply() {
        Task {
            if await model.applySelectedMatch() != nil {
                SessionConfiguration.shared.metadataJobs.show(AppLanguage.string(.curationMatchAppliedToast))
                dismiss()
            }
        }
    }
}
#endif
