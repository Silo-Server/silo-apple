#if os(tvOS)
import SwiftUI

// MARK: - Video pane

struct HUDVideoPane: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    @State private var activePicker: HUDPickerPresentation<Field>?
    @State private var showStats = false
    @State private var showingDevices = false
    @FocusState private var focusedField: Field?

    /// Restore the presenting row after a picker or Stats closes.
    enum Field: Hashable {
        case detail(TVPlaybackDetail)
        case quality
        case speed
        case aspect
        case sleepTimer
        case stats
        case devices
    }

    private var firstField: Field {
        viewModel.chapters.isEmpty ? .detail(.info) : .detail(.chapters)
    }

    var body: some View {
        HUDMenuList {
            VStack(spacing: 2) {
                if !viewModel.chapters.isEmpty {
                    HUDSettingRow(label: .optionsTabChapters, value: "", systemImage: "rectangle.stack") {
                        viewModel.tvPlaybackDetail = .chapters
                    }
                    .focused($focusedField, equals: .detail(.chapters))
                }
                HUDSettingRow(label: .optionsTabInfo, value: "", systemImage: "info.circle") {
                    viewModel.tvPlaybackDetail = .info
                }
                .focused($focusedField, equals: .detail(.info))
            }

            HUDPaneColumn(.playerHudPicture) {
                VStack(spacing: 2) {
                    if viewModel.hasQualityChoice {
                        HUDSettingRow(label: .optionsQuality, value: qualityValue) {
                            // The row stays focusable (disabling a focused
                            // row would move focus); it reads "Switching..."
                            // and opens nothing until the switch lands.
                            guard !viewModel.isQualitySwitching else { return }
                            activePicker = HUDPickerPresentation(
                                returnField: .quality,
                                title: .optionsQuality,
                                options: qualityOptions,
                                // No row is checked while a fixed saved
                                // resolution sets the quality.
                                selection: viewModel.highlightedQualityOptionId ?? "",
                                onSelect: { viewModel.switchQuality($0) }
                            )
                        }
                        .focused($focusedField, equals: .quality)
                        .accessibilityHint(Text(verbatim: viewModel.qualitySwitchError ?? ""))
                        if let error = viewModel.qualitySwitchError {
                            Text(error)
                                .font(.system(size: 20))
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 14)
                        }
                    }

                    HUDSettingRow(label: .playerHudAspect, value: viewModel.settings.videoGravity.label) {
                        activePicker = HUDPickerPresentation(
                            returnField: .aspect,
                            title: .playerHudAspect,
                            options: Self.aspectOptions,
                            selection: viewModel.settings.videoGravity.rawValue,
                            onSelect: { value in
                                if let gravity = VideoGravity(rawValue: value) {
                                    viewModel.setVideoGravity(gravity)
                                }
                            }
                        )
                    }
                    .focused($focusedField, equals: .aspect)
                }
            }

            HUDPaneColumn(.playerHudPlayback) {
                VStack(spacing: 2) {
                    // A Watch Party sets the speed and what plays next
                    // for the room. The sleep timer stays: it is this
                    // viewer's own, and at zero it leaves the party.
                    if !viewModel.isWatchPartyPlayback {
                        if viewModel.remoteSessionReady,
                           SiloRemoteDevices.shared.snapshot?.local?.sessionId == viewModel.currentRemoteSessionId {
                            HUDSettingRow(label: .remoteDevicesTitle, value: "", systemImage: "rectangle.on.rectangle") {
                                showingDevices = true
                            }
                            .focused($focusedField, equals: .devices)
                        }
                        HUDSettingRow(label: .playerSettingsSpeed, value: PlaybackSpeedOptions.label(viewModel.effectivePlaybackSpeed)) {
                            activePicker = HUDPickerPresentation(
                                returnField: .speed,
                                title: .playerHudPickerPlaybackSpeed,
                                options: speedOptions,
                                selection: speedID(viewModel.effectivePlaybackSpeed),
                                onSelect: { value in
                                    if let speed = Double(value) {
                                        viewModel.setPlaybackSpeed(speed)
                                    }
                                }
                            )
                        }
                        .focused($focusedField, equals: .speed)

                        // Hidden while Show Next Up Off keeps anything from playing on.
                        if viewModel.nextUpOffersAutoPlay {
                            HUDToggleRow(label: .optionsAutoplayNext, isOn: viewModel.settings.autoPlayNextEpisode) {
                                viewModel.settings.setAutoPlayNextEpisode($0)
                            }
                        }
                    }

                    HUDSleepTimerRow(timer: viewModel.sleepTimer) {
                        activePicker = HUDPickerPresentation(
                            returnField: .sleepTimer,
                            title: .playerSleepTimerPickerTitle,
                            options: sleepTimerOptions,
                            selection: String(viewModel.sleepTimer.selectedDurationOption),
                            onSelect: { value in
                                // Off is 0, which cancels.
                                if let minutes = Int(value) {
                                    viewModel.sleepTimer.start(minutes: minutes)
                                }
                            }
                        )
                    }
                    .focused($focusedField, equals: .sleepTimer)

                    HUDSettingRow(label: .optionsTabStats, value: "", systemImage: "chart.bar") {
                        showStats = true
                    }
                    .focused($focusedField, equals: .stats)
                }
            }
        }
        .defaultFocus($focusedField, firstField)
        .modifier(HUDPaneEntry {
            guard activePicker == nil, !showStats else { return }
            focusedField = firstField
        })
        .onChange(of: viewModel.tvPlaybackDetail) { old, new in
            guard let old, new == nil, viewModel.isHUDPresented else { return }
            restoreFocus(old == .chapters && viewModel.chapters.isEmpty ? firstField : .detail(old))
        }
        .sheet(isPresented: $showingDevices, onDismiss: { focusedField = .devices }) {
            SiloRemoteDevicesView(preferredSession: viewModel.currentRemoteSessionId)
        }
        .disabled(activePicker != nil || showStats)
        .opacity(activePicker != nil || showStats ? 0 : 1)
        .overlay(alignment: .bottomTrailing) {
            if showStats {
                HUDStatsPane(stats: viewModel.playbackStats)
                    .padding(28)
                    .frame(width: 1040)
                    .tvPlayerGlassPanel()
                    .onExitCommand {
                        showStats = false
                        restoreFocus(.stats)
                    }
            } else if let activePicker {
                HUDPickerDialog(presentation: activePicker, onClose: closePicker) {
                    // A refused switch leaves its error on the Quality row.
                    // That error can outlive the picker that produced it.
                    if activePicker.returnField == .quality, viewModel.qualitySwitchError != nil {
                        closePicker()
                    } else {
                        viewModel.closeHUD()
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onDisappear {
                    // The picker covers the return row until its transition ends.
                    if viewModel.isHUDPresented { restoreFocus(activePicker.returnField) }
                }
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
    }

    private var qualityValue: String {
        if viewModel.isQualitySwitching {
            return AppLanguage.string(.playerHudQualitySwitching, locale: locale)
        }
        // A local Settings rung's bitrate is not the session's, so the
        // fallback names the preference without one.
        return viewModel.activeQualityOption?.labelWithBitrate
            ?? ApplePlaybackQuality.displayName(for: viewModel.activeQualityId)
    }

    private var qualityOptions: [HUDDropdownOption] {
        viewModel.qualityOptions.map { .init(id: $0.id, label: $0.labelWithBitrate) }
    }

    /// Computed on each read, so the labels follow the app's language.
    private var sleepTimerOptions: [HUDDropdownOption] {
        SleepTimer.durationOptions.map { minutes in
            HUDDropdownOption(
                id: String(minutes),
                label: AppLanguage.string(SleepTimer.durationLabel(minutes: minutes), locale: locale)
            )
        }
    }

    private func closePicker() {
        activePicker = nil
    }

    private func restoreFocus(_ field: Field) {
        DispatchQueue.main.async {
            guard !showStats, activePicker == nil else { return }
            focusedField = field == .quality && !viewModel.hasQualityChoice ? .aspect : field
        }
    }

    private func speedID(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// Computed on each read, so the labels follow the app's language. The
    /// ids stay "1.25" in every language.
    private var speedOptions: [HUDDropdownOption] {
        viewModel.playbackSpeedChoices.map { value in
            HUDDropdownOption(id: speedID(value), label: PlaybackSpeedOptions.label(value))
        }
    }

    /// Computed on each read, so the labels follow the app's language.
    private static var aspectOptions: [HUDDropdownOption] {
        VideoGravity.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }
}

/// Reads the timer in its own body, so only this row redraws each second
/// while the countdown runs, not the whole pane.
struct HUDSleepTimerRow: View {
    let timer: SleepTimer
    let action: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        HUDSettingRow(
            label: .playerSleepTimerPickerTitle,
            value: value,
            systemImage: "moon.zzz.fill",
            action: action
        )
    }

    private var value: String {
        timer.isActive
            ? PlayerTimeFormatter.formatCountdown(timer.remainingSeconds, locale: locale)
            : AppLanguage.string(.playerSleepTimerOff, locale: locale)
    }
}
#endif
