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

/// Option item for a single-button inline segmented cycle row on tvOS.
struct TVSegmentedOption<ID: Hashable>: Identifiable {
    let id: ID
    let label: LocalizedStringResource
    var accessibilityLabel: LocalizedStringResource? = nil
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
        [.init(
            id: PlaybackPrefSentinel.originalLanguage,
            label: .verbatim(SettingPresentationMetadata.audioLanguageUnsetLabel(language: language))
        )]
            + languages.map { .init(id: $0.code, label: .verbatim($0.label)) }
    }

    /// The device's audio language choices: "Use Profile Setting", then
    /// "Original language", then each language.
    static func deviceAudioLanguage(
        _ languages: [PlaybackLanguageOption],
        language: String
    ) -> [TVSettingsOption] {
        [useProfileSetting] + audioLanguage(languages, language: language)
    }

    static let bufferAhead: [TVSettingsOption] =
        BufferAheadMode.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

    static let deinterlaceMode: [TVSettingsOption] =
        DeinterlacePreference.allCases.map { .init(id: $0.rawValue, label: .verbatim($0.label)) }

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
        [SubtitleMode.off, .auto, .always].map { .init(id: $0.rawValue, label: .verbatim($0.displayLabel)) }

    static let subtitleSize: [TVSettingsOption] =
        SubtitleFontSizePreset.allCases.map { .init(id: $0.rawValue, label: $0.labelResource) }

    static func fontFamily(including current: SubtitleFontFamilyPreset) -> [TVSettingsOption] {
        SubtitleFontFamilyPreset.choices(including: current).map {
            .init(id: $0.rawValue, label: .verbatim($0.label), previewFontName: $0.assFontName)
        }
    }

    static func colorOptions(
        _ colors: [(hex: String, label: String)],
        including currentHex: String
    ) -> [TVSettingsOption] {
        let normalized = currentHex.lowercased()
        var options = colors.map { TVSettingsOption(id: $0.hex, label: .verbatim($0.label)) }
        if !colors.contains(where: { $0.hex.caseInsensitiveCompare(normalized) == .orderedSame }) {
            options.insert(TVSettingsOption(id: normalized, label: .verbatim(normalized.uppercased())), at: 0)
        }
        return options
    }

    static let fontColor: [TVSettingsOption] =
        SubtitleAppearance.fontColors.map { .init(id: $0.hex, label: .verbatim($0.label)) }

    static let outlineColor: [TVSettingsOption] =
        SubtitleAppearance.outlineColors.map { .init(id: $0.hex, label: .verbatim($0.label)) }

    static let backgroundStyle: [TVSettingsOption] =
        SubtitleBackgroundStylePreset.selectableCases.map { .init(id: $0.rawValue, label: $0.labelResource) }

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
        SubtitlePositionPreset.allCases.map { .init(id: $0.rawValue, label: $0.labelResource) }

    static func label(for id: String, in options: [TVSettingsOption]) -> LocalizedStringResource {
        options.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })?.label ?? .verbatim("—")
    }
}

// MARK: - Rail row style

/// Theatre Glass left-rail row: translucent glass selected highlight at rest,
/// crisp white platter with `#060608` ink on focus.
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
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundColor(foreground)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(fill)
            )
            .overlay {
                if isSelected && !isFocused && !isDestructive {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                }
            }
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.012 : 1))
            .shadow(
                color: isFocused ? Color.black.opacity(0.55) : .clear,
                radius: 20,
                y: 8
            )
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    private var foreground: Color {
        if isDestructive {
            return isFocused ? .white : .siloSettingsDanger
        }
        return isFocused ? .siloSettingsCanvas : .siloSettingsTextPrimary
    }

    private var fill: Color {
        if isDestructive && isFocused { return .siloSettingsDanger }
        if isFocused { return Color(hex: "#F4F4F7") }
        if isSelected { return Color.white.opacity(0.095) }
        return .clear
    }
}

// MARK: - Pane row style

/// Theatre Glass open detail-pane row: single-layer faint translucent glass
/// with hairline specular contour at rest, `#F4F4F7` focused platter with
/// `#060608` dark ink on focus.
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
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        configuration.label
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundColor(foreground)
            .background(shape.fill(backgroundFill))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.985 : (isFocused ? 1.012 : 1))
            .shadow(
                color: isFocused ? Color.black.opacity(0.55) : .clear,
                radius: 22,
                y: 9
            )
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    private var foreground: Color {
        if isDestructive {
            return isFocused ? .siloErrorFocused : .siloSettingsDanger
        }
        return isFocused ? .siloSettingsCanvas : .siloSettingsTextPrimary
    }

    private var backgroundFill: Color {
        if isFocused { return Color(hex: "#F4F4F7") }
        if isSelected { return Color.white.opacity(0.095) }
        return Color.siloSettingsGlass
    }

    private var borderColor: Color {
        if isFocused { return .clear }
        if isSelected { return Color.white.opacity(0.16) }
        return Color.siloSettingsGlassBorder
    }
}

// MARK: - Green #30D158 Switch Pill & Custom Badge

/// Inline green `#30D158` switch pill rendered at the trailing edge of boolean
/// tvOS settings rows (`silo-design/decisions/011-switch-style.md`).
/// Stays legible on both resting dark glass and white focused platters.
struct TVSettingsSwitchPill: View {
    let isOn: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(trackFill)
                .frame(width: 64, height: 34)
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(trackStroke, lineWidth: 1)
                }

            Circle()
                .fill(Color.white)
                .frame(width: 26, height: 26)
                .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
                .padding(4)
        }
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: isOn)
        .accessibilityHidden(true)
    }

    private var trackFill: Color {
        if isOn {
            return Color.siloSwitchOn
        }
        return isFocused ? Color.black.opacity(0.26) : Color.white.opacity(0.18)
    }

    private var trackStroke: Color {
        if isOn {
            return isFocused ? Color.black.opacity(0.12) : Color.white.opacity(0.18)
        }
        return isFocused ? Color.black.opacity(0.14) : Color.white.opacity(0.10)
    }
}

/// Quiet `Custom` indicator on Playback rows overridden for this Apple TV.
struct TVSettingsCustomBadge: View {
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Text(.settingsPlaybackCustomBadge)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(isFocused ? Color.siloSettingsCanvas.opacity(0.76) : Color.siloSettingsTextSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(isFocused ? Color.black.opacity(0.10) : Color.white.opacity(0.09))
            )
    }
}

// MARK: - Pane rows

/// Picker row: title, optional `Custom` badge, current value, chevron.
/// Activating it presents the focus-isolated option sheet or opens a page.
struct TVSettingsPickerRow: View {
    let title: LocalizedStringResource
    /// Nil for a row that only opens a page.
    var value: LocalizedStringResource? = nil
    var isCustom: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Text(title)
                    .font(.system(size: 25, weight: .medium))
                    .lineLimit(1)
                if isCustom {
                    TVSettingsCustomBadge()
                }
                Spacer(minLength: 16)
                if let value {
                    Text(value)
                        .font(.system(size: 23))
                        .opacity(0.68)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Image(systemName: "chevron.forward")
                    .font(.system(size: 17, weight: .semibold))
                    .opacity(0.5)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityIdentifier(title.key)
    }
}

/// One-press boolean row with an inline green `#30D158` switch pill.
/// Click flips the value immediately; Left still returns cleanly to the rail.
struct TVSettingsToggleRow: View {
    let title: LocalizedStringResource
    let isOn: Bool
    var isCustom: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Text(title)
                    .font(.system(size: 25, weight: .medium))
                    .lineLimit(1)
                if isCustom {
                    TVSettingsCustomBadge()
                }
                Spacer(minLength: 16)
                TVSettingsSwitchPill(isOn: isOn)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityIdentifier(title.key)
        .accessibilityValue(Text(isOn ? LocalizedStringResource.settingsOn : .settingsOff))
        .accessibilityAddTraits(.isToggle)
    }
}

/// Single-button inline segmented pill row for 2–4 discrete options on tvOS.
///
/// Keeping the entire row as ONE native focusable `Button` obeys
/// `docs/tvos-focus.md`: Left from any detail row ALWAYS returns cleanly to
/// the selected category in the rail without horizontal focus traps, while
/// Select cycles immediately through the visible pills.
struct TVSettingsSegmentedCycleRow<ID: Hashable>: View {
    let title: LocalizedStringResource
    var isCustom: Bool = false
    let options: [TVSegmentedOption<ID>]
    let selection: ID
    let onSelect: (ID) -> Void

    var body: some View {
        Button(action: cycleToNext) {
            TVSettingsSegmentedCycleRowContent(
                title: title,
                isCustom: isCustom,
                options: options,
                selection: selection
            )
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityIdentifier(title.key)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(selectedAccessibilityLabel))
    }

    private var selectedAccessibilityLabel: LocalizedStringResource {
        let match = options.first(where: { $0.id == selection })
        return match?.accessibilityLabel ?? match?.label ?? .verbatim("")
    }

    private func cycleToNext() {
        guard !options.isEmpty else { return }
        if let index = options.firstIndex(where: { $0.id == selection }) {
            let nextIndex = (index + 1) % options.count
            onSelect(options[nextIndex].id)
        } else {
            onSelect(options[0].id)
        }
    }
}

private struct TVSettingsSegmentedCycleRowContent<ID: Hashable>: View {
    let title: LocalizedStringResource
    let isCustom: Bool
    let options: [TVSegmentedOption<ID>]
    let selection: ID
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 25, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if isCustom {
                    TVSettingsCustomBadge()
                }
            }

            Spacer(minLength: 14)

            HStack(spacing: 4) {
                ForEach(options) { option in
                    let isSelected = option.id == selection
                    Text(option.label)
                        .font(.system(size: 19, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(pillForeground(isSelected: isSelected))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(pillBackground)
                            }
                        }
                }
            }
            .padding(4)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isFocused ? Color.black.opacity(0.11) : Color.black.opacity(0.36))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.black.opacity(0.08) : Color.white.opacity(0.08),
                        lineWidth: 1
                    )
            }
        }
    }

    private var pillBackground: Color {
        isFocused ? Color.siloSettingsCanvas : Color.white.opacity(0.20)
    }

    private func pillForeground(isSelected: Bool) -> Color {
        if isSelected {
            return .white
        }
        return isFocused ? Color.siloSettingsCanvas.opacity(0.65) : Color.siloSettingsTextSecondary
    }
}

/// Single-button row displaying inline color swatches for subtitle text, box,
/// and outline colors. Activating it opens the focus-isolated color picker.
struct TVSettingsSwatchRow: View {
    let title: LocalizedStringResource
    let colors: [(hex: String, label: String)]
    let selectedHex: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TVSettingsSwatchRowContent(
                title: title,
                colors: colors,
                selectedHex: selectedHex
            )
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityIdentifier(title.key)
        .accessibilityValue(Text(verbatim: selectedColorLabel))
    }

    private var selectedColorLabel: String {
        colors.first(where: { $0.hex.caseInsensitiveCompare(selectedHex) == .orderedSame })?.label
            ?? selectedHex.uppercased()
    }
}

private struct TVSettingsSwatchRowContent: View {
    let title: LocalizedStringResource
    let colors: [(hex: String, label: String)]
    let selectedHex: String
    @Environment(\.isFocused) private var isFocused

    private var displayedColors: [(hex: String, label: String)] {
        let normalized = selectedHex.lowercased()
        if colors.contains(where: { $0.hex.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return colors
        }
        return [(normalized, normalized.uppercased())] + colors
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.system(size: 25, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 14)

            HStack(spacing: 9) {
                ForEach(displayedColors, id: \.hex) { color in
                    let isSelected = color.hex.caseInsensitiveCompare(selectedHex) == .orderedSame
                    Circle()
                        .fill(Color(hex: color.hex))
                        .frame(width: 22, height: 22)
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    isSelected
                                        ? (isFocused ? Color.siloSettingsCanvas : Color.white)
                                        : (isFocused ? Color.black.opacity(0.28) : Color.white.opacity(0.26)),
                                    lineWidth: isSelected ? 2.5 : 1.25
                                )
                        }
                        .scaleEffect(isSelected ? 1.15 : 1)
                }
            }

            Image(systemName: "chevron.forward")
                .font(.system(size: 17, weight: .semibold))
                .opacity(0.5)
        }
    }
}

/// Single-button stepped percentage row displaying a 10-segment visual meter
/// and tabular percentage value. Activating it opens the picker sheet with
/// off-list values preserved losslessly.
struct TVSettingsMeterRow: View {
    let title: LocalizedStringResource
    let value: Int
    let range: ClosedRange<Int>
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TVSettingsMeterRowContent(title: title, value: value, range: range)
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .accessibilityIdentifier(title.key)
        .accessibilityValue(Text(verbatim: LocaleFormat.percent(value)))
    }
}

private struct TVSettingsMeterRowContent: View {
    let title: LocalizedStringResource
    let value: Int
    let range: ClosedRange<Int>
    @Environment(\.isFocused) private var isFocused

    private var filledSegments: Int {
        guard range.upperBound > range.lowerBound else { return 10 }
        let clamped = max(range.lowerBound, min(range.upperBound, value))
        if clamped == 0 { return 0 }
        let fraction = Double(clamped - range.lowerBound) / Double(range.upperBound - range.lowerBound)
        return max(1, min(10, Int((fraction * 10).rounded())))
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 25, weight: .medium))
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 10)

            HStack(spacing: 3) {
                ForEach(0..<10, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(segmentFill(filled: index < filledSegments))
                        .frame(width: 10, height: 7)
                }
            }

            Text(verbatim: LocaleFormat.percent(value))
                .font(.system(size: 22, weight: .semibold))
                .monospacedDigit()
                .frame(minWidth: 64, alignment: .trailing)

            Image(systemName: "chevron.forward")
                .font(.system(size: 17, weight: .semibold))
                .opacity(0.5)
        }
    }

    private func segmentFill(filled: Bool) -> Color {
        if filled {
            return isFocused ? Color.siloSettingsCanvas : Color.white.opacity(0.86)
        }
        return isFocused ? Color.black.opacity(0.16) : Color.white.opacity(0.14)
    }
}

/// Contextual caption bar anchored at the bottom of the tvOS
/// Settings detail pane. Purely passive: derived from `@FocusState` with zero
/// focus interception.
struct TVSettingsContextualCaptionBar: View {
    let text: String?
    let hint: String?

    var body: some View {
        HStack(spacing: 18) {
            if let text, !text.isEmpty {
                Text(verbatim: text)
                    .font(.system(size: 22))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if let hint, !hint.isEmpty {
                Text(verbatim: hint)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.siloSettingsTextTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 10)
        .frame(minHeight: 68)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.siloSettingsCanvas.opacity(0.94))
        .overlay(Color.white.opacity(0.035))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.siloSettingsDivider)
                .frame(height: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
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
                .font(.system(size: 25, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 16)
            Text(value)
                .font(.system(size: 23))
                .monospacedDigit()
                .opacity(0.68)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundColor(.siloSettingsTextPrimary)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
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
            .font(.system(size: 21, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .tracking(1.1)
            .textCase(.uppercase)
            .foregroundStyle(Color.siloSettingsTextSecondary)
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 4)
    }
}

/// Explanatory caption under a section's rows (used sparingly for errors or
/// modal notices; everyday row captions live in the anchored bottom bar).
struct TVSettingsFooter: View {
    let text: LocalizedStringResource

    init(_ text: LocalizedStringResource) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 22))
            .foregroundColor(.siloSettingsTextSecondary)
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
        .foregroundColor(.siloSettingsDanger)
        .padding(.horizontal, 24)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(.settingsWarningLabel(AppLanguage.string(text, locale: locale))))
    }
}

// MARK: - Confirmation overlay

/// Settings-styled confirmation used instead of the native tvOS alert, whose
/// app-wide tint can leave focused Cancel text without contrast.
struct TVSettingsConfirmationOverlay: View {
    let title: LocalizedStringResource
    var message: LocalizedStringResource? = nil
    var cancelTitle: LocalizedStringResource = .commonCancel
    let confirmTitle: LocalizedStringResource
    var isDestructive = true
    var additionalDestructiveTitle: LocalizedStringResource? = nil
    let cancel: () -> Void
    let confirm: () -> Void
    var additionalDestructiveAction: (() -> Void)? = nil

    @FocusState private var focusedAction: Action?

    var body: some View {
        ZStack {
            Color.black.opacity(0.68)
                .ignoresSafeArea()
                .onTapGesture(perform: cancel)

            VStack(spacing: 28) {
                VStack(spacing: 12) {
                    Text(title)
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundColor(.siloSettingsTextPrimary)

                    if let message {
                        Text(message)
                            .font(.system(size: 22))
                            .foregroundColor(.siloSettingsTextSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 820)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 16) {
                    Button(action: cancel) {
                        Text(cancelTitle)
                            .font(.system(size: 24, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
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
                    .buttonStyle(TVSettingsPaneRowStyle(isDestructive: isDestructive))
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
                    .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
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

// MARK: - URL QR handoff (Privacy Policy & Source Code)

/// Apple TV has no general-purpose web browser, so HTTPS links present a QR
/// handoff modal instead.
struct TVURLQROverlay: View {
    let title: LocalizedStringResource
    let systemImage: String
    let prompt: LocalizedStringResource
    let url: URL
    let dismiss: () -> Void

    @FocusState private var isDoneFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.78)
                .ignoresSafeArea()

            HStack(spacing: 54) {
                QRCodeView(
                    content: url.absoluteString,
                    size: 320
                )
                .padding(22)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 24))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 22) {
                    Image(systemName: systemImage)
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .accessibilityHidden(true)

                    Text(title)
                        .font(.system(size: 42, weight: .bold))
                        .foregroundStyle(Color.siloSettingsTextPrimary)

                    Text(prompt)
                        .font(.system(size: 23))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(url.absoluteString)
                        .font(.system(size: 20, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .accessibilityValue(url.absoluteString)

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
                    .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
            }
            .focusSection()
            .defaultFocus($isDoneFocused, true, priority: .userInitiated)
        }
        .onAppear { isDoneFocused = true }
        .onExitCommand(perform: dismiss)
    }
}

struct TVPrivacyPolicyOverlay: View {
    let dismiss: () -> Void

    var body: some View {
        TVURLQROverlay(
            title: .settingsAboutPrivacyPolicy,
            systemImage: "hand.raised.fill",
            prompt: .settingsPrivacyPolicyScanPrompt,
            url: SiloLegalLinks.privacyPolicy,
            dismiss: dismiss
        )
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
                Color.siloSettingsCanvas.opacity(0.88)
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
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .accessibilityAddTraits(.isHeader)

                    Text(.settingsPickerChooseOption)
                        .font(.system(size: 19))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                }

                Spacer(minLength: 12)

                Label(.settingsPickerMenuToClose, systemImage: "arrow.uturn.backward")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.055), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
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
                .fill(Color.siloSettingsDivider)
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(options) { option in
                            TVSettingsPickerOptionRow(
                                option: option,
                                isSelected: option.id.caseInsensitiveCompare(selection) == .orderedSame,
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
        .clipShape(cardShape)
        .overlay {
            cardShape.strokeBorder(
                Color.white.opacity(0.14),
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

    private func estimatedRowHeight(for option: TVSettingsOption) -> CGFloat {
        if let detail = option.detail {
            let detailLines = max(1.0, (Double(AppLanguage.string(detail, locale: locale).count) / 54).rounded(.up))
            return 88 + CGFloat(detailLines) * 26
        }
        return option.previewFontName != nil ? 88 : 72
    }

    private func focusSelection() {
        focusedOptionID = options.first { $0.id.caseInsensitiveCompare(selection) == .orderedSame }?.id
            ?? options.first?.id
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
        let targetID = focusedOptionID
            ?? options.first { $0.id.caseInsensitiveCompare(selection) == .orderedSame }?.id
            ?? options.first?.id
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
                    .foregroundStyle(isSelected ? Color.siloSwitchOn : .clear)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle(isSelected: isSelected))
        .focused($focusedOptionID, equals: option.id)
        .accessibilityIdentifier("picker.\(option.id)")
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
    var height: CGFloat = 148
    var showsBackdrop: Bool = true

    var body: some View {
        SubtitleAppearancePreview(
            appearance: appearance,
            brightnessPercent: brightnessPercent,
            height: height,
            showsBackdrop: showsBackdrop
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
#endif
