#if os(tvOS)
import SwiftUI

// MARK: - Video pane

/// Picture and playback controls: what the video looks like on the left, how
/// it plays on the right. Multi-option settings open the shared picker
/// dialog; booleans toggle in place. Focus movement between rows and across
/// the two columns is native. Subtitle timing lives in the Subtitles pane.
struct HUDVideoPane: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    /// Identity for the picker-backed rows, used only to restore focus after
    /// the dialog closes.
    private enum Field: Hashable {
        case quality
        case speed
        case aspect
        case sleepTimer
    }

    var body: some View {
        ZStack {
            HStack(alignment: .top, spacing: 48) {
                HUDPaneColumn(.playerHudPicture) {
                    VStack(spacing: 2) {
                        if viewModel.hasQualityChoice {
                            HUDSettingRow(label: .optionsQuality, value: qualityValue) {
                                // The row stays focusable (disabling a focused
                                // row would move focus); it reads "Switching..."
                                // and opens nothing until the switch lands.
                                guard !viewModel.isQualitySwitching else { return }
                                presentPicker(
                                    for: .quality,
                                    HUDPickerPresentation(
                                        title: .optionsQuality,
                                        options: qualityOptions,
                                        // No row is checked while a fixed saved
                                        // resolution sets the quality.
                                        selection: viewModel.highlightedQualityOptionId ?? "",
                                        onSelect: { viewModel.switchQuality($0) }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .quality)
                        }

                        HUDSettingRow(label: .playerHudAspect, value: viewModel.settings.videoGravity.label) {
                            presentPicker(
                                for: .aspect,
                                HUDPickerPresentation(
                                    title: .playerHudAspect,
                                    options: Self.aspectOptions,
                                    selection: viewModel.settings.videoGravity.rawValue,
                                    onSelect: { value in
                                        if let gravity = VideoGravity(rawValue: value) {
                                            viewModel.setVideoGravity(gravity)
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .aspect)
                    }
                }
                .focusSection()

                HUDPaneColumn(.playerHudPlayback) {
                    VStack(spacing: 2) {
                        // A Watch Party sets the speed and what plays next
                        // for the room. The sleep timer stays: it is this
                        // viewer's own, and at zero it leaves the party.
                        if !viewModel.isWatchPartyPlayback {
                            HUDSettingRow(label: .playerSettingsSpeed, value: Self.speedLabel(viewModel.settings.playbackSpeed)) {
                                presentPicker(
                                    for: .speed,
                                    HUDPickerPresentation(
                                        title: .playerHudPickerPlaybackSpeed,
                                        options: Self.speedOptions,
                                        selection: speedID(PlaybackSpeedOptions.nearest(to: viewModel.settings.playbackSpeed)),
                                        onSelect: { value in
                                            if let speed = Double(value) {
                                                viewModel.setPlaybackSpeed(speed)
                                            }
                                        }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .speed)

                            HUDToggleRow(label: .optionsAutoplayNext, isOn: viewModel.settings.autoPlayNextEpisode) {
                                viewModel.settings.setAutoPlayNextEpisode($0)
                            }
                        }

                        HUDSleepTimerRow(timer: viewModel.sleepTimer) {
                            presentPicker(
                                for: .sleepTimer,
                                HUDPickerPresentation(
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
                            )
                        }
                        .focused($focusedField, equals: .sleepTimer)
                    }
                }
                .focusSection()
            }
            .disabled(activePicker != nil)
            .opacity(activePicker != nil ? 0.28 : 1)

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
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
    }

    private var qualityValue: String {
        if viewModel.isQualitySwitching {
            return AppLanguage.string(.playerHudQualitySwitching, locale: locale)
        }
        if let error = viewModel.qualitySwitchError, !error.isEmpty {
            return error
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

    private func presentPicker(for field: Field, _ presentation: HUDPickerPresentation) {
        pickerReturnField = field
        activePicker = presentation
    }

    private func closePicker() {
        let field = pickerReturnField
        activePicker = nil
        if let field {
            focusedField = field
        }
    }

    private func speedID(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// "1.0×", "1.25×", in the app's language ("1,25×").
    private static func speedLabel(_ value: Double) -> String {
        LocaleFormat.decimal(value, fractionDigits: value == 1.0 ? 1 : 2) + "×"
    }

    /// Computed on each read, so the labels follow the app's language. The
    /// ids stay "1.25" in every language.
    private static var speedOptions: [HUDDropdownOption] {
        PlaybackSpeedOptions.all.map { value in
            HUDDropdownOption(id: String(format: "%.2f", value), label: speedLabel(value))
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
