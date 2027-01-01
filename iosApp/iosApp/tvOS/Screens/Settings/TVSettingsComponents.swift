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

/// Compact inline label and optional full name for a segmented choice.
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
        .init(id: $0, label: SiloQualityPresets.resolutionLabel($0))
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

    static func subtitleLanguage(
        _ languages: [PlaybackLanguageOption],
        language: String,
        key: SettingKey = .playbackSubtitleLanguage
    ) -> [TVSettingsOption] {
        languageOptions(
            languages,
            language: language,
            key: key,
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

    static let fontFamily: [TVSettingsOption] =
        SubtitleFontFamilyPreset.allCases.map {
            .init(id: $0.rawValue, label: .verbatim($0.label), previewFontName: $0.assFontName)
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

    static let backgroundStyle: [TVSettingsOption] =
        SubtitleBackgroundStylePreset.selectableCases.map { .init(id: $0.rawValue, label: $0.labelResource) }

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
            label: configuration.label,
            isPressed: configuration.isPressed,
            isDestructive: isDestructive,
            isSelected: isSelected
        )
    }
}

private struct TVSettingsPaneRowBody<Label: View>: View {
    let label: Label
    var isPressed = false
    var isDestructive = false
    var isSelected = false
    var controlFocused: Bool?
    @Environment(\.isFocused) private var buttonFocused
    private var isFocused: Bool { controlFocused ?? buttonFocused }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        label
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundColor(foreground)
            .background(shape.fill(backgroundFill))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .scaleEffect(isPressed ? 0.985 : (isFocused ? 1.012 : 1))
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
    /// For a page without the caption bar that explains the focused row.
    var detail: LocalizedStringResource? = nil
    let isOn: Bool
    var isCustom: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 25, weight: .medium))
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 20))
                            .opacity(0.68)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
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

/// The same ordered list drives direct changes and the Select card. A hold
/// previews the choices locally so it sends just one preference on release.
struct TVSettingsChoiceRow: View {
    let request: TVSettingsPickerRequest
    var value: LocalizedStringResource? = nil
    var isCustom = false
    var segments: [TVSegmentedOption<String>] = []
    var onPreview: ((String?) -> Void)? = nil
    var presentPicker: ((TVSettingsPickerRequest) -> Void)? = nil

    @FocusState private var focused: Bool
    @State private var preview: String?
    @State private var showingCard = false
    @State private var pendingChoice: String?

    private var current: String { preview ?? request.stepID }

    private var label: LocalizedStringResource {
        if preview == nil, let value { return value }
        return TVSettingsOptions.label(for: current, in: request.options)
    }

    var body: some View {
        Button(action: openCard) {
            HStack(spacing: 12) {
                Text(request.title)
                    .font(.system(size: 25, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if isCustom { TVSettingsCustomBadge() }
                Spacer(minLength: 8)
                TVSettingsArrows(focused: focused, atStart: atStart, atEnd: atEnd) {
                    if segments.isEmpty {
                        Text(label)
                            .font(.system(size: 23))
                            .opacity(focused ? 1 : 0.68)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    } else {
                        TVSettingsSegments(options: segments, selection: current, isFocused: focused)
                    }
                }
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused($focused)
        .modifier(TVSettingsAdjustment(focused: focused, adjust: step, release: commitPreview))
        .onChange(of: focused) { _, active in if !active { preview = nil } }
        .onChange(of: preview) { _, id in onPreview?(id) }
        .onDisappear { if preview != nil { onPreview?(nil) } }
        .accessibilityIdentifier(request.title.key)
        .accessibilityLabel(Text(request.title))
        .accessibilityValue(Text(label))
        .tvFocusCover(isPresented: showingCard, onDismiss: commitCard) {
            TVSettingsPickerSheet(
                title: request.title,
                options: request.options,
                selection: Binding(get: { request.selection.wrappedValue }, set: { pendingChoice = $0 }),
                onDismiss: { showingCard = false }
            )
        }
    }

    private func openCard() {
        guard preview == nil else { return }
        if let presentPicker {
            presentPicker(request)
        } else {
            showingCard = true
        }
    }

    private var atStart: Bool { request.stepOptions.first?.id.caseInsensitiveCompare(current) == .orderedSame }
    private var atEnd: Bool { request.stepOptions.last?.id.caseInsensitiveCompare(current) == .orderedSame }

    private func step(increasing: Bool, repeating: Bool) -> Bool {
        guard let next = request.stepOptions.neighbor(of: current, increasing: increasing) else { return false }
        if repeating {
            preview = next
        } else {
            request.selection.wrappedValue = next
        }
        return true
    }

    private func commitPreview(cancelled: Bool) {
        defer { preview = nil }
        guard !cancelled, let preview, focused, request.stepOptions.contains(where: { $0.id == preview }) else { return }
        request.selection.wrappedValue = preview
    }

    // The chosen setting may itself require a follow-up (Always needs a language).
    private func commitCard() {
        guard let pendingChoice else { return }
        self.pendingChoice = nil
        request.selection.wrappedValue = pendingChoice
    }
}

struct TVSettingsSegmentedRow<ID: RawRepresentable & Hashable>: View where ID.RawValue == String {
    let title: LocalizedStringResource
    var isCustom: Bool = false
    let options: [TVSegmentedOption<ID>]
    let selection: ID
    var onPreview: ((String?) -> Void)? = nil
    let onSelect: (ID) -> Void

    var body: some View {
        TVSettingsChoiceRow(
            request: TVSettingsPickerRequest(
                title: title,
                options: options.map { .init(id: $0.id.rawValue, label: $0.accessibilityLabel ?? $0.label) },
                selection: Binding(
                    get: { selection.rawValue },
                    set: { id in
                        guard let option = options.first(where: { $0.id.rawValue == id }), option.id != selection else { return }
                        onSelect(option.id)
                    }
                )
            ),
            isCustom: isCustom,
            segments: options.map { TVSegmentedOption(id: $0.id.rawValue, label: $0.label) },
            onPreview: onPreview
        )
    }
}

private struct TVSettingsSegments: View {
    let options: [TVSegmentedOption<String>]
    let selection: String
    let isFocused: Bool

    var body: some View {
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

/// Mounted only on the focused row. Native focus owns vertical travel and Back.
private struct TVSettingsAdjustment: ViewModifier {
    let focused: Bool
    let adjust: (_ increasing: Bool, _ repeating: Bool) -> Bool
    var release: ((_ cancelled: Bool) -> Void)? = nil
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var enabled
    @State private var held: TVPressCaptureView.ArrowDirection?

    func body(content: Content) -> some View {
        let row = content
            .background {
                if focused && enabled {
                    TVDirectionalPressGestureView(
                        isActive: true,
                        onSwipeStep: { held == nil && adjust(increasing($0), true) },
                        onSwipeEnd: { if held == nil { release?($0) } },
                        onArrowTap: { if held == nil { _ = adjust(increasing($0), false) } },
                        onArrowHoldBegin: { held = $0 },
                        onArrowHoldEnd: { direction, cancelled in
                            guard held == direction else { return }
                            held = nil
                            release?(cancelled)
                        }
                    )
                    .task(id: held) {
                        guard let held else { return }
                        while !Task.isCancelled, adjust(increasing(held), true) {
                            try? await Task.sleep(for: .milliseconds(120))
                        }
                    }
                    .onDisappear { held = nil }
                }
            }
        // A choice button already exposes its full list to VoiceOver. The
        // adjustable trait would replace its default activation.
        if release != nil {
            row
        } else {
            row.accessibilityAdjustableAction { direction in
                guard enabled else { return }
                switch direction {
                case .increment: _ = adjust(true, false)
                case .decrement: _ = adjust(false, false)
                @unknown default: break
                }
            }
        }
    }

    private func increasing(_ direction: TVPressCaptureView.ArrowDirection) -> Bool {
        (direction == .right) == (layoutDirection == .leftToRight)
    }
}

private struct TVSettingsArrows<Content: View>: View {
    let focused: Bool
    let atStart: Bool
    let atEnd: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            arrow("chevron.backward", dimmed: atStart)
            content()
            arrow("chevron.forward", dimmed: atEnd)
        }
    }

    private func arrow(_ name: String, dimmed: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .opacity(focused ? (dimmed ? 0.2 : 1) : 0)
            .accessibilityHidden(true)
    }
}

struct TVSettingsSwatchRow: View {
    let title: LocalizedStringResource
    let colors: [(hex: String, label: String)]
    @Binding var selectedHex: String
    @FocusState private var focused: Bool
    // Keep a synced custom color reachable while trying the presets.
    @State private var customHex: String?

    private var normalizedHex: String { selectedHex.lowercased() }

    private var choices: [TVSettingsOption] {
        TVSettingsOptions.colorOptions(colors, including: customHex ?? normalizedHex)
    }

    var body: some View {
        TVSettingsPaneRowBody(label: swatches, controlFocused: focused)
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .accessibilityElement()
            .accessibilityIdentifier(title.key)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(TVSettingsOptions.label(for: selectedHex, in: choices)))
            .modifier(TVSettingsAdjustment(focused: focused, adjust: { increasing, _ in
                guard let next = choices.neighbor(of: selectedHex, increasing: increasing) else { return false }
                selectedHex = next
                return true
            }))
            .onChange(of: focused) { _, active in
                customHex = active && !colors.contains(where: { $0.hex == normalizedHex }) ? normalizedHex : nil
            }
    }

    private var swatches: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 25, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 8)
            TVSettingsArrows(focused: focused, atStart: choices.first?.id == normalizedHex, atEnd: choices.last?.id == normalizedHex) {
                HStack(spacing: 9) {
                    ForEach(choices) { color in
                        let selected = color.id == normalizedHex
                        Circle()
                            .fill(Color(hex: color.id))
                            .frame(width: 22, height: 22)
                            .overlay {
                                Circle().strokeBorder(focused ? Color.black.opacity(0.28) : Color.white.opacity(0.26))
                            }
                            .overlay {
                                if selected {
                                    Circle().stroke(focused ? Color.siloSettingsCanvas : Color.white, lineWidth: 3)
                                        .padding(-3)
                                }
                            }
                    }
                }
            }
        }
    }
}

/// An adjustable focus target with no Select action.
struct TVSettingsPercentRow: View {
    let title: LocalizedStringResource
    let range: ClosedRange<Int>
    @Binding var value: Int
    @FocusState private var focused: Bool
    var stops: [Int]? = nil
    var zeroIsOff = false

    private var valueLabel: LocalizedStringResource {
        zeroIsOff && value == 0 ? .settingsOff : .verbatim(LocaleFormat.percent(value))
    }

    var body: some View {
        TVSettingsPaneRowBody(
            label: TVSettingsPercentLabel(title: title, value: value, range: range, isFocused: focused, valueLabel: valueLabel),
            controlFocused: focused
        )
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .accessibilityElement()
        .accessibilityIdentifier(title.key)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(valueLabel))
        .modifier(TVSettingsAdjustment(focused: focused, adjust: { increasing, _ in
            guard let next = Self.neighbor(of: value, in: range, increasing: increasing, stops: stops) else { return false }
            value = next
            return true
        }))
    }

    // A synced value can fall between stops. Move to the next stop
    // in the requested direction, leaving the original untouched on focus.
    static func neighbor(of value: Int, in range: ClosedRange<Int>, increasing: Bool, stops: [Int]? = nil) -> Int? {
        let stops = stops ?? SubtitleAppearance.opacityPickerValues(
            current: value, lowest: range.lowerBound, step: 5
        )
        return increasing ? stops.first { $0 > value } : stops.last { $0 < value }
    }
}

private struct TVSettingsPercentLabel: View {
    let title: LocalizedStringResource
    let value: Int
    let range: ClosedRange<Int>
    let isFocused: Bool
    let valueLabel: LocalizedStringResource

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 25, weight: .medium))
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 10)

            TVSettingsArrows(focused: isFocused, atStart: value <= range.lowerBound, atEnd: value >= range.upperBound) {
                GeometryReader { geometry in
                    let fraction = CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
                    let position = geometry.size.width * min(1, max(0, fraction))
                    ZStack(alignment: .leading) {
                        Capsule().opacity(0.2)
                        Capsule().frame(width: position)
                        Circle()
                            .frame(width: isFocused ? 20 : 14, height: isFocused ? 20 : 14)
                            .position(x: position, y: geometry.size.height / 2)
                    }
                    .animation(.easeOut(duration: 0.12), value: value)
                }
                .frame(minWidth: 90, idealWidth: 180, maxWidth: 180, maxHeight: 7)
            }

            Text(valueLabel)
                .font(.system(size: 22, weight: .semibold))
                .monospacedDigit()
                .frame(minWidth: 64, alignment: .trailing)
        }
    }
}

/// Contextual caption bar anchored at the bottom of the tvOS
/// Settings detail pane. Purely passive: derived from `@FocusState` with zero
/// focus interception.
struct TVSettingsContextualCaptionBar: View {
    let text: String
    let hint: String?

    var body: some View {
        HStack(spacing: 18) {
            Text(verbatim: text)
                .font(.system(size: 22))
                .foregroundStyle(Color.siloSettingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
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
    let cancel: () -> Void
    let confirm: () -> Void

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
                    .frame(width: 260)
                    .focused($focusedAction, equals: .cancel)

                    Button(action: confirm) {
                        Text(confirmTitle)
                            .font(.system(size: 24, weight: .semibold))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                    .buttonStyle(TVSettingsPaneRowStyle(isDestructive: isDestructive))
                    .frame(width: 260)
                    .focused($focusedAction, equals: .confirm)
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
    let onDismiss: () -> Void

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

                TVSettingsPickerCardLayout(maxHeight: min(760, geometry.size.height - 160)) {
                    pickerCard(width: min(760, geometry.size.width - 240))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .preferredColorScheme(.dark)
        .focusScope(pickerFocusScope)
        .focusSection()
        // Without this the engine opens the sheet on its first option.
        .defaultFocus($focusedOptionID, selectedOptionID, priority: .userInitiated)
        .onExitCommand(perform: close)
        .onDisappear { isClosing = true }
        .onChange(of: focusedOptionID) { _, value in
            if value == nil, !isClosing {
                claimFocus()
            }
        }
    }

    private func pickerCard(width: CGFloat) -> some View {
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
        }
        .padding(30)
        .frame(width: width)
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

    private func focusSelection() {
        focusedOptionID = selectedOptionID
    }

    private var selectedOptionID: String? {
        options.first { $0.id.caseInsensitiveCompare(selection) == .orderedSame }?.id
            ?? options.first?.id
    }

    private func claimFocus() {
        guard !isClosing else { return }
        focusSelection()
        Task { @MainActor in
            await Task.yield()
            guard !isClosing else { return }
            resetFocus(in: pickerFocusScope)
            focusSelection()
        }
    }

    private func close() {
        guard !isClosing else { return }
        isClosing = true
        onDismiss()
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
        guard let targetID = focusedOptionID ?? selectedOptionID else { return }
        if animated, !reduceMotion {
            withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
        } else {
            proxy.scrollTo(targetID, anchor: .center)
        }
    }
}

/// Makes the card as tall as its header and options, up to `maxHeight`.
/// Past that, the option list scrolls.
private struct TVSettingsPickerCardLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let card = subviews.first else { return .zero }
        let ideal = card.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, max(0, maxHeight)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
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
