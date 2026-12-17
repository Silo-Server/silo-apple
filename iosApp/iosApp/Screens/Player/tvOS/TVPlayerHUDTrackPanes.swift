#if os(tvOS)
import SwiftUI

// MARK: - Audio pane

struct HUDAudioPane: View {
    let viewModel: PlayerViewModel

    @FocusState private var focusedTrack: Int64?

    private var initialTrack: Int64? {
        viewModel.audioTracks.first { $0.trackId == viewModel.selectedAudioId }?.trackId
            ?? viewModel.audioTracks.first?.trackId
    }

    var body: some View {
        HUDMenuList {
            HUDPaneColumn(.optionsTabAudio) {
                VStack(spacing: 2) {
                    ForEach(viewModel.audioTracks) { track in
                        HUDTrackRow(
                            name: track.primaryLabel,
                            attributes: track.attributesLabel,
                            isSelected: viewModel.selectedAudioId == track.trackId
                        ) {
                            viewModel.selectAudio(track)
                            viewModel.closeHUD()
                        }
                        .focused($focusedTrack, equals: track.trackId)
                    }
                }
            }
        }
        .defaultFocus($focusedTrack, initialTrack)
        .modifier(HUDPaneEntry { focusedTrack = initialTrack })
    }
}

// MARK: - Subtitles pane

struct HUDSubtitlesPane: View {
    let viewModel: PlayerViewModel
    @Binding var showSubtitleSearchMenu: Bool
    @Binding var showAITranslateMenu: Bool
    @State private var trackPicker: HUDSubtitleTrackPicker.Kind?
    @State private var showAppearanceDialog = false
    @State private var showBrightnessDialog = false
    @State private var activePicker: HUDPickerPresentation<Option>?
    @FocusState private var focusedOption: Option?
    @Environment(\.locale) private var locale

    private enum Option: Hashable {
        case primary, secondary
        case translate
        case search
        case syncTiming
        case resetTiming
        case delay
        case save
        case appearance
        case brightness
    }

    private var hasPresentedOverlay: Bool {
        trackPicker != nil || showAppearanceDialog || showBrightnessDialog || activePicker != nil || showAITranslateMenu
            || showSubtitleSearchMenu
    }

    private var offersSecondary: Bool {
        guard let primary = viewModel.selectedSubtitleId else { return false }
        return viewModel.availableSecondarySubtitleTracks.contains { $0.trackId != primary }
    }

    private var initialOption: Option {
        if !viewModel.subtitleTracks.isEmpty { return .primary }
        return aiSubtitlesAvailable ? .translate : .search
    }

    var body: some View {
        HUDMenuList {
            if !viewModel.subtitleTracks.isEmpty { trackRows }
            optionRows
        }
        .defaultFocus($focusedOption, initialOption)
        .disabled(hasPresentedOverlay)
        .modifier(HUDPaneEntry {
            if !hasPresentedOverlay { focusedOption = initialOption }
        })
        .opacity(hasPresentedOverlay ? 0 : 1)
        .overlay(alignment: .bottomTrailing) {
            if let trackPicker {
                HUDSubtitleTrackPicker(viewModel: viewModel, kind: trackPicker) {
                    self.trackPicker = nil
                    restoreFocus(trackPicker == .secondary ? .secondary : .primary)
                }
            } else if showAppearanceDialog {
                TVSubtitleAppearanceDialog(
                    viewModel: viewModel,
                    onClose: closeAppearanceDialog
                )
                .fixedSize(horizontal: false, vertical: true)
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if showBrightnessDialog {
                TVSubtitleBrightnessDialog(
                    viewModel: viewModel,
                    onClose: closeBrightnessDialog
                )
                .fixedSize(horizontal: false, vertical: true)
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if let activePicker {
                HUDPickerDialog(presentation: activePicker, onClose: closePicker, onCommit: viewModel.closeHUD)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAppearanceDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showBrightnessDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAITranslateMenu)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showSubtitleSearchMenu)
        .onAppear { viewModel.refreshSubtitleSync() }
        .onChange(of: viewModel.subtitleTracks.isEmpty) { _, empty in
            if empty && (trackPicker != nil || focusedOption == .primary) {
                trackPicker = nil
                restoreFocus(initialOption)
            }
        }
        .onChange(of: offersSecondary) { _, available in
            guard !available else { return }
            if trackPicker == .secondary || focusedOption == .secondary {
                trackPicker = nil
                restoreFocus(initialOption)
            }
        }
        // A refusal (403) swaps the Sync row for its unfocusable variant, and
        // a reset removes the Reset row; hand focus to a neighbour then.
        .onChange(of: timingFocusTargets) { _, targets in
            guard let focused = focusedOption, focused == .syncTiming || focused == .resetTiming,
                  !targets.contains(focused) else { return }
            if let neighbour = targets.first {
                focusedOption = neighbour
            } else if viewModel.backendCapabilities.supportsSubtitleDelay {
                focusedOption = .delay
            } else {
                focusedOption = initialOption
            }
        }
        .onChange(of: showSubtitleSearchMenu) { _, presented in
            if !presented { restoreFocus(viewModel.subtitleSearchEnabled ? .search : initialOption) }
        }
        .onChange(of: showAITranslateMenu) { _, presented in
            if !presented { restoreFocus(aiSubtitlesAvailable ? .translate : initialOption) }
        }
    }

    private func restoreFocus(_ option: Option) {
        DispatchQueue.main.async {
            guard !hasPresentedOverlay else { return }
            switch option {
            case .primary where viewModel.subtitleTracks.isEmpty,
                 .secondary where !offersSecondary:
                focusedOption = initialOption
            default:
                focusedOption = option
            }
        }
    }

    /// Whether the server's AI capabilities + the current track list offer any
    /// AI subtitle action (translate an existing text track, or transcribe
    /// audio). Gates the "Translate with AI…" row so it never opens an empty
    /// menu. Shared with the iOS `TrackSelectionSheet` via the same helper.
    private var aiSubtitlesAvailable: Bool {
        SubtitleTranslateMenu.hasActionableSource(viewModel)
    }

    private var appearanceSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let appearance = viewModel.settings.subtitleAppearance
        return [appearance.fontSize.label, appearance.backgroundStyle.label, appearance.position.label]
            .joined(separator: " · ")
    }

    private func closePicker() {
        guard let field = activePicker?.returnField else { return }
        activePicker = nil
        restoreFocus(field)
    }

    private func closeAppearanceDialog() {
        showAppearanceDialog = false
        restoreFocus(.appearance)
    }

    private func closeBrightnessDialog() {
        showBrightnessDialog = false
        restoreFocus(.brightness)
    }

    private var brightnessSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let range = viewModel.activeDynamicRange
        let rangeLabel = AppLanguage.string(range.shortLabelResource, locale: locale)
        return "\(rangeLabel) · \(LocaleFormat.percent(viewModel.settings.subtitleBrightness[range]))"
    }

    private var showsSubtitleBrightness: Bool {
        viewModel.backendCapabilities.supportsSubtitleBrightness
            && viewModel.settings.offersSubtitleBrightness
    }

    private var trackRows: some View {
        HUDPaneColumn(.playerHudTracks) {
            VStack(spacing: 2) {
                HUDSettingRow(
                    label: .optionsTabSubtitles,
                    value: selectionLabel(viewModel.selectedSubtitleId)
                ) { trackPicker = .primary }
                .focused($focusedOption, equals: .primary)

                if offersSecondary {
                    HUDSettingRow(
                        label: .playerTracksSecondarySubtitles,
                        value: selectionLabel(viewModel.selectedSecondarySubtitleId)
                    ) { trackPicker = .secondary }
                    .focused($focusedOption, equals: .secondary)
                }
            }
        }
    }

    private func selectionLabel(_ id: Int64?) -> String {
        viewModel.subtitleTracks.first { $0.trackId == id }?.singleLineLabel
            ?? AppLanguage.string(.playerTracksSubtitlesOff, locale: locale)
    }

    /// The selected track's sync entry, when timing actions apply.
    private var selectedTiming: (key: String, entry: SubtitleSyncModel.Entry, canSync: Bool)? {
        let sync = viewModel.subtitleSync
        guard let key = viewModel.selectedSubtitleSyncKey, let entry = sync.entry(for: key),
              sync.showsTimingControls(entry) else { return nil }
        return (key, entry, sync.canSync(entry))
    }

    /// The timing rows that can hold focus right now.
    private var timingFocusTargets: [Option] {
        guard let timing = selectedTiming, !timing.entry.isForbidden else { return [] }
        var targets: [Option] = []
        if timing.canSync { targets.append(.syncTiming) }
        if timing.entry.canReset { targets.append(.resetTiming) }
        return targets
    }

    /// "Sync to Audio" and "Reset Timing" for the selected track, stored or a
    /// file next to the media, with a running sync's progress and the last
    /// result. Rows stay enabled while a request runs, so focus never lands
    /// on a row that just went inert; a press during a running job does
    /// nothing. The progress and the note under the rows never take focus.
    @ViewBuilder
    private var timingRows: some View {
        if let timing = selectedTiming {
            let entry = timing.entry
            let sync = viewModel.subtitleSync
            if entry.isForbidden {
                HUDSettingRow(
                    label: .playerTracksSyncToAudioButton,
                    value: "",
                    detail: sync.forbiddenMessage,
                    systemImage: "waveform",
                    showsChevron: false,
                    action: {}
                )
                .disabled(true)
                .opacity(0.35)
                .id(Option.syncTiming)
            } else {
                // An unsupported format keeps its explanation in the note
                // below, but no action that could never run.
                if timing.canSync {
                    HUDSettingRow(
                        label: entry.isInProgress ? .playerTracksSyncing : .playerTracksSyncToAudioButton,
                        value: "",
                        systemImage: "waveform",
                        showsChevron: false
                    ) {
                        guard !entry.isBusy, !entry.isInProgress else { return }
                        Task { await sync.requestSync(key: timing.key) }
                    }
                    .focused($focusedOption, equals: .syncTiming)
                    .id(Option.syncTiming)
                }
                if let job = entry.job, job.isInProgress {
                    VStack(alignment: .leading, spacing: 6) {
                        SubtitleSyncProgressBar(percent: SubtitleSyncLabel.percent(job) ?? 0)
                        if let phase = SubtitleSyncLabel.phase(job) {
                            Text(phase)
                                .font(.system(size: 17))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
                if entry.canReset {
                    HUDSettingRow(
                        label: .playerTracksResetTimingButton,
                        value: "",
                        systemImage: "arrow.uturn.backward",
                        showsChevron: false
                    ) {
                        guard !entry.isBusy, !entry.isInProgress else { return }
                        Task { await sync.resetTiming(key: timing.key) }
                    }
                    .focused($focusedOption, equals: .resetTiming)
                    .id(Option.resetTiming)
                }
                if let note = timingNote(entry, canSync: timing.canSync) {
                    Text(note.text)
                        .font(.system(size: 17))
                        .foregroundStyle(note.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                        .padding(.bottom, 10)
                }
            }
        }
    }

    /// The line under the timing rows: the last action's error, the last
    /// result, or what "Sync to Audio" does.
    private func timingNote(_ entry: SubtitleSyncModel.Entry, canSync: Bool) -> (text: String, color: Color)? {
        if let error = entry.error { return (error, Color.siloErrorInk) }
        if let result = entry.result {
            return (result.text, result.isWarning ? Color.siloWarning.opacity(0.9) : .white.opacity(0.55))
        }
        if canSync, !entry.isInProgress { return (entry.actionNote, .white.opacity(0.45)) }
        return nil
    }

    @ViewBuilder
    private var optionRows: some View {
        if aiSubtitlesAvailable || viewModel.subtitleSearchEnabled {
            HUDPaneColumn(.playerHudOptions) {
                VStack(spacing: 2) { sourceRows }
            }
        }
        if viewModel.backendCapabilities.supportsSubtitleDelay || selectedTiming != nil {
            HUDPaneColumn(.playerTracksTiming) {
                VStack(spacing: 2) {
                    delayRow
                    timingRows
                }
            }
        }
        if viewModel.backendCapabilities.supportsSubtitleStyling || showsSubtitleBrightness {
            HUDPaneColumn(.playerHudStyle) {
                VStack(spacing: 2) { styleRows }
            }
        }
    }

    /// Subtitles the file does not have: an AI track, or a provider search.
    @ViewBuilder
    private var sourceRows: some View {
        if aiSubtitlesAvailable {
            HUDSettingRow(
                label: .playerAiTranslateOpenMenu,
                value: "",
                systemImage: "sparkles"
            ) {
                showAITranslateMenu = true
            }
            .focused($focusedOption, equals: .translate)
            .id(Option.translate)
        }
        if viewModel.subtitleSearchEnabled {
            HUDSettingRow(
                label: .optionsSearchSubtitles,
                value: "",
                systemImage: "magnifyingglass"
            ) {
                showSubtitleSearchMenu = true
            }
            .focused($focusedOption, equals: .search)
            .id(Option.search)
        }
    }

    /// The manual delay, ahead of the automatic sync for the selected track.
    @ViewBuilder
    private var delayRow: some View {
        if viewModel.backendCapabilities.supportsSubtitleDelay {
            HUDSettingRow(label: .playerHudDelay, value: delayText) {
                activePicker = HUDPickerPresentation(
                    returnField: .delay,
                    title: .playerSettingsSubtitleDelayTitle,
                    options: HUDPickerOptions.delayOptions(
                        from: -2_000,
                        through: 2_000,
                        by: 100,
                        including: viewModel.settings.subtitleSyncMs
                    ),
                    selection: String(viewModel.settings.subtitleSyncMs),
                    onSelect: { value in
                        if let ms = Int(value) {
                            viewModel.setSubtitleSyncMilliseconds(ms)
                        }
                    }
                )
            }
            .focused($focusedOption, equals: .delay)
            .id(Option.delay)
        }
    }

    /// The appearance dialog holds every style setting, size and position
    /// included; its row names the current style. The switch under it says
    /// whether that style is this Apple TV's own.
    @ViewBuilder
    private var styleRows: some View {
        if viewModel.backendCapabilities.supportsSubtitleStyling {
            // The summary goes under the label: three settings do not fit the
            // trailing value slot.
            HUDSettingRow(
                label: .playerHudSubtitleAppearance,
                value: "",
                detail: appearanceSummary,
                systemImage: "textformat"
            ) {
                showAppearanceDialog = true
            }
            .focused($focusedOption, equals: .appearance)
            .id(Option.appearance)
            HUDToggleRow(
                label: .playerHudOnlyOnThisAppleTv,
                isOn: viewModel.settings.subtitleUsesDeviceAppearanceOverride
            ) { enabled in
                Task {
                    await viewModel.setSubtitleDeviceOverrideEnabled(enabled)
                }
            }
            .focused($focusedOption, equals: .save)
            .id(Option.save)
        }
        if showsSubtitleBrightness {
            HUDSettingRow(
                label: .playerSubtitlesBrightness,
                value: "",
                detail: brightnessSummary,
                systemImage: "sun.max"
            ) {
                showBrightnessDialog = true
            }
            .focused($focusedOption, equals: .brightness)
            .id(Option.brightness)
        }
    }

    private var delayText: String {
        HUDPickerOptions.delayLabel(viewModel.settings.subtitleSyncMs)
    }
}

/// Only the track picker grows with the number of languages. Opening it
/// resolves the current inventory again after downloads or track changes.
struct HUDSubtitleTrackPicker: View {
    enum Kind { case primary, secondary }
    private enum Choice: Hashable { case off, track(Int64) }

    let viewModel: PlayerViewModel
    let kind: Kind
    let onClose: () -> Void
    @FocusState private var focus: Choice?
    @Environment(\.locale) private var locale

    private var tracks: [PlayerTrack] {
        switch kind {
        case .primary: viewModel.orderedSubtitleTracks
        case .secondary: viewModel.availableSecondarySubtitleTracks.filter { $0.trackId != viewModel.selectedSubtitleId }
        }
    }

    private func selected(in tracks: [PlayerTrack]) -> Choice {
        let id = kind == .primary ? viewModel.selectedSubtitleId : viewModel.selectedSecondarySubtitleId
        guard let track = tracks.first(where: { $0.trackId == id && !$0.hasUnsupportedFormat }) else { return .off }
        return .track(track.trackId)
    }

    var body: some View {
        let tracks = self.tracks
        let selected = selected(in: tracks)
        HUDMenuList {
            HUDPaneColumn(kind == .primary ? .optionsTabSubtitles : .playerTracksSecondarySubtitles) {
                VStack(spacing: 2) {
                    HUDTrackRow(
                        name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
                        attributes: nil, isSelected: selected == .off
                    ) {
                        if kind == .primary { viewModel.disableSubtitles() }
                        else { viewModel.disableSecondarySubtitles() }
                        viewModel.closeHUD()
                    }
                    .focused($focus, equals: .off)
                    ForEach(tracks) { track in
                        HUDTrackRow(
                            name: track.primaryLabel, attributes: attributes(for: track),
                            isSelected: selected == .track(track.trackId),
                            isDisabled: track.hasUnsupportedFormat
                        ) {
                            if kind == .primary { viewModel.selectSubtitle(track) }
                            else { viewModel.selectSecondarySubtitle(track) }
                            viewModel.closeHUD()
                        }
                        .focused($focus, equals: .track(track.trackId))
                    }
                }
            }
        }
        .defaultFocus($focus, selected)
        .modifier(HUDPaneEntry { focus = selected })
        .onExitCommand(perform: onClose)
    }

    private func attributes(for track: PlayerTrack) -> String? {
        let status = track.hasUnsupportedFormat ? PlayerTrack.unsupportedFormatLabel
            : (kind == .primary ? viewModel.subtitleSyncStatus(for: track) : nil)
        let parts = [track.attributesLabel, status].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
#endif
