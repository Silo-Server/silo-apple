#if os(tvOS)
import SwiftUI

/// Subtitles pane of tvOS Settings, rendered inline in the right pane of
/// the two-pane `TVSettingsView`. Profile-wide prefs (language / behavior
/// / forced / metadata language) save through the `ProfilePrefsEditor`
/// `set…` methods their controls call; the appearance block writes a
/// profile value, or this Apple TV's own while its override is on.
struct TVSubtitleSettingsPane: View {
    @Bindable var viewModel: SettingsViewModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPicker: (TVSettingsPickerRequest) -> Void
    /// The app language, so a switch re-renders the labels.
    @Environment(\.locale) private var locale
    @State private var showResetConfirmation = false
    @State private var previewRange: SubtitleDynamicRange = .sdr

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            profileSection
            if AICapabilities.shared.showsMetadataSettings {
                metadataLanguageSection.disabled(!AICapabilities.shared.metadataEnabled)
            }
            appearanceSection
            if viewModel.offersSubtitleBrightness {
                brightnessSection
            }
        }
        .alert(Text(.settingsSubtitlesResetTitleApple), isPresented: $showResetConfirmation) {
            Button(.settingsSubtitlesResetConfirm, role: .destructive) {
                Task { await viewModel.setSubtitleAppearance(.default) }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(viewModel.subtitleUsesDeviceAppearanceOverride
                 ? LocalizedStringResource.settingsSubtitlesResetMessageAppleTv
                 : .settingsSubtitlesResetMessageProfile)
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var profileSection: some View {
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
        .disabled(viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance)

        pickerRow(
            .settingsControlBehavior,
            focus: .subtitleBehavior,
            selection: Binding(
                get: { viewModel.prefs.subtitleMode },
                set: { value in Task { await viewModel.prefs.setSubtitleMode(value) } }
            )
        ) { TVSettingsOptions.subtitleMode }
        .disabled(viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance)

        TVSettingsToggleRow(
            title: .settingsControlForced,
            isOn: viewModel.prefs.showForcedSubtitles == "on"
        ) {
            Task { await viewModel.prefs.setShowForcedSubtitles(viewModel.prefs.showForcedSubtitles != "on") }
        }
        .disabled(viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance)

        if viewModel.subtitleMatchesSystemAppearance {
            TVSettingsFooter(.settingsSubtitlesFollowsDevicePrefsAppleTv)
        } else if viewModel.prefs.serverUpgradeRequired {
            TVSettingsWarningFooter(ProfilePrefsEditor.serverUpgradeMessage)
        } else {
            TVSettingsFooter(.settingsSubtitlesLanguageFooter)
            if let overrideMessage = viewModel.prefs.subtitleProfileOverrideMessage {
                TVSettingsFooter(.settingsSubtitlesOverrideActive(AppLanguage.string(overrideMessage, locale: locale)))
            }
        }
        prefSaveFooter
        if viewModel.prefs.hasHeldChanges {
            TVHeldSettingChangesRows(
                retry: { await viewModel.prefs.retryHeldChanges() },
                discard: { await viewModel.prefs.discardHeldChanges() }
            )
        }
    }

    @ViewBuilder
    private var metadataLanguageSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderMetadata)

        pickerRow(
            .settingsControlMetadataLanguage,
            focus: .subtitleMetadataLanguage,
            selection: Binding(
                get: { viewModel.prefs.preferredMetadataLanguage },
                set: { value in Task { await viewModel.prefs.setPreferredMetadataLanguage(value) } }
            )
        ) {
            TVSettingsOptions.metadataLanguage(viewModel.metadataLanguageOptions, language: AppLanguage.language(of: locale))
        }
        .disabled(viewModel.prefs.serverUpgradeRequired)

        TVSettingsFooter(.settingsMetadataLanguageNote)
    }

    @ViewBuilder
    private var appearanceSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderAppearance)

        TVSettingsSubtitlePreview(
            appearance: viewModel.effectiveSubtitleAppearance,
            brightnessPercent: viewModel.effectiveSubtitleBrightness(for: previewRange)
        )
        .padding(.horizontal, 24)
        .padding(.bottom, 8)

        if !viewModel.subtitleMatchesSystemAppearance
            && (
                viewModel.subtitleAppearance.isLowLegibilityRisk
                    || (viewModel.offersSubtitleBrightness && viewModel.subtitleBrightness.isLowLegibilityRisk)
            ) {
            TVSettingsFooter(.settingsSubtitlesLowLegibility)
        }

        TVSettingsToggleRow(
            title: .settingsSubtitlesUseDeviceSettings,
            isOn: viewModel.subtitleMatchesSystemAppearance
        ) {
            let enabled = !viewModel.subtitleMatchesSystemAppearance
            viewModel.setSubtitleMatchesSystemAppearance(enabled)
        }
        .focused(detailFocus, equals: .subtitleUseDeviceSettings)

        TVSettingsToggleRow(
            title: .settingsSubtitlesOnlyOnThisAppleTv,
            isOn: viewModel.subtitleUsesDeviceAppearanceOverride
        ) {
            let enabled = !viewModel.subtitleUsesDeviceAppearanceOverride
            Task { await viewModel.setSubtitleDeviceOverrideEnabled(enabled) }
        }
        .disabled(viewModel.subtitleMatchesSystemAppearance)

        TVSettingsNestedGroup(
            enabled: appearanceEditable,
            disabledHint: .settingsSubtitlesUseDeviceSettingsLockedHint
        ) {
            pickerRow(.settingsSubtitlesFontSize, focus: .subtitleFontSize, selection: appearanceEnumBinding(\.fontSize)) {
                TVSettingsOptions.subtitleSize
            }
            pickerRow(.settingsSubtitlesFontFamily, focus: .subtitleFontFamily, selection: appearanceEnumBinding(\.fontFamily)) {
                TVSettingsOptions.fontFamily
            }
            pickerRow(.settingsSubtitlesFontColor, focus: .subtitleFontColor, selection: appearanceStringBinding(\.fontColor)) {
                TVSettingsOptions.fontColor
            }

            if viewModel.offersSubtitleTextOpacity {
                pickerRow(
                    .settingsSubtitlesTextOpacity,
                    focus: .subtitleTextOpacity,
                    selection: textOpacityBinding,
                    value: .verbatim(LocaleFormat.percent(viewModel.subtitleAppearance.textOpacity))
                ) { TVSettingsOptions.textOpacity(current: viewModel.subtitleAppearance.textOpacity) }
            }

            TVSettingsToggleRow(
                title: .settingsSubtitlesTextOutline,
                isOn: viewModel.subtitleAppearance.textOutline
            ) {
                guard appearanceEditable else { return }
                var next = viewModel.subtitleAppearance
                next.textOutline.toggle()
                Task { await viewModel.setSubtitleAppearance(next) }
            }

            pickerRow(
                .settingsSubtitlesOutlineColor,
                focus: .subtitleOutlineColor,
                selection: outlineColorBinding,
                value: viewModel.subtitleAppearance.textOutline ? nil : .verbatim("—")
            ) { TVSettingsOptions.outlineColor }

            pickerRow(
                .settingsSubtitlesBackgroundStyle,
                focus: .subtitleBackgroundStyle,
                selection: backgroundStyleBinding
            ) { TVSettingsOptions.backgroundStyle }

            pickerRow(
                .settingsSubtitlesBackgroundOpacity,
                focus: .subtitleBackgroundOpacity,
                selection: backgroundOpacityBinding,
                value: .verbatim(viewModel.subtitleAppearance.backgroundStyle == .box
                    ? LocaleFormat.percent(viewModel.subtitleAppearance.backgroundOpacity)
                    : "—")
            ) { TVSettingsOptions.backgroundOpacity(current: viewModel.subtitleAppearance.backgroundOpacity) }

            pickerRow(
                .settingsSubtitlesBackgroundColor,
                focus: .subtitleBackgroundColor,
                selection: backgroundColorBinding,
                value: viewModel.subtitleAppearance.backgroundStyle == .box ? nil : .verbatim("—")
            ) { TVSettingsOptions.backgroundColor }

            pickerRow(.settingsSubtitlesPosition, focus: .subtitlePosition, selection: appearanceEnumBinding(\.position)) {
                TVSettingsOptions.position
            }

            Button(.settingsSubtitlesResetAppearance, role: .destructive) {
                guard appearanceEditable else { return }
                showResetConfirmation = true
            }
            .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
        }

        TVSettingsFooter(.verbatim(appearanceFooterText))
    }

    @ViewBuilder
    private var brightnessSection: some View {
        TVSettingsSectionHeader(.settingsSubtitlesTvHeaderBrightness)

        TVSettingsToggleRow(
            title: .settingsSubtitlesOnlyOnThisAppleTv,
            isOn: viewModel.subtitleUsesDeviceBrightnessOverride
        ) {
            let enabled = !viewModel.subtitleUsesDeviceBrightnessOverride
            Task { await viewModel.setSubtitleBrightnessDeviceOverrideEnabled(enabled) }
        }
        .disabled(viewModel.subtitleMatchesSystemAppearance)

        TVSettingsNestedGroup(
            enabled: appearanceEditable,
            disabledHint: .settingsSubtitlesUseDeviceSettingsLockedHint
        ) {
            brightnessRow(.settingsSubtitlesBrightnessSdr, range: .sdr, focus: .subtitleBrightnessSdr)
            brightnessRow(.settingsSubtitlesBrightnessHdr, range: .hdr, focus: .subtitleBrightnessHdr)
            brightnessRow(
                .settingsSubtitlesBrightnessDolbyVision,
                range: .dolbyVision,
                focus: .subtitleBrightnessDolbyVision
            )

            Button(.settingsSubtitlesResetBrightness, role: .destructive) {
                guard appearanceEditable else { return }
                Task { await viewModel.setSubtitleBrightness(.default) }
            }
            .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
        }

        TVSettingsFooter(.verbatim(brightnessFooterText))
    }

    private var brightnessFooterText: String {
        let source: LocalizedStringResource
        if viewModel.subtitleMatchesSystemAppearance {
            source = .settingsSubtitlesFollowsSystemAppearanceAppleTv
        } else if viewModel.subtitleUsesDeviceBrightnessOverride {
            source = .settingsSubtitlesBrightnessScopeDeviceOnlyAppleTv
        } else {
            source = .settingsSubtitlesBrightnessScopeProfile
        }
        return AppLanguage.string(source, locale: locale)
            + " "
            + AppLanguage.string(.settingsSubtitlesBrightnessFooter, locale: locale)
    }

    /// Appearance edits save for the profile, or for this Apple TV while its
    /// override is on; only following the system captions locks them.
    private var appearanceEditable: Bool {
        !viewModel.subtitleMatchesSystemAppearance
    }

    private var appearanceFooterText: String {
        let source: LocalizedStringResource
        if viewModel.subtitleMatchesSystemAppearance {
            source = .settingsSubtitlesFollowsSystemAppearanceAppleTv
        } else if viewModel.subtitleUsesDeviceAppearanceOverride {
            source = .settingsSubtitlesScopeDeviceOnlyAppleTv
        } else {
            source = .settingsSubtitlesScopeProfile
        }
        let authoredStyleBehavior: LocalizedStringResource = viewModel.subtitleMatchesSystemAppearance
            ? .settingsSubtitlesAuthoredStyleSystem
            : .settingsSubtitlesAuthoredStyle
        return AppLanguage.string(source, locale: locale) + " " + AppLanguage.string(authoredStyleBehavior, locale: locale)
    }

    @ViewBuilder
    private var prefSaveFooter: some View {
        if let state = viewModel.prefs.saveState,
           !(viewModel.prefs.serverUpgradeRequired && state == .serverUpgradeRequired) {
            switch state {
            case .saving:
                TVSettingsFooter(.settingsSaving)
            case .saved:
                TVSettingsFooter(.settingsSubtitlesSaved)
            case .failed(let err):
                TVSettingsWarningFooter(.settingsSubtitlesSaveFailed(AppLanguage.string(err, locale: locale)))
            case .serverUpgradeRequired:
                TVSettingsWarningFooter(ProfilePrefsEditor.serverUpgradeMessage)
            case .held:
                // TVHeldSettingChangesRows below carries the message.
                EmptyView()
            }
        }
    }

    // MARK: - Pickers

    /// The row and its picker share the same value and focus target. Build
    /// percentage choices only when opening the picker, using the live setting.
    private func pickerRow(
        _ title: LocalizedStringResource,
        focus: TVSettingsDetailFocus,
        selection: Binding<String>,
        value: LocalizedStringResource? = nil,
        options: @escaping () -> [TVSettingsOption]
    ) -> some View {
        TVSettingsPickerRow(
            title: title,
            value: value ?? TVSettingsOptions.label(for: selection.wrappedValue, in: options())
        ) {
            // Metadata remains editable when the system controls captions.
            guard appearanceEditable || focus == .subtitleMetadataLanguage else { return }
            presentPicker(TVSettingsPickerRequest(
                title: title,
                options: options(),
                selection: selection,
                subtitlePreviewAppearance: focus == .subtitleFontFamily ? viewModel.subtitleAppearance : nil,
                returnFocus: focus
            ))
        }
        .focused(detailFocus, equals: focus)
    }

    private func brightnessRow(
        _ title: LocalizedStringResource,
        range: SubtitleDynamicRange,
        focus: TVSettingsDetailFocus
    ) -> some View {
        TVSettingsPickerRow(
            title: title,
            value: .verbatim(LocaleFormat.percent(viewModel.subtitleBrightness[range]))
        ) {
            guard appearanceEditable else { return }
            previewRange = range
            presentPicker(TVSettingsPickerRequest(
                title: title,
                options: TVSettingsOptions.brightness(current: viewModel.subtitleBrightness[range]),
                selection: brightnessBinding(for: range),
                returnFocus: focus
            ))
        }
        .focused(detailFocus, equals: focus)
    }

    // MARK: - Appearance bindings

    /// Editing a setting that the current style ignores makes it take
    /// effect ("touch it and it applies"): picking an outline color turns
    /// the outline on, and picking a background color or opacity switches
    /// the style to Box. Matches the player HUD's behavior.

    private var outlineColorBinding: Binding<String> {
        Binding(
            get: { viewModel.subtitleAppearance.textOutlineColor.lowercased() },
            set: { value in
                var next = viewModel.subtitleAppearance
                next.textOutlineColor = value
                next.textOutline = true
                Task { await viewModel.setSubtitleAppearance(next) }
            }
        )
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
#endif
