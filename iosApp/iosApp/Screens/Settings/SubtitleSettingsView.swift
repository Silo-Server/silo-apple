#if !os(tvOS)
import SwiftUI

/// Subtitle preferences screen with a sticky live preview, inline pill/swatch
/// controls, stepped opacity & dynamic-range brightness controls, and a single
/// unified "This device only" scope toggle.
struct SubtitleSettingsView: View {
    let viewModel: SettingsViewModel
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Which dynamic range's brightness the live preview displays; moves to
    /// whichever brightness stepper the viewer edits or chip they tap.
    @State private var previewRange: SubtitleDynamicRange = .sdr
    @State private var previewMeasurement = SubtitleStackMeasurement()
    @State private var showResetConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if typeSize < .xLarge { pinnedPreviewHeader }

            ScrollView(.vertical) {
                if typeSize >= .xLarge { pinnedPreviewHeader }
                VStack(alignment: .leading, spacing: 18) {
                    if viewModel.prefs.hasHeldChanges {
                        TheatreGlassHeldChangesCard(
                            retry: { await viewModel.prefs.retryHeldChanges() },
                            discard: { await viewModel.prefs.discardHeldChanges() }
                        )
                    }

                    tracksSection
                    appearanceSection

                    if !viewModel.subtitleMatchesSystemAppearance {
                        if viewModel.offersSubtitleBrightness {
                            brightnessSection
                        }

                        if isLowLegibility {
                            TheatreGlassNoticeCard(
                                message: AppLanguage.string(.settingsSubtitlesLowLegibility, locale: locale),
                                systemImage: "exclamationmark.triangle.fill",
                                tint: .siloError
                            )
                        }

                        scopeAndResetSection
                    }
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .background { SettingsBackdrop() }
        .settingsPage(title: .settingsCategorySubtitles)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .alert(
            Text(.settingsSubtitlesResetStyleTitle),
            isPresented: $showResetConfirmation
        ) {
            Button(.settingsSubtitlesResetConfirm, role: .destructive) {
                Task { await viewModel.resetSubtitleStyle() }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(.settingsSubtitlesResetStyleMessage)
        }
        .modifier(SubtitlePlaceFailureAlert())
    }

    // MARK: - Sticky Preview Header

    private var pinnedPreviewHeader: some View {
        VStack(spacing: 0) {
            TheatreGlassSubtitlePreview(
                appearance: viewModel.effectiveSubtitleAppearance,
                offersBrightness: viewModel.offersSubtitleBrightness,
                brightnessPercent: viewModel.effectiveSubtitleBrightness(for: previewRange),
                previewRange: $previewRange,
                placement: viewModel.subtitlePlacement,
                measurement: previewMeasurement
            )
            .frame(maxWidth: 620)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .center)

            Rectangle()
                .fill(Color.siloSettingsDivider)
                .frame(height: 1)
        }
        .background(Color.siloSettingsCanvas.opacity(0.72))
    }

    // MARK: - Tracks (profile-backed)

    private var tracksSection: some View {
        TheatreGlassSection(
            title: .settingsSubtitlesProfile,
            footer: tracksFooter,
            footerColor: tracksFooterColor
        ) {
            TheatreGlassPickerRow(
                title: .settingsControlLanguage,
                value: .verbatim(selectedSubtitleLanguageLabel),
                options: subtitleLanguageChoices,
                selection: Binding(
                    get: { viewModel.prefs.subtitleLanguage },
                    set: { value in Task { await viewModel.prefs.setSubtitleLanguage(value) } }
                )
            )

            TheatreGlassDivider()

            TheatreGlassSegmentedRow(
                title: .settingsControlBehavior,
                options: subtitleModeOptions,
                selection: Binding(
                    get: { SubtitleMode(rawValue: viewModel.prefs.subtitleMode) ?? .auto },
                    set: { mode in Task { await viewModel.prefs.setSubtitleMode(mode.rawValue) } }
                )
            )

            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .settingsControlForced,
                isOn: Binding(
                    get: { viewModel.prefs.showForcedSubtitles == "on" },
                    set: { isOn in Task { await viewModel.prefs.setShowForcedSubtitles(isOn) } }
                )
            )
        }
        .disabled(viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance)
        .opacity((viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance) ? 0.48 : 1)
    }

    private var tracksFooter: LocalizedStringResource? {
        var lines: [String] = []
        if viewModel.prefs.serverUpgradeRequired {
            lines.append(AppLanguage.string(ProfilePrefsEditor.serverUpgradeMessage, locale: locale))
        } else if viewModel.subtitleMatchesSystemAppearance {
            lines.append(AppLanguage.string(.settingsSubtitlesFollowsDevicePrefs, locale: locale))
        } else if let overrideMessage = viewModel.prefs.subtitleProfileOverrideMessage {
            lines.append(AppLanguage.string(
                .settingsSubtitlesOverrideActive(AppLanguage.string(overrideMessage, locale: locale)),
                locale: locale
            ))
        }
        if let state = viewModel.prefs.saveState,
           !(viewModel.prefs.serverUpgradeRequired && state == .serverUpgradeRequired),
           let stateText = saveStateText(state) {
            lines.append(stateText)
        }
        return lines.isEmpty ? nil : .verbatim(lines.joined(separator: "\n"))
    }

    private var tracksFooterColor: Color {
        if viewModel.prefs.serverUpgradeRequired {
            return .siloError
        }
        if let state = viewModel.prefs.saveState {
            switch state {
            case .failed, .serverUpgradeRequired: return .siloError
            case .held: return .siloWarning
            case .saving, .saved: break
            }
        }
        if viewModel.prefs.subtitleProfileOverrideMessage != nil && !viewModel.subtitleMatchesSystemAppearance {
            return .siloWarning
        }
        return .siloSettingsTextTertiary
    }

    // MARK: - Appearance

    private var appearanceSection: some View {
        TheatreGlassSection(
            title: .settingsSubtitlesAppearance,
            footer: viewModel.subtitleMatchesSystemAppearance ? .settingsSubtitlesFollowsSystemAppearance : nil
        ) {
            TheatreGlassToggleRow(
                title: .settingsSubtitlesUseSystemCaptions,
                isOn: Binding(
                    get: { viewModel.subtitleMatchesSystemAppearance },
                    set: { viewModel.setSubtitleMatchesSystemAppearance($0) }
                )
            )

            if !viewModel.subtitleMatchesSystemAppearance {
                TheatreGlassDivider()

                TheatreGlassSegmentedRow(
                    title: .settingsSubtitlesFontSize,
                    options: SubtitleFontSizePreset.allCases.map {
                        TheatreGlassSegmentedOption(id: $0, label: $0.labelResource)
                    },
                    selection: appearanceBinding(\.fontSize)
                )

                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .settingsSubtitlesFontFamily,
                    value: .verbatim(viewModel.subtitleAppearance.fontFamily.label),
                    options: fontFamilyChoices,
                    selection: Binding(
                        get: { viewModel.subtitleAppearance.fontFamily.rawValue },
                        set: { raw in
                            guard let preset = SubtitleFontFamilyPreset(rawValue: raw) else { return }
                            appearanceBinding(\.fontFamily).wrappedValue = preset
                        }
                    )
                )

                TheatreGlassDivider()

                TheatreGlassSwatchRow(
                    title: .settingsSubtitlesFontColor,
                    colors: SubtitleAppearance.fontColors,
                    selection: appearanceBinding(\.fontColor)
                )

                if viewModel.offersSubtitleTextOpacity {
                    TheatreGlassDivider()

                    TheatreGlassPercentStepperRow(
                        title: .settingsSubtitlesTextOpacity,
                        range: 1...100,
                        step: 5,
                        value: viewModel.subtitleAppearance.textOpacity
                    ) { newValue in
                        var next = viewModel.subtitleAppearance
                        guard next.textOpacity != newValue else { return }
                        next.textOpacity = newValue
                        Task { await viewModel.setSubtitleAppearance(next) }
                    }
                }

                TheatreGlassDivider()

                TheatreGlassSegmentedRow(
                    title: .settingsSubtitlesBackgroundStyle,
                    options: SubtitleBackgroundStylePreset.selectableCases.map {
                        TheatreGlassSegmentedOption(id: $0, label: $0.labelResource)
                    },
                    selection: backgroundStyleBinding
                )

                if viewModel.subtitleAppearance.backgroundStyle == .box {
                    TheatreGlassDivider()

                    TheatreGlassPercentStepperRow(
                        title: .settingsSubtitlesBackgroundOpacity,
                        range: 0...100,
                        step: 5,
                        value: viewModel.subtitleAppearance.backgroundOpacity
                    ) { newValue in
                        var next = viewModel.subtitleAppearance
                        guard next.backgroundOpacity != newValue else { return }
                        next.backgroundOpacity = newValue
                        Task { await viewModel.setSubtitleAppearance(next) }
                    }

                    TheatreGlassDivider()

                    TheatreGlassSwatchRow(
                        title: .settingsSubtitlesBackgroundColor,
                        colors: SubtitleAppearance.backgroundColors,
                        selection: appearanceBinding(\.backgroundColor)
                    )
                }

                TheatreGlassDivider()

                TheatreGlassToggleRow(
                    title: .settingsSubtitlesTextOutline,
                    isOn: appearanceBinding(\.hasOutline)
                )

                if viewModel.subtitleAppearance.hasOutline {
                    TheatreGlassDivider()

                    TheatreGlassSwatchRow(
                        title: .settingsSubtitlesOutlineColor,
                        colors: SubtitleAppearance.outlineColors,
                        selection: appearanceBinding(\.textOutlineColor)
                    )
                }

                TheatreGlassDivider()

                TheatreGlassSegmentedRow(
                    title: .settingsSubtitlesPosition,
                    options: SubtitlePositionPreset.allCases.map {
                        TheatreGlassSegmentedOption(id: $0.rawValue, label: $0.labelResource)
                    },
                    selection: Binding(
                        get: { viewModel.chosenSubtitlePreset?.rawValue ?? "" },
                        set: { value in
                            guard let preset = SubtitlePositionPreset(rawValue: value) else { return }
                            Task { await viewModel.setSubtitlePreset(preset) }
                        }
                    )
                )
                // Beside the title: a line of its own would push the steppers
                // from under the finger that taps them.
                .overlay(alignment: .topTrailing) {
                    if viewModel.chosenSubtitlePreset == nil {
                        Text(.playerSubtitlesMoveMoved)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                    }
                }

                if viewModel.offersSubtitlePlace { placeRows }
            }
        }
    }

    /// This device's place for the text, over the preset.
    @ViewBuilder
    private var placeRows: some View {
        let placement = viewModel.subtitlePlacement
        TheatreGlassDivider()

        TheatreGlassStepperRow(
            title: .playerSubtitlesMoveHeight,
            value: previewMeasurement.height(of: placement),
            range: SubtitlePlace.yRange,
            display: { LocaleFormat.integer($0) }
        ) { value in
            guard let height = previewMeasurement.height(steppingTo: value, from: placement) else { return }
            viewModel.updateSubtitlePlace { $0.y = height }
        }
        .disabled(!previewMeasurement.hasTravel)

        TheatreGlassDivider()

        TheatreGlassStepperRow(
            title: .playerSubtitlesMoveHorizontal,
            value: placement.shift,
            range: SubtitlePlace.xRange,
            display: SubtitlePlacement.shiftLabel
        ) { shift in
            viewModel.updateSubtitlePlace { $0.x = shift }
        }

        TheatreGlassDivider()

        TheatreGlassActionRow(title: .playerSubtitlesMoveReset, subtitle: .playerSubtitlesMoveDeviceNote) {
            viewModel.resetSubtitlePlace()
        }
    }

    // MARK: - Brightness (rev 32+)

    private var brightnessSection: some View {
        TheatreGlassSection(
            title: .settingsSubtitlesBrightness,
            footer: .settingsSubtitlesBrightnessFooter
        ) {
            ForEach(Array(SubtitleDynamicRange.allCases.enumerated()), id: \.element.id) { index, range in
                if index > 0 {
                    TheatreGlassDivider()
                }
                TheatreGlassPercentStepperRow(
                    title: range.settingsLabelResource,
                    range: SubtitleBrightness.minPercent...SubtitleBrightness.maxPercent,
                    step: 10,
                    value: viewModel.subtitleBrightness[range]
                ) { newValue in
                    previewRange = range
                    viewModel.updateSubtitleBrightness { $0[range] = newValue }
                }
            }
        }
    }

    // MARK: - Unified Device Scope & Reset

    private var scopeAndResetSection: some View {
        TheatreGlassSection {
            TheatreGlassToggleRow(
                title: .settingsSubtitlesThisDeviceOnly,
                subtitle: viewModel.subtitleUsesDeviceOverride
                    ? .settingsSubtitlesThisDeviceOnlyOnCaption
                    : .settingsSubtitlesThisDeviceOnlyOffCaption,
                isOn: Binding(
                    get: { viewModel.subtitleUsesDeviceOverride },
                    set: { enabled in
                        Task { await viewModel.setUnifiedSubtitleDeviceOverrideEnabled(enabled) }
                    }
                )
            )

            TheatreGlassDivider()

            TheatreGlassActionRow(
                title: .settingsSubtitlesResetStyle,
                isDestructive: true
            ) {
                showResetConfirmation = true
            }
        }
    }

    // MARK: - Bindings & Options

    private var isLowLegibility: Bool {
        viewModel.subtitleAppearance.isLowLegibilityRisk
            || (viewModel.offersSubtitleBrightness && viewModel.subtitleBrightness.isLowLegibilityRisk)
    }

    /// Choosing Box with a fully transparent background would render nothing;
    /// restore the default box opacity so the choice takes effect immediately.
    private var backgroundStyleBinding: Binding<SubtitleBackgroundStylePreset> {
        Binding(
            get: { viewModel.subtitleAppearance.backgroundStyle },
            set: { newValue in
                var next = viewModel.subtitleAppearance
                guard next.backgroundStyle != newValue else { return }
                next.backgroundStyle = newValue
                if newValue == .box && next.backgroundOpacity == 0 {
                    next.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                }
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private func appearanceBinding<Value: Equatable>(
        _ keyPath: WritableKeyPath<SubtitleAppearance, Value>
    ) -> Binding<Value> {
        Binding(
            get: { viewModel.subtitleAppearance[keyPath: keyPath] },
            set: { newValue in
                var next = viewModel.subtitleAppearance
                guard next[keyPath: keyPath] != newValue else { return }
                next[keyPath: keyPath] = newValue
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
    }

    private var subtitleLanguageChoices: [SettingsChoice] {
        let unsetLabel = SettingPresentationMetadata.unsetLabel(
            for: .playbackSubtitleLanguage,
            fallback: "None",
            language: AppLanguage.language(of: locale)
        )
        return [SettingsChoice(id: PlaybackPrefSentinel.none, label: .verbatim(unsetLabel))]
            + viewModel.subtitleLanguageOptions.map {
                SettingsChoice(id: $0.code, label: .verbatim($0.label))
            }
    }

    private var selectedSubtitleLanguageLabel: String {
        let current = viewModel.prefs.subtitleLanguage
        if current == PlaybackPrefSentinel.none {
            return SettingPresentationMetadata.unsetLabel(
                for: .playbackSubtitleLanguage,
                fallback: "None",
                language: AppLanguage.language(of: locale)
            )
        }
        return viewModel.subtitleLanguageOptions.first { $0.code == current }?.label ?? current
    }

    private var subtitleModeOptions: [TheatreGlassSegmentedOption<SubtitleMode>] {
        [
            TheatreGlassSegmentedOption(id: .off, label: .optionsOff),
            TheatreGlassSegmentedOption(id: .auto, label: .optionsAuto),
            TheatreGlassSegmentedOption(id: .always, label: .diagnosticsCrashReportsAlways),
        ]
    }

    private var fontFamilyChoices: [SettingsChoice] {
        let current = viewModel.subtitleAppearance.fontFamily
        var presets = SubtitleFontFamilyPreset.allCases
        if !presets.contains(current) {
            presets.insert(current, at: 0)
        }
        return presets.map { SettingsChoice(id: $0.rawValue, label: .verbatim($0.label)) }
    }

    private func saveStateText(_ state: ProfilePrefsEditor.PrefSaveState) -> String? {
        switch state {
        case .saving:
            return AppLanguage.string(.settingsSaving, locale: locale)
        case .saved:
            return nil
        case .failed(let message):
            return AppLanguage.string(
                .settingsSubtitlesSaveFailed(AppLanguage.string(message, locale: locale)),
                locale: locale
            )
        case .serverUpgradeRequired:
            return AppLanguage.string(ProfilePrefsEditor.serverUpgradeMessage, locale: locale)
        case .held:
            return AppLanguage.string(.settingsSubtitlesHeldNotice, locale: locale)
        }
    }
}
#endif
