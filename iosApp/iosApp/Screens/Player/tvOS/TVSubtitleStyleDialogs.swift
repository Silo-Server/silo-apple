#if os(tvOS)
import SwiftUI

struct TVSubtitleAppearanceDialog: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void

    @Environment(\.locale) private var locale

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case close
        case matchSystem
        case style
        case font
        case size
        case textColor
        case textOpacity
        case outlineToggle
        case outlineColor
        case backgroundColor
        case opacity
        case position
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.playerHudAppearanceEyebrow)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(.white.opacity(0.55))
                        Text(.playerHudStyleAndColors)
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    closeButton
                }

                ScrollView(showsIndicators: true) {
                    VStack(spacing: 2) {
                        HUDToggleRow(
                            label: .playerSubtitlesUseDeviceSettings,
                            isOn: viewModel.settings.subtitleMatchesSystemAppearance
                        ) { enabled in
                            viewModel.setSubtitleMatchesSystemAppearance(enabled)
                        }
                        .focused($focusedField, equals: .matchSystem)
                        .id(Field.matchSystem)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleBackgroundStyle,
                            value: viewModel.settings.subtitleAppearance.backgroundStyle.label
                        ) {
                            presentPicker(
                                for: .style,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleStyle,
                                    options: Self.backgroundStyleOptions,
                                    selection: viewModel.settings.subtitleAppearance.backgroundStyle.rawValue,
                                    onSelect: { value in
                                        if let style = SubtitleBackgroundStylePreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance {
                                                $0.backgroundStyle = style
                                                if style == .box && $0.backgroundOpacity == 0 {
                                                    $0.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                                                }
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .style)
                        .id(Field.style)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleFont,
                            value: viewModel.settings.subtitleAppearance.fontFamily.label
                        ) {
                            presentPicker(
                                for: .font,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleFont,
                                    options: Self.fontFamilyOptions,
                                    selection: viewModel.settings.subtitleAppearance.fontFamily.rawValue,
                                    onSelect: { value in
                                        if let font = SubtitleFontFamilyPreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.fontFamily = font }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .font)
                        .id(Field.font)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleSize,
                            value: viewModel.settings.subtitleAppearance.fontSize.label
                        ) {
                            presentPicker(
                                for: .size,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleSize,
                                    options: HUDPickerOptions.subtitleSizes,
                                    selection: viewModel.settings.subtitleAppearance.fontSize.rawValue,
                                    onSelect: { value in
                                        if let size = SubtitleFontSizePreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.fontSize = size }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .size)
                        .id(Field.size)

                        HUDSettingRow(
                            label: .playerHudAppearanceText,
                            value: label(for: viewModel.settings.subtitleAppearance.fontColor, in: Self.fontColorOptions),
                            colorHex: viewModel.settings.subtitleAppearance.fontColor
                        ) {
                            presentPicker(
                                for: .textColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerTextColor,
                                    options: Self.fontColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.fontColor,
                                    onSelect: { value in
                                        viewModel.updateSubtitleAppearance { $0.fontColor = value }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .textColor)
                        .id(Field.textColor)

                        if viewModel.settings.offersSubtitleTextOpacity {
                            HUDSettingRow(label: .playerSubtitlesStyleTextOpacityLabel, value: textOpacityLabel) {
                                presentPicker(
                                    for: .textOpacity,
                                    HUDPickerPresentation(
                                        title: .playerSubtitlesStyleTextOpacityLabel,
                                        options: Self.opacityOptions(
                                            current: viewModel.settings.subtitleAppearance.textOpacity,
                                            lowest: 25
                                        ),
                                        selection: String(viewModel.settings.subtitleAppearance.textOpacity),
                                        onSelect: { value in
                                            if let opacity = Int(value) {
                                                viewModel.updateSubtitleAppearance { $0.textOpacity = opacity }
                                            }
                                        }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .textOpacity)
                            .id(Field.textOpacity)
                        }

                        HUDToggleRow(
                            label: .playerSubtitlesStyleTextOutline,
                            isOn: viewModel.settings.subtitleAppearance.textOutline
                        ) { enabled in
                            viewModel.updateSubtitleAppearance { $0.textOutline = enabled }
                        }
                        .focused($focusedField, equals: .outlineToggle)
                        .id(Field.outlineToggle)

                        HUDSettingRow(
                            label: .playerHudSubtitleOutline,
                            value: viewModel.settings.subtitleAppearance.textOutline
                                ? label(for: viewModel.settings.subtitleAppearance.textOutlineColor, in: Self.outlineColorOptions)
                                : "—",
                            colorHex: viewModel.settings.subtitleAppearance.textOutline
                                ? viewModel.settings.subtitleAppearance.textOutlineColor
                                : nil
                        ) {
                            presentPicker(
                                for: .outlineColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerOutlineColor,
                                    options: Self.outlineColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.textOutlineColor,
                                    onSelect: { value in
                                        // Picking a color turns the outline on.
                                        viewModel.updateSubtitleAppearance {
                                            $0.textOutlineColor = value
                                            $0.textOutline = true
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .outlineColor)
                        .id(Field.outlineColor)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleBackground,
                            value: viewModel.settings.subtitleAppearance.backgroundStyle == .box
                                ? label(for: viewModel.settings.subtitleAppearance.backgroundColor, in: Self.backgroundColorOptions)
                                : "—",
                            colorHex: viewModel.settings.subtitleAppearance.backgroundStyle == .box
                                ? viewModel.settings.subtitleAppearance.backgroundColor
                                : nil
                        ) {
                            presentPicker(
                                for: .backgroundColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerBackgroundColor,
                                    options: Self.backgroundColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.backgroundColor,
                                    onSelect: { value in
                                        // Picking a color switches the style to Box.
                                        viewModel.updateSubtitleAppearance {
                                            $0.backgroundColor = value
                                            $0.backgroundStyle = .box
                                            if $0.backgroundOpacity == 0 {
                                                $0.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .backgroundColor)
                        .id(Field.backgroundColor)

                        HUDSettingRow(label: .playerSubtitlesStyleOpacity, value: opacityLabel) {
                            presentPicker(
                                for: .opacity,
                                HUDPickerPresentation(
                                    title: .playerSubtitlesStyleBackgroundOpacityLabel,
                                    options: Self.opacityOptions(
                                        current: viewModel.settings.subtitleAppearance.backgroundOpacity,
                                        lowest: 0
                                    ),
                                    selection: String(viewModel.settings.subtitleAppearance.backgroundOpacity),
                                    onSelect: { value in
                                        if let opacity = Int(value) {
                                            viewModel.updateSubtitleAppearance {
                                                $0.backgroundOpacity = opacity
                                                if opacity > 0 {
                                                    $0.backgroundStyle = .box
                                                }
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .opacity)
                        .id(Field.opacity)

                        HUDSettingRow(
                            label: .playerSubtitlesStylePosition,
                            value: viewModel.settings.subtitleAppearance.position.label
                        ) {
                            presentPicker(
                                for: .position,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitlePosition,
                                    options: HUDPickerOptions.subtitlePositions,
                                    selection: viewModel.settings.subtitleAppearance.position.rawValue,
                                    onSelect: { value in
                                        if let position = SubtitlePositionPreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.position = position }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .position)
                        .id(Field.position)
                    }
                    .padding(.trailing, 8)
                }
                .frame(maxHeight: 560)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .frame(width: 720, alignment: .topLeading)
            .tvPlayerGlassPanel()
            .focusSection()
            .defaultFocus($focusedField, .style)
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
        // Defensive: the picker's own exit handler consumes Menu while it has
        // focus, but if focus ever escapes it we still want Menu to close the
        // picker, not tear down the whole dialog.
        .onExitCommand(perform: activePicker == nil ? onClose : closePicker)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            HUDCloseButtonLabel()
        }
        .buttonStyle(HUDCircleButtonStyle())
        .focused($focusedField, equals: .close)
        .accessibilityLabel(Text(.playerHudCloseAppearance))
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

    private var opacityLabel: String {
        guard viewModel.settings.subtitleAppearance.backgroundStyle == .box,
              viewModel.settings.subtitleAppearance.backgroundOpacity > 0 else {
            return AppLanguage.string(.optionsOff, locale: locale)
        }
        return LocaleFormat.percent(viewModel.settings.subtitleAppearance.backgroundOpacity)
    }

    private var textOpacityLabel: String {
        LocaleFormat.percent(viewModel.settings.subtitleAppearance.textOpacity)
    }

    private func label(for id: String, in options: [HUDDropdownOption]) -> String {
        options.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }?.label ?? id
    }

    // The option lists are computed on each read, so their labels follow
    // the app's language.
    private static var backgroundStyleOptions: [HUDDropdownOption] {
        SubtitleBackgroundStylePreset.selectableCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    private static var fontFamilyOptions: [HUDDropdownOption] {
        SubtitleFontFamilyPreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    /// 25-point steps from `lowest`, plus the current value when another
    /// client stored one between them. Text opacity starts at 25 (the schema's
    /// floor is 1, which is invisible); background opacity starts at Off.
    private static func opacityOptions(current: Int, lowest: Int) -> [HUDDropdownOption] {
        SubtitleAppearance.opacityPickerValues(current: current, lowest: lowest, step: 25)
            .map { .init(id: String($0), label: $0 == 0 ? AppLanguage.string(.optionsOff) : LocaleFormat.percent($0)) }
    }

    private static var fontColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.fontColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }

    private static var outlineColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.outlineColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }

    private static var backgroundColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.backgroundColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }
}

struct TVSubtitleBrightnessDialog: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    /// The playing range first, fixed for as long as the dialog is open: rows must not move under the
    /// focused one when the engine publishes a new range (docs/tvos-focus.md).
    @State private var orderedRanges: [SubtitleDynamicRange]

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    init(viewModel: PlayerViewModel, onClose: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onClose = onClose
        let active = viewModel.activeDynamicRange
        _orderedRanges = State(initialValue: [active] + SubtitleDynamicRange.allCases.filter { $0 != active })
    }

    private enum Field: Hashable {
        case close
        case deviceOverride
        case range(SubtitleDynamicRange)
    }

    private var matchesSystem: Bool {
        viewModel.settings.subtitleMatchesSystemAppearance
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.playerSubtitlesBrightness)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(.white.opacity(0.55))
                            .textCase(.uppercase)
                        Text(.playerSubtitlesBrightnessActiveRange(
                            AppLanguage.string(viewModel.activeDynamicRange.shortLabelResource, locale: locale)
                        ))
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                    }
                    Spacer()
                    closeButton
                }

                ScrollView(showsIndicators: true) {
                    VStack(spacing: 2) {
                        ForEach(orderedRanges) { range in
                            let isActive = range == viewModel.activeDynamicRange
                            let rangeLabel = AppLanguage.string(range.shortLabelResource, locale: locale)
                            let title: LocalizedStringResource = isActive
                                ? .playerSubtitlesBrightnessActiveRange(rangeLabel)
                                : range.settingsLabelResource
                            HUDSettingRow(
                                label: title,
                                value: matchesSystem
                                    ? AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
                                    : LocaleFormat.percent(viewModel.settings.subtitleBrightness[range])
                            ) {
                                guard !matchesSystem else { return }
                                presentPicker(
                                    for: .range(range),
                                    HUDPickerPresentation(
                                        title: title,
                                        options: Self.brightnessOptions(current: viewModel.settings.subtitleBrightness[range]),
                                        selection: String(viewModel.settings.subtitleBrightness[range]),
                                        onSelect: { value in
                                            if let percent = Int(value) {
                                                viewModel.updateSubtitleBrightness { $0[range] = percent }
                                            }
                                        }
                                    )
                                )
                            }
                            .disabled(matchesSystem)
                            .opacity(matchesSystem ? 0.45 : 1)
                            .focused($focusedField, equals: .range(range))
                            .id(Field.range(range))
                        }

                        HUDToggleRow(
                            label: .playerHudOnlyOnThisAppleTv,
                            isOn: viewModel.settings.subtitleUsesDeviceBrightnessOverride
                        ) { enabled in
                            Task { await viewModel.setSubtitleBrightnessDeviceOverrideEnabled(enabled) }
                        }
                        .disabled(matchesSystem)
                        .opacity(matchesSystem ? 0.45 : 1)
                        .focused($focusedField, equals: .deviceOverride)
                        .id(Field.deviceOverride)

                        Text(matchesSystem
                             ? LocalizedStringResource.playerSubtitlesDeviceStyleNote
                             : .playerSubtitlesBrightnessNote)
                            .font(.system(size: 17))
                            .foregroundStyle(.white.opacity(0.55))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                    }
                    .padding(.trailing, 8)
                }
                .frame(maxHeight: 500)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .frame(width: 720, alignment: .topLeading)
            .tvPlayerGlassPanel()
            .focusSection()
            .defaultFocus($focusedField, matchesSystem ? .close : .range(orderedRanges[0]))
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
        .onExitCommand(perform: activePicker == nil ? onClose : closePicker)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            HUDCloseButtonLabel()
        }
        .buttonStyle(HUDCircleButtonStyle())
        .focused($focusedField, equals: .close)
        .accessibilityLabel(Text(.commonDone))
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

    private static func brightnessOptions(current: Int) -> [HUDDropdownOption] {
        SubtitleBrightness.pickerValues(current: current, step: 10)
            .map { .init(id: String($0), label: LocaleFormat.percent($0)) }
    }
}
#endif
