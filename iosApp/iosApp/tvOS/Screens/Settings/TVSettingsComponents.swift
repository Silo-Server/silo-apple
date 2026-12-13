#if os(tvOS)
import SwiftUI

// MARK: - Option model

/// Option model shared by picker rows and their selection sheets.
struct TVSettingsOption: Identifiable, Hashable {
    let id: String
    let label: LocalizedStringResource
    var detail: LocalizedStringResource? = nil
    var previewFontName: String? = nil

    // `LocalizedStringResource` isn't `Hashable`; equal options share an id.
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Canonical option sets shared by the tvOS settings sub-screens.
enum TVSettingsOptions {
    /// Leads a profile-backed Playback picker: selected while this Apple TV
    /// has no value of its own, and choosing it clears that value.
    static let useProfileSetting = TVSettingsOption(
        id: SettingsViewModel.useProfileSettingTag,
        label: SettingsViewModel.useProfileSettingLabel
    )

    static let onOff: [TVSettingsOption] = [
        .init(id: SettingsViewModel.onTag, label: .settingsOn),
        .init(id: SettingsViewModel.offTag, label: .settingsOff),
    ]

    static let profileLaunch: [TVSettingsOption] =
        ProfileLaunchBehavior.allCases.map {
            .init(id: $0.rawValue, label: $0.title, detail: $0.tvDescription)
        }

    /// The Resolution picker, tagged with the contract's resolution members.
    static let resolution: [TVSettingsOption] = SiloQualityPresets.resolutionChoices.map {
        .init(id: $0, label: .verbatim(SiloQualityPresets.resolutionLabel($0)))
    }

    /// The Maximum Bitrate picker: "No limit", then each cap.
    static func maxBitrate(_ choicesKbps: [Int]) -> [TVSettingsOption] {
        [.init(id: SettingsViewModel.noBitrateLimitTag, label: SiloQualityPresets.noBitrateLimitLabel)]
            + choicesKbps.map { .init(id: String($0), label: SiloQualityPresets.bitrateLabel($0)) }
    }

    static func audioLanguage(_ languages: [PlaybackLanguageOption], language: String) -> [TVSettingsOption] {
        languageOptions(
            languages,
            language: language,
            key: .playbackAudioLanguage,
            unsetID: "",
            fallbackUnsetLabel: "No preference"
        )
    }

    /// The device's audio language choices. "No preference" is not stored on
    /// a device, so it only appears for a value an earlier build stored.
    static func deviceAudioLanguage(
        _ languages: [PlaybackLanguageOption],
        includingNoPreference: Bool,
        language: String
    ) -> [TVSettingsOption] {
        let options = audioLanguage(languages, language: language)
        return [useProfileSetting] + (includingNoPreference ? options : Array(options.dropFirst()))
    }

    static let bufferAhead: [TVSettingsOption] =
        BufferAheadMode.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    static let deinterlaceMode: [TVSettingsOption] =
        DeinterlacePreference.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    static let deinterlaceFieldRate: [TVSettingsOption] =
        DeinterlaceFieldRatePreference.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    /// Show Next Up's Off, listed first where the server stores it.
    static let nextUpOff = TVSettingsOption(id: SettingsViewModel.offTag, label: .settingsOff)

    static let nextUpPrompt: [TVSettingsOption] = [
        .init(id: "0", label: .settingsNextUpAtEnd),
        .init(id: "10", label: .settingsNextUpSecondsBeforeEnd(10)),
        .init(id: "30", label: .settingsNextUpSecondsBeforeEnd(30)),
        .init(id: "60", label: .settingsNextUpMinutesBeforeEnd(1)),
        .init(id: "120", label: .settingsNextUpMinutesBeforeEnd(2)),
    ]

    static let introSkipMode: [TVSettingsOption] = IntroSkipMode.allCases.map {
        TVSettingsOption(id: $0.wireValue, label: .verbatim($0.label))
    }

    static let bufferingQualityMode: [TVSettingsOption] = BufferingQualityMode.allCases.map {
        TVSettingsOption(id: $0.wireValue, label: .verbatim($0.label))
    }

    static func subtitleLanguage(_ languages: [PlaybackLanguageOption], language: String) -> [TVSettingsOption] {
        languageOptions(
            languages,
            language: language,
            key: .playbackSubtitleLanguage,
            unsetID: PlaybackPrefSentinel.none,
            fallbackUnsetLabel: "None"
        )
    }

    static func metadataLanguage(_ languages: [PlaybackLanguageOption], language: String) -> [TVSettingsOption] {
        languageOptions(
            languages,
            language: language,
            key: .catalogMetadataLanguage,
            unsetID: PlaybackPrefSentinel.none,
            fallbackUnsetLabel: "Library default"
        )
    }

    private static func languageOptions(
        _ languages: [PlaybackLanguageOption],
        language: String,
        key: SettingKey,
        unsetID: String,
        fallbackUnsetLabel: String
    ) -> [TVSettingsOption] {
        let unsetLabel = SettingPresentationMetadata.unsetLabel(for: key, fallback: fallbackUnsetLabel, language: language)
        return [.init(id: unsetID, label: .verbatim(unsetLabel))]
            + languages.map { .init(id: $0.code, label: .verbatim($0.label)) }
    }

    static let subtitleMode: [TVSettingsOption] =
        SubtitleMode.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.displayLabel)) }

    static let subtitleSize: [TVSettingsOption] =
        SubtitleFontSizePreset.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    static let fontFamily: [TVSettingsOption] =
        SubtitleFontFamilyPreset.allCases.map {
            .init(id: $0.rawValue, label: .verbatim($0.label), previewFontName: $0.assFontName)
        }

    static let fontColor: [TVSettingsOption] =
        SubtitleAppearance.fontColors.map { .init(id: $0.hex, label: .verbatim($0.label)) }

    static let outlineColor: [TVSettingsOption] =
        SubtitleAppearance.outlineColors.map { .init(id: $0.hex, label: .verbatim($0.label)) }

    static let backgroundStyle: [TVSettingsOption] =
        SubtitleBackgroundStylePreset.selectableCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    /// 5-point steps from `from`, plus the current value when another client
    /// stored one between them (see ``SubtitleAppearance/opacityPickerValues(current:lowest:step:)``).
    private static func opacityOptions(current: Int, from: Int) -> [TVSettingsOption] {
        SubtitleAppearance.opacityPickerValues(current: current, lowest: from, step: 5)
            .map { .init(id: String($0), label: .verbatim(LocaleFormat.percent($0))) }
    }

    static func backgroundOpacity(current: Int) -> [TVSettingsOption] {
        opacityOptions(current: current, from: 0)
    }

    static func textOpacity(current: Int) -> [TVSettingsOption] {
        opacityOptions(current: current, from: 5)
    }

    static func brightness(current: Int) -> [TVSettingsOption] {
        SubtitleBrightness.pickerValues(current: current, step: 5)
            .map { .init(id: String($0), label: .verbatim(LocaleFormat.percent($0))) }
    }

    static let backgroundColor: [TVSettingsOption] =
        SubtitleAppearance.backgroundColors.map { .init(id: $0.hex, label: .verbatim($0.label)) }

    static let position: [TVSettingsOption] =
        SubtitlePositionPreset.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    static func label(for id: String, in options: [TVSettingsOption]) -> LocalizedStringResource {
        options.first(where: { $0.id == id })?.label ?? .verbatim("—")
    }
}

// MARK: - Rail row style

/// Left-rail row: quiet at rest, `chrome.selected` fill when it is the
/// active category, white platter with dark content on focus. Matches the
/// Skyline panel-row grammar (`TVBrowsePanelRowStyle`) with a selected
/// state added.
struct TVSettingsRailRowStyle: ButtonStyle {
    var isSelected: Bool = false
    var isDestructive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TVSettingsRailRowBody(
            configuration: configuration,
            isSelected: isSelected,
            isDestructive: isDestructive
        )
    }
}

private struct TVSettingsRailRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    let isDestructive: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 20)
            .padding(.vertical, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundColor(foreground)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(fill)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.012 : 1))
            .shadow(
                color: isFocused ? Color.black.opacity(0.5) : .clear,
                radius: 18,
                y: 8
            )
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    private var foreground: Color {
        if isDestructive {
            return isFocused ? .white : .siloError
        }
        return isFocused ? .siloBackground : .siloOnSurface
    }

    private var fill: Color {
        if isDestructive && isFocused { return .siloError }
        if isFocused { return .siloOnSurface }
        if isSelected { return .siloChromeSelectedFill }
        return .clear
    }
}

// MARK: - Pane row style

/// Detail-pane row: faint glass fill with a hairline at rest, white
/// platter with dark content on focus.
struct TVSettingsPaneRowStyle: ButtonStyle {
    var isDestructive: Bool = false
    var isSelected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TVSettingsPaneRowBody(
            configuration: configuration,
            isDestructive: isDestructive,
            isSelected: isSelected
        )
    }
}

private struct TVSettingsPaneRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isDestructive: Bool
    let isSelected: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 24)
            .padding(.vertical, 17)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundColor(foreground)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(backgroundFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        borderColor,
                        lineWidth: 1
                    )
            )
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.012 : 1))
            .shadow(
                color: isFocused ? Color.black.opacity(0.5) : .clear,
                radius: 18,
                y: 8
            )
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    private var foreground: Color {
        if isDestructive {
            return isFocused ? .siloErrorFocused : .siloError
        }
        return isFocused ? .siloBackground : .siloOnSurface
    }

    private var backgroundFill: Color {
        if isFocused { return .siloOnSurface }
        if isSelected { return .siloChromeSelectedFill }
        return .siloChromeRestingFill
    }

    private var borderColor: Color {
        if isFocused { return .clear }
        if isSelected { return .siloChromeSelectedBorder }
        return .siloChromeRestingBorder
    }
}

// MARK: - Pane rows

/// Picker row: title, current value, chevron. Activating it presents the
/// option sheet.
struct TVSettingsPickerRow: View {
    let title: LocalizedStringResource
    let value: LocalizedStringResource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(title)
                    .font(.system(size: 26))
                    .lineLimit(1)
                Spacer(minLength: 16)
                Text(value)
                    .font(.system(size: 24))
                    .opacity(0.68)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 18, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
    }
}

/// One-press boolean row in the system-Settings idiom: click flips the
/// value, the trailing text reads On / Off. (Same pattern as the player
/// info HUD — no `Toggle`, whose system chrome fights the custom layout.)
struct TVSettingsToggleRow: View {
    let title: LocalizedStringResource
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(title)
                    .font(.system(size: 26))
                    .lineLimit(1)
                Spacer(minLength: 16)
                Text(isOn ? LocalizedStringResource.settingsOn : .settingsOff)
                    .font(.system(size: 24, weight: isOn ? .semibold : .regular))
                    .opacity(isOn ? 0.9 : 0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityValue(Text(isOn ? LocalizedStringResource.settingsOn : .settingsOff))
        .accessibilityAddTraits(.isToggle)
    }
}

/// Visually groups controls owned by a parent setting. Inactive groups
/// stay in the focus graph so their values remain inspectable, but the
/// owner is responsible for ignoring edits until `enabled` is true.
struct TVSettingsNestedGroup<Content: View>: View {
    let enabled: Bool
    /// What VoiceOver says while the group is locked: how to unlock it.
    let disabledHint: LocalizedStringResource
    let content: Content

    init(enabled: Bool, disabledHint: LocalizedStringResource, @ViewBuilder content: () -> Content) {
        self.enabled = enabled
        self.disabledHint = disabledHint
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
        )
        .padding(.leading, 24)
        .opacity(enabled ? 1 : 0.42)
        .accessibilityHint(enabled ? Text(verbatim: "") : Text(disabledHint))
    }
}

/// Read-only fact row (server name, version). It is deliberately not a
/// focus target; focus should land only on actionable settings rows.
struct TVSettingsInfoRow: View {
    let title: LocalizedStringResource
    let value: LocalizedStringResource

    var body: some View {
        HStack(spacing: 16) {
            Text(title)
                .font(.system(size: 26))
                .lineLimit(1)
            Spacer(minLength: 16)
            Text(value)
                .font(.system(size: 24))
                .opacity(0.68)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundColor(.siloOnSurface)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.siloSurfaceElevated.opacity(0.84))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Section header / footer

/// Uppercase gray section header in the system grouped-list style.
struct TVSettingsSectionHeader: View {
    let title: LocalizedStringResource

    init(_ title: LocalizedStringResource) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 19, weight: .semibold))
            .tracking(1.2)
            .foregroundStyle(Color.siloSecondaryText)
            .padding(.horizontal, 24)
            .padding(.top, 26)
            .padding(.bottom, 6)
    }
}

/// Explanatory caption under a section's rows.
struct TVSettingsFooter: View {
    let text: LocalizedStringResource

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 19))
            .foregroundColor(.siloSecondaryText)
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Semantic warning caption used for server and persistence failures.
struct TVSettingsWarningFooter: View {
    let text: LocalizedStringResource
    @Environment(\.locale) private var locale

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.body)
        .foregroundColor(.siloError)
        .padding(.horizontal, 24)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(.settingsWarningLabel(AppLanguage.string(text, locale: locale))))
    }
}

// MARK: - Confirmation overlay

/// Settings-styled destructive confirmation used instead of the native tvOS
/// alert, whose app-wide tint can leave focused Cancel text without contrast.
struct TVSettingsConfirmationOverlay: View {
    let title: LocalizedStringResource
    var message: LocalizedStringResource? = nil
    let confirmTitle: LocalizedStringResource
    var additionalDestructiveTitle: LocalizedStringResource? = nil
    let cancel: () -> Void
    let confirm: () -> Void
    var additionalDestructiveAction: (() -> Void)? = nil

    @FocusState private var focusedAction: Action?

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture(perform: cancel)

            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Text(title)
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundColor(.siloOnSurface)

                    if let message {
                        Text(message)
                            .font(.system(size: 22))
                            .foregroundColor(.siloSecondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 820)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 16) {
                    Button(action: cancel) {
                        Text(.commonCancel)
                            .font(.system(size: 24, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .frame(width: buttonWidth)
                        .focused($focusedAction, equals: .cancel)

                    Button(action: confirm) {
                        Text(confirmTitle)
                            .font(.system(size: 24, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                        .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
                        .frame(width: buttonWidth)
                        .focused($focusedAction, equals: .confirm)

                    if let additionalDestructiveTitle,
                       let additionalDestructiveAction {
                        Button(action: additionalDestructiveAction) {
                            Text(additionalDestructiveTitle)
                                .font(.system(size: 24, weight: .semibold))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                        }
                        .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
                        .frame(width: buttonWidth)
                        .focused($focusedAction, equals: .additionalDestructive)
                    }
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 42)
            .background(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Color.siloSurfaceElevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
            )
            .focusSection()
            .defaultFocus($focusedAction, .cancel, priority: .userInitiated)
            .onExitCommand(perform: cancel)
        }
        .onAppear { focusedAction = .cancel }
    }

    private enum Action: Hashable {
        case cancel
        case confirm
        case additionalDestructive
    }

    private var buttonWidth: CGFloat {
        additionalDestructiveTitle == nil ? 260 : 320
    }
}

// MARK: - Privacy policy handoff

/// Apple TV has no general-purpose web browser, so HTTPS links have no system
/// destination. Present the public policy URL as a QR handoff instead.
struct TVPrivacyPolicyOverlay: View {
    let dismiss: () -> Void

    @FocusState private var isDoneFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.76)
                .ignoresSafeArea()

            HStack(spacing: 54) {
                QRCodeView(
                    content: SiloLegalLinks.privacyPolicy.absoluteString,
                    size: 320
                )
                .padding(22)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 22) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .accessibilityHidden(true)

                    Text(.settingsAboutPrivacyPolicy)
                        .font(.system(size: 42, weight: .bold))
                        .foregroundStyle(Color.siloOnSurface)

                    Text(.settingsPrivacyPolicyScanPrompt)
                        .font(.system(size: 23))
                        .foregroundStyle(Color.siloSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(SiloLegalLinks.privacyPolicy.absoluteString)
                        .font(.system(size: 20, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.siloSecondaryText)
                        .accessibilityLabel(Text(.settingsPrivacyPolicyUrlLabel))
                        .accessibilityValue(SiloLegalLinks.privacyPolicy.absoluteString)

                    Button(action: dismiss) {
                        Text(.commonDone)
                            .font(.system(size: 24, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(TVSettingsPaneRowStyle())
                    .focused($isDoneFocused)
                }
                .frame(width: 560, alignment: .leading)
            }
            .padding(.horizontal, 64)
            .padding(.vertical, 52)
            .background(
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .fill(Color.siloSurfaceElevated)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
            }
            .focusSection()
            .defaultFocus($isDoneFocused, true, priority: .userInitiated)
        }
        .onAppear { isDoneFocused = true }
        .onExitCommand(perform: dismiss)
    }
}

// MARK: - Picker sheet

/// Compact modal option menu mounted by the root Settings view.
/// The menu stays compact while a full-screen scrim cleanly separates it
/// from the disabled two-pane settings focus graph beneath it.
/// Selecting an option updates the binding and dismisses; Menu cancels.
struct TVSettingsPickerSheet: View {
    let title: LocalizedStringResource
    let options: [TVSettingsOption]
    @Binding var selection: String
    var subtitlePreviewAppearance: SubtitleAppearance? = nil
    var allowsSelection = true
    var disabledMessage: LocalizedStringResource? = nil
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.resetFocus) private var resetFocus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Namespace private var pickerFocusScope
    @FocusState private var focusedOptionID: String?
    @State private var isClosing = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.siloBackground.opacity(0.88)
                    .ignoresSafeArea()

                pickerCard(
                    width: min(760, geometry.size.width - 240),
                    height: min(
                        max(preferredCardHeight, 390),
                        min(760, geometry.size.height - 160)
                    )
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .preferredColorScheme(.dark)
        .focusScope(pickerFocusScope)
        .focusSection()
        .onExitCommand(perform: close)
        .onDisappear { isClosing = true }
        .onChange(of: focusedOptionID) { _, value in
            if allowsSelection, value == nil, !isClosing {
                claimFocus()
            }
        }
    }

    private func pickerCard(width: CGFloat, height: CGFloat) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 30, style: .continuous)

        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.system(size: 42, weight: .bold))
                        .foregroundStyle(Color.siloOnSurface)
                        .accessibilityAddTraits(.isHeader)

                    Text(.settingsPickerChooseOption)
                        .font(.system(size: 19))
                        .foregroundStyle(Color.siloSecondaryText)
                }

                Spacer(minLength: 12)

                Label(.settingsPickerMenuToClose, systemImage: "arrow.uturn.backward")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.055), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
                }
            }

            if let disabledMessage {
                TVSettingsFooter(disabledMessage)
            }

            if let subtitlePreviewAppearance {
                TVSettingsSubtitlePreview(
                    appearance: previewAppearance(from: subtitlePreviewAppearance)
                )
            }

            Rectangle()
                .fill(Color.siloChromeRestingBorder)
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(options) { option in
                            TVSettingsPickerOptionRow(
                                option: option,
                                isSelected: option.id == selection,
                                focusedOptionID: $focusedOptionID
                            ) {
                                selection = option.id
                                close()
                            }
                            .id(option.id)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                }
                .contentMargins(.vertical, 8, for: .scrollContent)
                .scrollIndicators(options.count > 7 ? .automatic : .hidden)
                // Picker rows scale and cast a small shadow on focus. Keep
                // those layers inside the list viewport so scrolling cannot
                // paint over the header or beyond the card.
                .clipped()
                .onAppear {
                    guard allowsSelection else {
                        focusedOptionID = nil
                        return
                    }
                    claimFocus()
                    scrollToFocusedOption(with: proxy, animated: false)
                }
                .onChange(of: allowsSelection) { _, enabled in
                    guard enabled else {
                        focusedOptionID = nil
                        return
                    }
                    claimFocus()
                    scrollToFocusedOption(with: proxy, animated: false)
                }
                .onChange(of: focusedOptionID) { _, _ in
                    scrollToFocusedOption(with: proxy)
                }
                .onChange(of: selection) { _, _ in
                    scrollToFocusedOption(with: proxy)
                }
            }
            .disabled(!allowsSelection)
        }
        .padding(30)
        .frame(width: width, height: height, alignment: .top)
        .background(cardShape.fill(Color.siloSurfaceElevated.opacity(0.98)))
        // Clip child layers first, then add the border and outer card shadow.
        // This preserves the floating dialog while containing scroll content.
        .clipShape(cardShape)
        .overlay {
            cardShape.strokeBorder(
                Color.siloChromeSelectedBorder.opacity(0.9),
                lineWidth: 1
            )
        }
        .shadow(color: .black.opacity(0.58), radius: 48, y: 22)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.settingsPickerOptionsLabel(AppLanguage.string(title, locale: locale))))
    }

    private var preferredCardHeight: CGFloat {
        let chromeHeight: CGFloat = subtitlePreviewAppearance == nil ? 158 : 344
        let disabledMessageHeight: CGFloat = disabledMessage == nil ? 0 : 72
        let rowsHeight = options.reduce(CGFloat(0)) { $0 + estimatedRowHeight(for: $1) }
        return chromeHeight + disabledMessageHeight + rowsHeight
    }

    /// Per-row height estimate including the list gap. Detail text wraps at
    /// the card's fixed ~590pt text column, roughly 54 characters of 20pt
    /// system text per line; rounding lines up leaves breathing room below
    /// the last row instead of clipping a wrapped description.
    private func estimatedRowHeight(for option: TVSettingsOption) -> CGFloat {
        if let detail = option.detail {
            let detailLines = max(1.0, (Double(AppLanguage.string(detail, locale: locale).count) / 54).rounded(.up))
            return 88 + CGFloat(detailLines) * 26
        }
        return option.previewFontName != nil ? 88 : 72
    }

    private func focusSelection() {
        focusedOptionID = options.first { $0.id == selection }?.id ?? options.first?.id
    }

    private func claimFocus() {
        guard allowsSelection, !isClosing else { return }
        focusSelection()
        Task { @MainActor in
            await Task.yield()
            guard allowsSelection, !isClosing else { return }
            resetFocus(in: pickerFocusScope)
            focusSelection()
        }
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    private func previewAppearance(from base: SubtitleAppearance) -> SubtitleAppearance {
        let previewID = focusedOptionID ?? selection
        guard let fontFamily = SubtitleFontFamilyPreset(rawValue: previewID) else {
            return base
        }
        var copy = base
        copy.fontFamily = fontFamily
        return copy
    }

    private func scrollToFocusedOption(with proxy: ScrollViewProxy, animated: Bool = true) {
        guard allowsSelection else { return }
        let targetID = focusedOptionID ?? options.first { $0.id == selection }?.id ?? options.first?.id
        guard let targetID else { return }
        if animated, !reduceMotion {
            withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
        } else {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }
}

private struct TVSettingsPickerOptionRow: View {
    let option: TVSettingsOption
    let isSelected: Bool
    @FocusState.Binding var focusedOptionID: String?
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label)
                        .font(.system(size: 27, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)

                    if let detail = option.detail {
                        Text(detail)
                            .font(.system(size: 20))
                            .opacity(0.72)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let previewFontName = option.previewFontName {
                        Text(.settingsPickerSubtitleSample)
                            .font(.custom(previewFontName, size: 22))
                            .lineLimit(1)
                            .opacity(0.72)
                    }
                }

                Spacer(minLength: 0)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .opacity(isSelected ? 1 : 0)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle(isSelected: isSelected))
        .focused($focusedOptionID, equals: option.id)
        .accessibilityLabel(Text(option.label))
        .accessibilityHint(option.detail.map { Text($0) } ?? Text(verbatim: ""))
        .accessibilityValue(isSelected ? Text(.settingsMenuSelected) : Text(verbatim: ""))
    }
}

// MARK: - Subtitle preview

/// Rounded-card wrapper over the shared `SubtitleAppearancePreview`.
struct TVSettingsSubtitlePreview: View {
    let appearance: SubtitleAppearance
    var brightnessPercent: Int = SubtitleBrightness.maxPercent

    var body: some View {
        SubtitleAppearancePreview(appearance: appearance, brightnessPercent: brightnessPercent)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
#endif
