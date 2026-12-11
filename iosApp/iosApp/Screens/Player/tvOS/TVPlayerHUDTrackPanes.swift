#if os(tvOS)
import SwiftUI

// MARK: - Audio pane

struct HUDAudioPane: View {
    let viewModel: PlayerViewModel

    var body: some View {
        HStack(alignment: .top, spacing: 48) {
            HUDPaneColumn(.playerHudTracks) {
                ScrollView(showsIndicators: false) {
                    // Keep the complete focus graph mounted so native tvOS
                    // movement and keep-visible scrolling share one owner.
                    VStack(spacing: 2) {
                        ForEach(viewModel.audioTracks) { track in
                            HUDTrackRow(
                                name: track.primaryLabel,
                                attributes: track.attributesLabel,
                                isSelected: viewModel.selectedAudioId == track.trackId
                            ) {
                                viewModel.selectAudio(track)
                            }
                        }
                    }
                }
            }
            .focusSection()
        }
    }
}

// MARK: - Subtitles pane

struct HUDSubtitlesPane: View {
    let viewModel: PlayerViewModel
    @Binding var overlayActive: Bool
    @Binding var showSubtitleSearchMenu: Bool
    @Binding var showAITranslateMenu: Bool
    @State private var showAppearanceDialog = false
    @State private var showBrightnessDialog = false
    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Option?
    @FocusState private var focusedOption: Option?
    @FocusState private var entryTrackFocused: Bool
    @Environment(\.locale) private var locale

    /// Identity for the options-column rows, used only to restore focus when
    /// a picker dialog, the appearance dialog, or the AI/search menu closes.
    private enum Option: Hashable {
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
        showAppearanceDialog || showBrightnessDialog || activePicker != nil || showAITranslateMenu
            || showSubtitleSearchMenu
    }

    var body: some View {
        ZStack {
            HStack(alignment: .top, spacing: 58) {
                HUDPaneColumn(.playerHudTracks) { trackRows }
                    .frame(width: 470, alignment: .topLeading)
                    .focusSection()
                optionRows
                    .frame(width: 440, alignment: .topLeading)
                    .focusSection()
            }
            // The Subtitles pill is geometrically closest to the Options
            // column. Explicitly route Down into the leftmost Tracks column
            // so entering this pane is consistent with the other track panes.
            .defaultFocus($entryTrackFocused, true, priority: .userInitiated)
            .disabled(hasPresentedOverlay)
            .opacity(hasPresentedOverlay ? 0.28 : 1)

            if showAppearanceDialog {
                TVSubtitleAppearanceDialog(
                    viewModel: viewModel,
                    onClose: closeAppearanceDialog
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if showBrightnessDialog {
                TVSubtitleBrightnessDialog(
                    viewModel: viewModel,
                    onClose: closeBrightnessDialog
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if let activePicker {
                HUDPickerDialog(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    onSelect: activePicker.onSelect,
                    onClose: closePicker
                )
            }

        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAppearanceDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showBrightnessDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAITranslateMenu)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showSubtitleSearchMenu)
        // The HUD rail selects panes on focus. Keep it out of the focus graph
        // while a dialog replaces its rows during search or other actions.
        .onChange(of: hasPresentedOverlay, initial: true) { _, presented in
            overlayActive = presented
        }
        .onDisappear { overlayActive = false }
        .onAppear { viewModel.refreshSubtitleSync() }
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
                entryTrackFocused = true
            }
        }
        .onChange(of: showSubtitleSearchMenu) { _, presented in
            if !presented {
                // Restore after the HUD becomes visible and focusable again.
                DispatchQueue.main.async {
                    guard !showSubtitleSearchMenu else { return }
                    restoreSubtitleSearchFocus()
                }
            }
        }
        .onChange(of: showAITranslateMenu) { _, presented in
            if !presented {
                DispatchQueue.main.async {
                    guard !showAITranslateMenu else { return }
                    if aiSubtitlesAvailable {
                        focusedOption = .translate
                    } else {
                        entryTrackFocused = true
                    }
                }
            }
        }
    }

    /// Restore focus to the "Search Subtitles…" row — unless the provider
    /// probe answered "unavailable" while the menu was open, which removes
    /// that row.
    /// Returning focus to an unreachable target would leave the pane with
    /// nothing focused, so fall back to the Tracks column's "Off" row, which
    /// is always present (docs/tvos-focus.md).
    private func restoreSubtitleSearchFocus() {
        if viewModel.subtitleSearchEnabled {
            focusedOption = .search
        } else {
            entryTrackFocused = true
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

    private func presentPicker(for option: Option, _ presentation: HUDPickerPresentation) {
        pickerReturnField = option
        activePicker = presentation
    }

    private func closePicker() {
        let option = pickerReturnField
        activePicker = nil
        if let option {
            focusedOption = option
        }
    }

    private func closeAppearanceDialog() {
        showAppearanceDialog = false
        focusedOption = .appearance
    }

    private func closeBrightnessDialog() {
        showBrightnessDialog = false
        focusedOption = .brightness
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

    @ViewBuilder
    private var trackRows: some View {
        ScrollView(showsIndicators: false) {
            // Eager by design: every native Button stays in one stable focus
            // graph, and the ScrollView performs its own keep-visible motion.
            VStack(alignment: .leading, spacing: 2) {
                HUDTrackRow(
                    name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
                    attributes: nil,
                    isSelected: viewModel.selectedSubtitleId == nil
                ) {
                    viewModel.disableSubtitles()
                }
                .focused($entryTrackFocused)
                ForEach(viewModel.orderedSubtitleTracks) { track in
                    HUDTrackRow(
                        name: track.primaryLabel,
                        attributes: attributes(for: track),
                        isSelected: viewModel.selectedSubtitleId == track.trackId,
                        isDisabled: track.hasUnsupportedFormat
                    ) {
                        viewModel.selectSubtitle(track)
                    }
                }

                if viewModel.supportsSecondarySubtitles,
                   viewModel.selectedSubtitleId != nil,
                   !viewModel.availableSecondarySubtitleTracks.isEmpty {
                    Text(.playerHudSecondaryHeading)
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.top, 20)
                        .padding(.bottom, 4)
                        .padding(.leading, 14)
                    HUDTrackRow(
                        name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
                        attributes: nil,
                        isSelected: viewModel.selectedSecondarySubtitleId == nil
                    ) {
                        viewModel.disableSecondarySubtitles()
                    }
                    ForEach(viewModel.availableSecondarySubtitleTracks) { track in
                        HUDTrackRow(
                            name: track.primaryLabel,
                            attributes: track.attributesLabel,
                            isSelected: viewModel.selectedSecondarySubtitleId == track.trackId,
                            isDisabled: track.trackId == viewModel.selectedSubtitleId
                        ) {
                            viewModel.selectSecondarySubtitle(track)
                        }
                    }
                }
            }
        }
    }

    /// The track's attributes, followed by its sync status when it can be
    /// synced ("Syncing… 40%", "Synced −3.0 s").
    private func attributes(for track: PlayerTrack) -> String? {
        let status = track.hasUnsupportedFormat
            ? PlayerTrack.unsupportedFormatLabel
            : viewModel.subtitleSyncStatus(for: track)
        let parts = [track.attributesLabel, status].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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

    /// The right-hand column, in three groups that each carry their own
    /// heading and appear only when they have a row: getting subtitles,
    /// their timing, and their style. One group per job keeps a row where a
    /// viewer looks for it, whichever capabilities the server offers.
    ///
    /// Scrollable: with every capability present the column outgrows the
    /// fixed panel height; without a ScrollView the last row clips at the
    /// panel edge and focus can't bring it fully into view.
    private var optionRows: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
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
                presentPicker(
                    for: .delay,
                    HUDPickerPresentation(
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
#endif
