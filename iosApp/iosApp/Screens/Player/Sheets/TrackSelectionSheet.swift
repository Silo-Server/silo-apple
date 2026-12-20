#if os(iOS) || os(macOS)
import SwiftUI

/// The mobile player opens one list at a time. The Mac popover keeps both
/// lists available for successive track changes.
struct TrackSelectionSheet: View {
    enum Scope {
        case all, audio, subtitles

        var title: LocalizedStringResource {
            switch self {
            case .all: .playerTracksTitle
            case .audio: .playerTracksAudio
            case .subtitles: .playerTracksSubtitles
            }
        }
    }

    let viewModel: PlayerViewModel
    var scope: Scope = .all
    /// A sheet this one opened covers the whole player.
    @Binding var nestedSheetCoversPlayer: Bool
    let onDismiss: () -> Void

    @State private var showAITranslateMenu = false
    @State private var translateDetent: PresentationDetent = .medium
    @State private var showSubtitleSearchMenu = false
    @Environment(\.locale) private var locale

    private var aiSubtitlesAvailable: Bool {
        SubtitleTranslateMenu.hasActionableSource(viewModel)
    }

    var body: some View {
        NavigationStack {
            List {
                if scope != .subtitles, !viewModel.audioTracks.isEmpty {
                    Section { audioRows } header: {
                        if scope == .all { Text(.playerTracksAudio) }
                    }
                }

                if scope != .audio, !viewModel.subtitleTracks.isEmpty {
                    Section { subtitleRows(isSecondary: false) } header: {
                        if scope == .all { Text(.playerTracksSubtitles) }
                    }

                    timingSection

                    if viewModel.supportsSecondarySubtitles,
                       viewModel.selectedSubtitleId != nil,
                       !viewModel.availableSecondarySubtitleTracks.isEmpty {
                        Section {
                            subtitleRows(isSecondary: true)
                        } header: {
                            Text(.playerTracksSecondarySubtitles)
                        }
                    }
                }

                if scope != .audio, aiSubtitlesAvailable || viewModel.subtitleSearchEnabled {
                    subtitleToolsSection
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .onAppear {
                guard scope != .audio else { return }
                viewModel.refreshSubtitleSync()
                viewModel.refreshSubtitleProviders()
            }
            .navigationTitle(Text(scope.title))
            .siloNavigationTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { onDismiss() } label: { Text(.commonDone) }
                }
            }
        }
        .sheet(isPresented: $showAITranslateMenu) {
            SubtitleTranslateMenu(
                viewModel: viewModel,
                onDismiss: { showAITranslateMenu = false },
                onJobStarted: {
                    showAITranslateMenu = false
                    onDismiss()
                }
            )
            .presentationDetents([.medium, .large], selection: $translateDetent)
        }
        .sheet(isPresented: $showSubtitleSearchMenu) {
            SubtitleSearchMenu(
                viewModel: viewModel,
                onDismiss: { showSubtitleSearchMenu = false },
                onDownloaded: {
                    showSubtitleSearchMenu = false
                    onDismiss()
                }
            )
            .presentationDetents([.large])
        }
        .onChange(of: showAITranslateMenu) { _, shown in
            if !shown { translateDetent = .medium }
        }
        .onChange(of: nestedCovers, initial: true) { _, covers in
            nestedSheetCoversPlayer = covers
        }
    }

    private var nestedCovers: Bool {
        showSubtitleSearchMenu || (showAITranslateMenu && translateDetent == .large)
    }

    @ViewBuilder
    private var audioRows: some View {
        ForEach(viewModel.audioTracks) { track in
            TrackSelectionRow(
                name: track.primaryLabel,
                detail: track.detailLabel,
                pills: track.attributePillLabels(),
                isSelected: viewModel.selectedAudioId == track.trackId
            ) {
                viewModel.selectAudio(track)
                if scope != .all { onDismiss() }
            }
        }
    }

    @ViewBuilder
    private func subtitleRows(isSecondary: Bool) -> some View {
        let isOffSelected = isSecondary
            ? viewModel.selectedSecondarySubtitleId == nil
            : viewModel.selectedSubtitleId == nil

        TrackSelectionRow(
            name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
            isSelected: isOffSelected
        ) {
            if isSecondary {
                viewModel.disableSecondarySubtitles()
            } else {
                viewModel.disableSubtitles()
            }
            if scope != .all { onDismiss() }
        }

        ForEach(
            isSecondary
                ? viewModel.availableSecondarySubtitleTracks
                : viewModel.orderedSubtitleTracks
        ) { track in
            let isSelected = isSecondary
                ? viewModel.selectedSecondarySubtitleId == track.trackId
                : viewModel.selectedSubtitleId == track.trackId
            let isDisabled = track.hasUnsupportedFormat
                || isSecondary && viewModel.selectedSubtitleId == track.trackId

            TrackSelectionRow(
                name: track.primaryLabel,
                detail: track.detailLabel,
                pills: track.attributePillLabels(),
                status: track.hasUnsupportedFormat
                    ? PlayerTrack.unsupportedFormatLabel
                    : viewModel.subtitleSyncStatus(for: track),
                showsFullTitle: scope == .subtitles,
                isSelected: isSelected,
                isDisabled: isDisabled
            ) {
                if isSecondary {
                    viewModel.selectSecondarySubtitle(track)
                } else {
                    viewModel.selectSubtitle(track)
                }
                if scope != .all { onDismiss() }
            }
        }
    }

    /// "Sync to Audio" and "Reset Timing" for the selected track, stored or a
    /// file next to the media, with a running sync's progress and the last
    /// result. Anyone who can play the file may retime it; a refusal (demo
    /// mode) replaces the actions with a short explanation.
    @ViewBuilder
    private var timingSection: some View {
        let sync = viewModel.subtitleSync
        if let key = viewModel.selectedSubtitleSyncKey, let entry = sync.entry(for: key),
           sync.showsTimingControls(entry) {
            Section {
                if entry.isForbidden {
                    Text(sync.forbiddenMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    if sync.canSync(entry) {
                        Button {
                            Task { await sync.requestSync(key: key) }
                        } label: {
                            Label {
                                Text(entry.isInProgress
                                     ? LocalizedStringResource.playerTracksSyncing
                                     : .playerTracksSyncToAudioButton)
                            } icon: {
                                Image(systemName: "waveform")
                            }
                        }
                        .disabled(entry.isBusy || entry.isInProgress)
                    }
                    if entry.canReset {
                        Button {
                            Task { await sync.resetTiming(key: key) }
                        } label: {
                            Label {
                                Text(.playerTracksResetTimingButton)
                            } icon: {
                                Image(systemName: "arrow.uturn.backward")
                            }
                        }
                        .disabled(entry.isBusy || entry.isInProgress)
                    }
                }
                if let job = entry.job, job.isInProgress {
                    VStack(alignment: .leading, spacing: 6) {
                        SubtitleSyncProgressBar(percent: SubtitleSyncLabel.percent(job) ?? 0)
                        if let phase = SubtitleSyncLabel.phase(job) {
                            Text(phase)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if let result = entry.result {
                    Label {
                        Text(result.text)
                    } icon: {
                        Image(systemName: result.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle")
                            .foregroundStyle(result.isWarning ? Color.siloWarning : Color.secondary)
                    }
                    .font(.footnote)
                    .foregroundStyle(result.isWarning ? Color.siloWarning : Color.secondary)
                }
                if let error = entry.error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } header: {
                Text(.playerTracksTiming)
            } footer: {
                if !entry.isForbidden, sync.canSync(entry), !entry.isInProgress, entry.result == nil {
                    Text(entry.actionNote)
                }
            }
        }
    }

    private var subtitleToolsSection: some View {
        Section {
            if aiSubtitlesAvailable {
                Button {
                    showAITranslateMenu = true
                } label: {
                    Label {
                        Text(.playerAiTranslateOpenMenu)
                    } icon: {
                        Image(systemName: "sparkles")
                    }
                }
            }

            if viewModel.subtitleSearchEnabled {
                Button {
                    showSubtitleSearchMenu = true
                } label: {
                    Label {
                        Text(.optionsSearchSubtitles)
                    } icon: {
                        Image(systemName: "magnifyingglass")
                    }
                }
            }
        }
    }
}

private struct TrackSelectionRow: View {
    @Environment(\.locale) private var locale
    let name: String
    var detail: String? = nil
    var pills: [String] = []
    /// A subtitle's sync status ("Syncing… 40%", "Synced −3.0 s").
    var status: String? = nil
    var showsFullTitle = false
    let isSelected: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if showsFullTitle {
                        // Same-language tracks can differ only at the end of
                        // their titles. Give the title the whole second line.
                        FlowLayout(spacing: 6, lineSpacing: 4, clampsSubviewsToWidth: true) {
                            Text(name).fontWeight(.medium)
                            badges
                        }
                        if let detail {
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(name)
                            if let detail { Text(detail).foregroundStyle(.secondary) }
                        }
                        .lineLimit(1)
                        .truncationMode(.middle)
                        if !pills.isEmpty {
                            HStack(spacing: 4) { badges }
                        }
                    }

                    if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.semibold)
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.4 : 1)
    }

    private var badges: some View {
        ForEach(pills, id: \.self) { pill in
            Text(pill.uppercased(with: locale))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.09))
                )
        }
    }
}
#endif
