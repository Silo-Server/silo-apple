#if os(tvOS)
import SwiftUI

/// The Subtitles pane's controls. Their live preview stays docked in the right
/// column of `TVSettingsView`, so every change shows without scrolling back up.
struct TVSubtitleSettingsPane: View {
    @Bindable var viewModel: SettingsViewModel
    @Binding var previewRange: SubtitleDynamicRange
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPicker: (TVSettingsPickerRequest) -> Void
    let presentResetConfirmation: () -> Void
    /// Behavior comes first and changes on a press, so it ignores this one.
    var isRepeatedOpeningPress: () -> Bool = { false }

    @Environment(\.locale) private var locale
    /// The last press for Always on didn't lead to it: the viewer closed the
    /// language list, or the language couldn't be read or saved. The row steps
    /// through its choices, so when Always on still can't be set, its next press
    /// goes on to Off, which would otherwise be out of reach.
    @State private var declinedAlwaysOn = false
    @State private var isChoosingAlwaysOn = false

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

        TVSettingsSegmentedCycleRow(
            title: .settingsControlBehavior,
            options: subtitleModeOptions,
            selection: shownMode
        ) { mode in
            guard !isRepeatedOpeningPress() else { return }
            Task { mode == .always ? await chooseAlwaysOn() : await viewModel.prefs.setSubtitleMode(mode.rawValue) }
        }
        .focused(detailFocus, equals: .subtitleBehavior)
        .disabled(tracksDisabled)
        .opacity(tracksDisabled ? 0.45 : 1)

        pickerRow(
            .settingsControlLanguage,
            focus: .subtitleLanguage,
            selection: Binding(
                get: { viewModel.prefs.subtitleLanguage },
                set: { value in Task { await viewModel.prefs.setSubtitleLanguage(value) } }
            )
        ) {
            TVSettingsOptions.subtitleLanguage(viewModel.subtitleLanguageOptions, language: AppLanguage.language(of: locale))
        }
        .accessibilityHint(viewModel.subtitleLanguageNote.map { Text($0) } ?? Text(verbatim: ""))
        .disabled(languageDisabled)
        .opacity(languageDisabled ? 0.45 : 1)

        if let note = viewModel.subtitleLanguageNote {
            // The row reads it.
            TVSettingsFooter(note).accessibilityHidden(true)
        }

        if viewModel.prefs.offersSubtitleFallbackLanguage {
            pickerRow(
                .settingsManifestPlaybackSubtitleFallbackLanguageLabel,
                focus: .subtitleFallbackLanguage,
                selection: Binding(
                    get: { viewModel.prefs.subtitleFallbackLanguage },
                    set: { value in Task { await viewModel.prefs.setSubtitleFallbackLanguage(value) } }
                )
            ) {
                TVSettingsOptions.subtitleLanguage(
                    viewModel.subtitleFallbackLanguageOptions,
                    language: AppLanguage.language(of: locale),
                    key: .playbackSubtitleFallbackLanguage
                )
            }
            .disabled(fallbackLanguageDisabled)
            .opacity(fallbackLanguageDisabled ? 0.45 : 1)
        }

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

    private var shownMode: SubtitleMode { SubtitleMode(rawValue: viewModel.prefs.subtitleMode) ?? .auto }

    private func chooseAlwaysOn() async {
        // A second press while the first still reads the language, or while the
        // chosen one is being saved, is the same.
        guard !isChoosingAlwaysOn, !viewModel.prefs.isSavingAlwaysOn else { return }
        isChoosingAlwaysOn = true
        defer { isChoosingAlwaysOn = false }

        let declined = declinedAlwaysOn
        declinedAlwaysOn = false
        let asks = await viewModel.prefs.chooseSubtitleMode(.always)
        // The viewer may have moved on while the language was read.
        guard shownMode == .auto, !viewModel.prefs.isSavingAlwaysOn,
              detailFocus.wrappedValue == .subtitleBehavior else { return }
        guard !declined else {
            await viewModel.prefs.setSubtitleMode(SubtitleMode.off.rawValue)
            return
        }
        declinedAlwaysOn = true
        guard asks else { return }
        presentPicker(TVSettingsPickerRequest(
            title: .settingsSubtitlesChooseLanguageTitle,
            options: viewModel.subtitleLanguageOptions.map { .init(id: $0.code, label: .verbatim($0.label)) },
            selection: Binding(get: { "" }, set: { code in
                declinedAlwaysOn = false
                Task { await viewModel.prefs.setAlwaysOn(language: code) }
            })
        ))
    }

    private var languageDisabled: Bool {
        tracksDisabled || !viewModel.prefs.usesSubtitleLanguage
    }

    private var fallbackLanguageDisabled: Bool {
        tracksDisabled || !viewModel.prefs.usesSubtitleFallbackLanguage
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
                    TVSegmentedOption(id: $0, label: $0.labelResource)
                },
                selection: viewModel.subtitleAppearance.position
            ) { position in
                var next = viewModel.subtitleAppearance
                next.position = position
                Task { await viewModel.setSubtitleAppearance(next) }
            }
            .focused(detailFocus, equals: .subtitlePosition)
        }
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

    private func pickerRow(
        _ title: LocalizedStringResource,
        focus: TVSettingsDetailFocus,
        selection: Binding<String>,
        options: @escaping () -> [TVSettingsOption]
    ) -> some View {
        TVSettingsPickerRow(
            title: title,
            value: TVSettingsOptions.label(for: selection.wrappedValue, in: options())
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
                        showsBackdrop: false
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
