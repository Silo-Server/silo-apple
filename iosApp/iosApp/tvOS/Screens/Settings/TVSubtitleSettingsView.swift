#if os(tvOS)
import SwiftUI

/// The Subtitles pane's controls. Their live preview stays docked in the right
/// column of `TVSettingsView`, so every change shows without scrolling back up.
struct TVSubtitleSettingsPane: View {
    @Bindable var viewModel: SettingsViewModel
    @Binding var previewRange: SubtitleDynamicRange
    /// Where the player would draw a line.
    let previewMeasurement: SubtitleStackMeasurement
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPicker: (TVSettingsPickerRequest) -> Void
    let presentResetConfirmation: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            tracksSection
            appearanceSection

            if !viewModel.subtitleMatchesSystemAppearance {
                if viewModel.offersSubtitleBrightness {
                    brightnessSection
                }
                scopeAndResetSection
            }
        }
    }

    // MARK: - Tracks (profile-backed)

    @ViewBuilder
    private var tracksSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderProfile)

        pickerRow(
            .settingsControlLanguage,
            focus: .top,
            selection: Binding(
                get: { viewModel.prefs.subtitleLanguage },
                set: { value in Task { await viewModel.prefs.setSubtitleLanguage(value) } }
            )
        ) {
            TVSettingsOptions.subtitleLanguage(viewModel.subtitleLanguageOptions, language: AppLanguage.language(of: locale))
        }
        .disabled(tracksDisabled)
        .opacity(tracksDisabled ? 0.45 : 1)

        TVSettingsSegmentedCycleRow(
            title: .settingsControlBehavior,
            options: subtitleModeOptions,
            selection: SubtitleMode(rawValue: viewModel.prefs.subtitleMode) ?? .auto
        ) { mode in
            Task { await viewModel.prefs.setSubtitleMode(mode.rawValue) }
        }
        .focused(detailFocus, equals: .subtitleBehavior)
        .disabled(tracksDisabled)
        .opacity(tracksDisabled ? 0.45 : 1)

        TVSettingsToggleRow(
            title: .settingsControlForced,
            isOn: viewModel.prefs.showForcedSubtitles == "on"
        ) {
            Task { await viewModel.prefs.setShowForcedSubtitles(viewModel.prefs.showForcedSubtitles != "on") }
        }
        .focused(detailFocus, equals: .subtitleForced)
        .disabled(tracksDisabled)
        .opacity(tracksDisabled ? 0.45 : 1)

        if viewModel.prefs.serverUpgradeRequired {
            TVSettingsWarningFooter(ProfilePrefsEditor.serverUpgradeMessage)
        } else if let overrideMessage = viewModel.prefs.subtitleProfileOverrideMessage,
                  !viewModel.subtitleMatchesSystemAppearance {
            TVSettingsFooter(.settingsSubtitlesOverrideActive(AppLanguage.string(overrideMessage, locale: locale)))
        }

        if let state = viewModel.prefs.saveState,
           !(viewModel.prefs.serverUpgradeRequired && state == .serverUpgradeRequired) {
            switch state {
            case .failed(let err):
                TVSettingsWarningFooter(.settingsSubtitlesSaveFailed(AppLanguage.string(err, locale: locale)))
            case .serverUpgradeRequired:
                TVSettingsWarningFooter(ProfilePrefsEditor.serverUpgradeMessage)
            case .saving, .saved, .held:
                EmptyView()
            }
        }

        if viewModel.prefs.hasHeldChanges {
            TVHeldSettingChangesRows(
                retry: { await viewModel.prefs.retryHeldChanges() },
                discard: { await viewModel.prefs.discardHeldChanges() }
            )
        }
    }

    private var tracksDisabled: Bool {
        viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance
    }

    // MARK: - Appearance

    @ViewBuilder
    private var appearanceSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderAppearance)

        TVSettingsToggleRow(
            title: .settingsSubtitlesUseSystemCaptions,
            isOn: viewModel.subtitleMatchesSystemAppearance
        ) {
            viewModel.setSubtitleMatchesSystemAppearance(!viewModel.subtitleMatchesSystemAppearance)
        }
        .focused(detailFocus, equals: .subtitleUseDeviceSettings)

        if !viewModel.subtitleMatchesSystemAppearance {
            pickerRow(
                .settingsSubtitlesFontSize,
                focus: .subtitleFontSize,
                selection: appearanceEnumBinding(\.fontSize)
            ) { TVSettingsOptions.subtitleSize }

            pickerRow(
                .settingsSubtitlesFontFamily,
                focus: .subtitleFontFamily,
                selection: appearanceEnumBinding(\.fontFamily)
            ) { TVSettingsOptions.fontFamily }

            TVSettingsSwatchRow(
                title: .settingsSubtitlesFontColor,
                colors: SubtitleAppearance.fontColors,
                selectedHex: viewModel.subtitleAppearance.fontColor
            ) {
                presentPicker(TVSettingsPickerRequest(
                    title: .settingsSubtitlesFontColor,
                    options: TVSettingsOptions.colorOptions(
                        SubtitleAppearance.fontColors,
                        including: viewModel.subtitleAppearance.fontColor
                    ),
                    selection: appearanceStringBinding(\.fontColor)
                ))
            }
            .focused(detailFocus, equals: .subtitleFontColor)

            if viewModel.offersSubtitleTextOpacity {
                TVSettingsMeterRow(
                    title: .settingsSubtitlesTextOpacity,
                    value: viewModel.subtitleAppearance.textOpacity,
                    range: 1...100
                ) {
                    presentPicker(TVSettingsPickerRequest(
                        title: .settingsSubtitlesTextOpacity,
                        options: TVSettingsOptions.textOpacity(current: viewModel.subtitleAppearance.textOpacity),
                        selection: textOpacityBinding
                    ))
                }
                .focused(detailFocus, equals: .subtitleTextOpacity)
            }

            pickerRow(
                .settingsSubtitlesBackgroundStyle,
                focus: .subtitleBackgroundStyle,
                selection: backgroundStyleBinding
            ) {
                SubtitleBackgroundStylePreset.selectableCases.map {
                    TVSettingsOption(id: $0.rawValue, label: $0.labelResource)
                }
            }

            if viewModel.subtitleAppearance.backgroundStyle == .box {
                TVSettingsMeterRow(
                    title: .settingsSubtitlesBackgroundOpacity,
                    value: viewModel.subtitleAppearance.backgroundOpacity,
                    range: 0...100
                ) {
                    presentPicker(TVSettingsPickerRequest(
                        title: .settingsSubtitlesBackgroundOpacity,
                        options: TVSettingsOptions.backgroundOpacity(current: viewModel.subtitleAppearance.backgroundOpacity),
                        selection: backgroundOpacityBinding
                    ))
                }
                .focused(detailFocus, equals: .subtitleBackgroundOpacity)

                TVSettingsSwatchRow(
                    title: .settingsSubtitlesBackgroundColor,
                    colors: SubtitleAppearance.backgroundColors,
                    selectedHex: viewModel.subtitleAppearance.backgroundColor
                ) {
                    presentPicker(TVSettingsPickerRequest(
                        title: .settingsSubtitlesBackgroundColor,
                        options: TVSettingsOptions.colorOptions(
                            SubtitleAppearance.backgroundColors,
                            including: viewModel.subtitleAppearance.backgroundColor
                        ),
                        selection: backgroundColorBinding
                    ))
                }
                .focused(detailFocus, equals: .subtitleBackgroundColor)
            }

            TVSettingsToggleRow(
                title: .settingsSubtitlesTextOutline,
                isOn: viewModel.subtitleAppearance.hasOutline
            ) {
                var next = viewModel.subtitleAppearance
                next.hasOutline.toggle()
                Task { await viewModel.setSubtitleAppearance(next) }
            }
            .focused(detailFocus, equals: .subtitleTextOutline)

            if viewModel.subtitleAppearance.hasOutline {
                TVSettingsSwatchRow(
                    title: .settingsSubtitlesOutlineColor,
                    colors: SubtitleAppearance.outlineColors,
                    selectedHex: viewModel.subtitleAppearance.textOutlineColor
                ) {
                    presentPicker(TVSettingsPickerRequest(
                        title: .settingsSubtitlesOutlineColor,
                        options: TVSettingsOptions.colorOptions(
                            SubtitleAppearance.outlineColors,
                            including: viewModel.subtitleAppearance.textOutlineColor
                        ),
                        selection: appearanceStringBinding(\.textOutlineColor)
                    ))
                }
                .focused(detailFocus, equals: .subtitleOutlineColor)
            }

            TVSettingsSegmentedCycleRow(
                title: .settingsSubtitlesPosition,
                options: SubtitlePositionPreset.allCases.map {
                    TVSegmentedOption(id: Optional($0), label: $0.labelResource)
                },
                selection: viewModel.chosenSubtitlePreset,
                unselectedLabel: .playerSubtitlesMoveMoved
            ) { preset in
                guard let preset else { return }
                Task { await viewModel.setSubtitlePreset(preset) }
            }
            .focused(detailFocus, equals: .subtitlePosition)

            if viewModel.offersSubtitlePlace {
                placeRows
                resetPlaceRow
            }
        }
    }

    /// This device's place for the text, over the preset.
    @ViewBuilder
    private var placeRows: some View {
        let placement = viewModel.subtitlePlacement
        let height = previewMeasurement.height(of: placement)
        pickerRow(
            .playerSubtitlesMoveHeight,
            focus: .subtitleHeight,
            value: LocaleFormat.integer(height),
            selection: placeBinding(value: height) { value in
                guard let height = previewMeasurement.height(steppingTo: value, from: viewModel.subtitlePlacement) else { return }
                viewModel.updateSubtitlePlace { $0.y = height }
            }
        ) {
            TVSettingsOptions.steps(SubtitlePlace.yRange) { LocaleFormat.integer($0) }
        }
        .disabled(!previewMeasurement.hasTravel)

        pickerRow(
            .playerSubtitlesMoveHorizontal,
            focus: .subtitleShift,
            value: SubtitlePlacement.shiftLabel(placement.shift),
            selection: placeBinding(value: placement.shift) { value in
                viewModel.updateSubtitlePlace { $0.x = value }
            }
        ) {
            TVSettingsOptions.steps(SubtitlePlace.xRange, label: SubtitlePlacement.shiftLabel)
        }
    }

    private var resetPlaceRow: some View {
        Button {
            viewModel.resetSubtitlePlace()
        } label: {
            HStack(spacing: 16) {
                Text(.playerSubtitlesMoveReset)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .subtitleResetPosition)
    }

    private func placeBinding(value: Int, set: @escaping (Int) -> Void) -> Binding<String> {
        Binding(get: { String(value) }, set: { Int($0).map(set) })
    }

    // MARK: - Brightness (rev 32+)

    @ViewBuilder
    private var brightnessSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderBrightness)

        brightnessRow(.settingsSubtitlesBrightnessSdr, range: .sdr, focus: .subtitleBrightnessSdr)
        brightnessRow(.settingsSubtitlesBrightnessHdr, range: .hdr, focus: .subtitleBrightnessHdr)
        brightnessRow(.settingsSubtitlesBrightnessDolbyVision, range: .dolbyVision, focus: .subtitleBrightnessDolbyVision)
    }

    private func brightnessRow(
        _ title: LocalizedStringResource,
        range: SubtitleDynamicRange,
        focus: TVSettingsDetailFocus
    ) -> some View {
        TVSettingsMeterRow(
            title: title,
            value: viewModel.subtitleBrightness[range],
            range: SubtitleBrightness.minPercent...SubtitleBrightness.maxPercent
        ) {
            previewRange = range
            presentPicker(TVSettingsPickerRequest(
                title: title,
                options: TVSettingsOptions.brightness(current: viewModel.subtitleBrightness[range]),
                selection: brightnessBinding(for: range)
            ))
        }
        .focused(detailFocus, equals: focus)
    }

    // MARK: - Unified Device Scope & Reset

    @ViewBuilder
    private var scopeAndResetSection: some View {
        TVSettingsToggleRow(
            title: .settingsSubtitlesThisDeviceOnly,
            isOn: viewModel.subtitleUsesDeviceOverride
        ) {
            let next = !viewModel.subtitleUsesDeviceOverride
            Task { await viewModel.setUnifiedSubtitleDeviceOverrideEnabled(next) }
        }
        .focused(detailFocus, equals: .subtitleThisDeviceOnly)
        .padding(.top, 14)

        Button(action: presentResetConfirmation) {
            HStack(spacing: 16) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 21, weight: .medium))
                Text(.settingsSubtitlesResetStyle)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
        .focused(detailFocus, equals: .subtitleResetStyle)
    }

    // MARK: - Pickers & Bindings

    private var subtitleModeOptions: [TVSegmentedOption<SubtitleMode>] {
        [
            .init(id: .off, label: .optionsOff),
            .init(id: .auto, label: .optionsAuto),
            .init(id: .always, label: .diagnosticsCrashReportsAlways),
        ]
    }

    /// Pass `value` where building a long list only for its label is a waste.
    private func pickerRow(
        _ title: LocalizedStringResource,
        focus: TVSettingsDetailFocus,
        value: String? = nil,
        selection: Binding<String>,
        options: @escaping () -> [TVSettingsOption]
    ) -> some View {
        TVSettingsPickerRow(
            title: title,
            value: value.map { .verbatim($0) } ?? TVSettingsOptions.label(for: selection.wrappedValue, in: options())
        ) {
            presentPicker(TVSettingsPickerRequest(
                title: title,
                options: options(),
                selection: selection,
                subtitlePreviewAppearance: focus == .subtitleFontFamily ? viewModel.subtitleAppearance : nil
            ))
        }
        .focused(detailFocus, equals: focus)
    }

    private var backgroundStyleBinding: Binding<String> {
        Binding(
            get: { viewModel.subtitleAppearance.backgroundStyle.rawValue },
            set: { rawValue in
                guard let style = SubtitleBackgroundStylePreset(rawValue: rawValue) else { return }
                var next = viewModel.subtitleAppearance
                next.backgroundStyle = style
                if style == .box && next.backgroundOpacity == 0 {
                    next.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                }
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private var textOpacityBinding: Binding<String> {
        Binding(
            get: { String(viewModel.subtitleAppearance.textOpacity) },
            set: { value in
                guard let opacity = Int(value) else { return }
                var next = viewModel.subtitleAppearance
                next.textOpacity = opacity
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private var backgroundOpacityBinding: Binding<String> {
        Binding(
            get: { String(viewModel.subtitleAppearance.backgroundOpacity) },
            set: { value in
                guard let opacity = Int(value) else { return }
                var next = viewModel.subtitleAppearance
                next.backgroundOpacity = opacity
                if opacity > 0 {
                    next.backgroundStyle = .box
                }
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private var backgroundColorBinding: Binding<String> {
        Binding(
            get: { viewModel.subtitleAppearance.backgroundColor.lowercased() },
            set: { value in
                var next = viewModel.subtitleAppearance
                next.backgroundColor = value
                next.backgroundStyle = .box
                if next.backgroundOpacity == 0 {
                    next.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                }
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private func appearanceStringBinding(_ keyPath: WritableKeyPath<SubtitleAppearance, String>) -> Binding<String> {
        Binding(
            get: { viewModel.subtitleAppearance[keyPath: keyPath].lowercased() },
            set: { value in
                var next = viewModel.subtitleAppearance
                next[keyPath: keyPath] = value
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private func appearanceEnumBinding<Value>(
        _ keyPath: WritableKeyPath<SubtitleAppearance, Value>
    ) -> Binding<String> where Value: RawRepresentable, Value.RawValue == String {
        Binding(
            get: { viewModel.subtitleAppearance[keyPath: keyPath].rawValue },
            set: { rawValue in
                guard let value = Value(rawValue: rawValue) else { return }
                var next = viewModel.subtitleAppearance
                next[keyPath: keyPath] = value
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private func brightnessBinding(for range: SubtitleDynamicRange) -> Binding<String> {
        Binding(
            get: { String(viewModel.subtitleBrightness[range]) },
            set: { rawValue in
                guard let percent = Int(rawValue) else { return }
                previewRange = range
                viewModel.updateSubtitleBrightness { $0[range] = percent }
            }
        )
    }
}

// MARK: - Docked Live Subtitle Preview (Right Column on tvOS)

/// Passive, non-focusable cinema preview docked beside the tvOS Subtitle
/// controls so every style and brightness edit updates live on screen.
struct TVDockedSubtitlePreviewCard: View {
    let appearance: SubtitleAppearance
    let offersBrightness: Bool
    let brightnessPercent: Int
    let previewRange: SubtitleDynamicRange
    let isLowLegibility: Bool
    let usesSystemCaptions: Bool
    let placement: SubtitlePlacement
    let measurement: SubtitleStackMeasurement

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            ZStack(alignment: .top) {
                ZStack {
                    cinemaBackdrop
                    TVSettingsSubtitlePreview(
                        appearance: appearance,
                        brightnessPercent: brightnessPercent,
                        height: 230,
                        showsBackdrop: false,
                        placement: placement,
                        measurement: measurement
                    )
                }
                .frame(height: 230)
                .clipped()

                HStack(spacing: 8) {
                    rangeIndicator
                    Spacer(minLength: 8)
                    if offersBrightness {
                        Text(verbatim: LocaleFormat.percent(brightnessPercent))
                            .font(.system(size: 16, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                            }
                    }
                }
                .padding(14)
            }
            .clipShape(cardShape)
            .overlay {
                cardShape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.5), radius: 22, y: 10)

            if usesSystemCaptions {
                Text(.settingsSubtitlesFollowsSystemAppearanceAppleTv)
                    .font(.system(size: 17))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            } else if isLowLegibility {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.siloSettingsDanger)
                    Text(.settingsSubtitlesLowLegibility)
                        .font(.system(size: 17))
                        .foregroundStyle(Color.siloSettingsDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private var rangeIndicator: some View {
        HStack(spacing: 4) {
            ForEach(SubtitleDynamicRange.allCases) { range in
                let isSelected = range == previewRange
                Text(chipLabel(for: range))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.siloSettingsCanvas : Color.siloSettingsTextPrimary.opacity(0.72))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.white.opacity(0.94))
                        }
                    }
            }
        }
        .padding(3)
        .background(Color.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
    }

    private func chipLabel(for range: SubtitleDynamicRange) -> LocalizedStringResource {
        switch range {
        case .sdr: return .settingsSubtitlesPreviewSdr
        case .hdr: return .settingsSubtitlesPreviewHdr
        case .dolbyVision: return .settingsSubtitlesPreviewDolbyVision
        }
    }

    private var cinemaBackdrop: some View {
        let colors: [Color] = switch previewRange {
        case .sdr:
            [Color(red: 0.18, green: 0.21, blue: 0.27), Color(red: 0.05, green: 0.06, blue: 0.09)]
        case .hdr:
            [Color(red: 0.26, green: 0.30, blue: 0.38), Color(red: 0.04, green: 0.05, blue: 0.08)]
        case .dolbyVision:
            [Color(red: 0.28, green: 0.22, blue: 0.36), Color(red: 0.03, green: 0.03, blue: 0.06)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
#endif
