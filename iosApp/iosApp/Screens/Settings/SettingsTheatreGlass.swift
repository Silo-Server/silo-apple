#if !os(tvOS)
import SwiftUI

// MARK: - Green #30D158 switch (silo-design/decisions/011-switch-style.md)

/// Custom `#30D158` green switch toggle style so macOS switches render in
/// Silo's canonical green rather than falling back to macOS's monochrome
/// accent tint. Exposes the entire row (label + toggle state) as one unified
/// accessible switch element for VoiceOver.
struct SiloGreenSwitchToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                configuration.isOn.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                configuration.label
                Spacer(minLength: 8)
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule(style: .continuous)
                        .fill(configuration.isOn ? Color.siloSwitchOn : Color.siloSettingsSwitchOff)
                        .frame(width: 42, height: 24)
                        .overlay {
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    Color.white.opacity(configuration.isOn ? 0.14 : 0.08),
                                    lineWidth: 1
                                )
                        }

                    Circle()
                        .fill(Color.white)
                        .frame(width: 20, height: 20)
                        .shadow(color: Color.black.opacity(0.4), radius: 2, y: 1)
                        .padding(2)
                }
                .opacity(isEnabled ? 1 : 0.45)
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(Text(configuration.isOn ? LocalizedStringResource.settingsOn : .settingsOff))
    }
}

extension View {
    @ViewBuilder
    func siloSettingsSwitchStyle() -> some View {
        #if os(macOS)
        self.toggleStyle(SiloGreenSwitchToggleStyle())
        #else
        self.tint(.siloSwitchOn)
        #endif
    }
}

// MARK: - Theatre Glass Scroll Container

/// Scroll container for Theatre Glass settings screens. Adapts horizontal
/// gutters on iPhone, iPad split detail panes, and macOS Settings windows.
struct TheatreGlassScrollPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                content
            }
            .frame(maxWidth: 620, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .background { SettingsBackdrop() }
    }
}

// MARK: - Single-Layer Glass Section

/// Single-layer dark translucent glass group with a 1px top specular hairline
/// and zero double-boxing.
struct TheatreGlassSection<Content: View>: View {
    var title: LocalizedStringResource? = nil
    var footer: LocalizedStringResource? = nil
    var footerColor: Color = .siloSettingsTextTertiary
    @ViewBuilder let content: Content

    private let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .tracking(0.2)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .padding(.horizontal, 6)
            }

            VStack(spacing: 0) {
                content
            }
            .background(Color.siloSettingsGlass, in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
            }
            .overlay(alignment: .top) {
                // 1px top specular hairline clipped to the group's rounded contour.
                LinearGradient(
                    colors: [Color.siloSettingsGlassSpecular, Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 1.5)
                .clipShape(shape)
                .allowsHitTesting(false)
            }
            .clipShape(shape)

            if let footer {
                Text(footer)
                    .font(.subheadline)
                    .foregroundStyle(footerColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
            }
        }
    }
}

/// Hairline internal divider between rows inside a `TheatreGlassSection`.
struct TheatreGlassDivider: View {
    var inset: CGFloat = 14

    var body: some View {
        Rectangle()
            .fill(Color.siloSettingsDivider)
            .frame(height: 1)
            .padding(.horizontal, inset)
            .accessibilityHidden(true)
    }
}

/// Quiet monochrome glass icon chip for overview and rail rows.
struct TheatreGlassIconChip: View {
    let systemImage: String
    var isHighlighted: Bool = false
    var size: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Image(systemName: systemImage)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(isHighlighted ? Color.white : Color.siloSettingsTextPrimary.opacity(0.84))
            .frame(width: size, height: size)
            .background(
                isHighlighted ? Color.white.opacity(0.16) : Color.white.opacity(0.065),
                in: shape
            )
            .overlay {
                shape.strokeBorder(
                    Color.white.opacity(isHighlighted ? 0.22 : 0.08),
                    lineWidth: 1
                )
            }
            .accessibilityHidden(true)
    }
}

/// Quiet subtle capsule indicator shown on device-overridden Playback rows.
struct TheatreGlassCustomBadge: View {
    var body: some View {
        Text(.settingsPlaybackCustomBadge)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.siloSettingsTextSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.085), in: Capsule())
    }
}

// MARK: - Glass Rows

/// Keep the title and value together when they fit. Give each its own
/// line for larger text, longer translations or narrow detail panes.
struct SettingsLabelValue<Label: View, Value: View>: View {
    @ViewBuilder let label: Label
    @ViewBuilder let value: Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                label.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                value.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 5) {
                label
                value
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SettingsRowText: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource?
    var value: LocalizedStringResource?
    var isCustom = false
    var destructive = false

    private var heading: some View {
        Text(title)
            #if os(macOS)
            .font(.title3.weight(.medium))
            #else
            .font(.body.weight(.medium))
            #endif
            .foregroundStyle(destructive ? Color.siloSettingsDanger : Color.siloSettingsTextPrimary)
    }

    private var label: some View {
        Group {
            if isCustom {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        heading
                        TheatreGlassCustomBadge()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        heading
                        TheatreGlassCustomBadge()
                    }
                }
            } else {
                heading
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let value {
                SettingsLabelValue {
                    label
                } value: {
                    Text(value)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                }
            } else {
                label
            }
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
}

struct TheatreGlassToggleRow: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var isCustom: Bool = false
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsRowText(title: title, subtitle: subtitle, isCustom: isCustom)
        }
        .siloSettingsSwitchStyle()
        .accessibilityIdentifier(title.key)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: 46)
    }
}

struct TheatreGlassInfoRow: View {
    let title: LocalizedStringResource
    let value: LocalizedStringResource

    var body: some View {
        SettingsRowText(title: title, value: value)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 46)
            .accessibilityElement(children: .combine)
    }
}

struct TheatreGlassActionRow: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var systemImage: String? = nil
    var isDestructive: Bool = false
    var showsChevron: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let systemImage { TheatreGlassIconChip(systemImage: systemImage) }
                SettingsRowText(title: title, subtitle: subtitle, destructive: isDestructive)
                if showsChevron {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.siloSettingsTextTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 46, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(title.key)
    }
}

struct TheatreGlassNavigationRow<Destination: View>: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var systemImage: String? = nil
    var value: LocalizedStringResource? = nil
    var isCustom: Bool = false
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink(destination: destination) {
            TheatreGlassNavigationLabel(
                title: title, subtitle: subtitle, systemImage: systemImage, value: value, isCustom: isCustom
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(title.key)
    }
}

struct TheatreGlassNavigationLabel: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var systemImage: String? = nil
    var value: LocalizedStringResource? = nil
    var isCustom: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            if let systemImage {
                TheatreGlassIconChip(systemImage: systemImage)
            }
            SettingsRowText(title: title, subtitle: subtitle, value: value, isCustom: isCustom)
            Image(systemName: "chevron.forward")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.siloSettingsTextTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 46, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - Inline Segmented Pill Control

struct TheatreGlassSegmentedOption<ID: Hashable>: Identifiable {
    let id: ID
    let label: LocalizedStringResource
}

/// Inline segmented pill track for 2–5 discrete options (`Poster size`,
/// `Theme music`, `Next episode`, `Skip intros`, `Lower quality when buffering`,
/// `Subtitle mode`, `Font size`, `Background style`, `Position`).
struct TheatreGlassSegmentedRow<ID: Hashable>: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var isCustom: Bool = false
    let options: [TheatreGlassSegmentedOption<ID>]
    @Binding var selection: ID

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SettingsRowText(title: title, subtitle: subtitle, isCustom: isCustom)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { choices(stacked: false) }
                VStack(spacing: 3) { choices(stacked: true) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(title))
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black.opacity(0.36))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.075), lineWidth: 1)
            }
            .opacity(isEnabled ? 1 : 0.45)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func choices(stacked: Bool) -> some View {
        ForEach(options) { option in
            let selected = option.id == selection
            Button {
                if !selected { selection = option.id }
            } label: {
                HStack(spacing: 6) {
                    Text(option.label)
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .fixedSize(horizontal: !stacked, vertical: true)
                        .multilineTextAlignment(.leading)
                    if stacked {
                        Spacer(minLength: 0)
                        if selected {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                }
                .foregroundStyle(selected ? Color.white : Color.siloSettingsTextSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Color.white.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(title.key).\(option.id)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

// MARK: - Inline Color Swatches

/// Inline circular color swatches for subtitle text, box background, and outline.
/// Preserves any off-list hex stored by another client as an extra swatch (`gpt-17`).
struct TheatreGlassSwatchRow: View {
    let title: LocalizedStringResource
    let colors: [(hex: String, label: String)]
    @Binding var selection: String

    @Environment(\.isEnabled) private var isEnabled

    private var displayedColors: [(hex: String, label: String)] {
        let normalized = selection.lowercased()
        if colors.contains(where: { $0.hex.lowercased() == normalized }) {
            return colors
        }
        return [(normalized, normalized.uppercased())] + colors
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SettingsLabelValue {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
            } value: {
                if let match = displayedColors.first(where: { $0.hex.caseInsensitiveCompare(selection) == .orderedSame }) {
                    Text(verbatim: match.label)
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(displayedColors, id: \.hex) { color in
                        let isSelected = color.hex.caseInsensitiveCompare(selection) == .orderedSame
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) {
                                selection = color.hex
                            }
                        } label: {
                            Circle()
                                .fill(Color(hex: color.hex))
                                .frame(width: 24, height: 24)
                                .overlay {
                                    Circle()
                                        .strokeBorder(
                                            isSelected ? Color.white : Color.white.opacity(0.22),
                                            lineWidth: isSelected ? 2.5 : 1.25
                                        )
                                }
                                .padding(2.5)
                                .overlay {
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 1.5)
                                    }
                                }
                                .overlay {
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.black, .white)
                                            .font(.system(size: 16, weight: .bold))
                                            .accessibilityHidden(true)
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(title) + Text(", ") + Text(verbatim: color.label))
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 1)
            }
            .opacity(isEnabled ? 1 : 0.45)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

/// A row that changes a number one step at a time.
struct TheatreGlassStepperRow: View {
    let title: LocalizedStringResource
    let value: Int
    let range: ClosedRange<Int>
    let display: (Int) -> String
    let onChange: (Int) -> Void

    var body: some View {
        Stepper(value: Binding(get: { value }, set: onChange), in: range) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
                Spacer(minLength: 8)
                Text(verbatim: display(value))
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.siloSettingsTextSecondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }
}

// MARK: - Unified Percentage Stepper (replaces PercentField, lossless for off-list values)

/// Stepped percentage control for Text opacity, Background opacity, and
/// SDR/HDR/Dolby Vision brightness. Displays any off-list stored integer
/// verbatim without snapping on render (`gpt-17`), and lets the viewer step
/// with `-`/`+`, tap a bar segment, or pick from the menu.
struct TheatreGlassPercentStepperRow: View {
    let title: LocalizedStringResource
    let range: ClosedRange<Int>
    let step: Int
    let value: Int
    let onCommit: (Int) -> Void

    @Environment(\.isEnabled) private var isEnabled

    private var barValues: [Int] {
        // 10 clean visual stops from lowest to 100.
        let count = 10
        let span = range.upperBound - range.lowerBound
        return (0..<count).map { index in
            if index == count - 1 { return range.upperBound }
            let raw = range.lowerBound + (span * index) / (count - 1)
            let snapped = ((raw + step / 2) / step) * step
            return max(range.lowerBound, min(range.upperBound, snapped))
        }
    }

    private var pickerValues: [Int] {
        let lowestGrid = range.lowerBound == 1 ? step : range.lowerBound
        return SubtitleAppearance.opacityPickerValues(current: value, lowest: lowestGrid, step: step)
    }

    private func stepDown() {
        let next: Int
        if value % step == 0 {
            next = max(range.lowerBound, value - step)
        } else {
            next = max(range.lowerBound, (value / step) * step)
        }
        if next != value { onCommit(next) }
    }

    private func stepUp() {
        let next: Int
        if value % step == 0 {
            next = min(range.upperBound, value + step)
        } else {
            next = min(range.upperBound, ((value / step) + 1) * step)
        }
        if next != value { onCommit(next) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SettingsLabelValue {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
            } value: {
                Menu {
                    ForEach(pickerValues, id: \.self) { percent in
                        Button {
                            onCommit(percent)
                        } label: {
                            if percent == value {
                                Label(LocaleFormat.percent(percent), systemImage: "checkmark")
                            } else {
                                Text(verbatim: LocaleFormat.percent(percent))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: LocaleFormat.percent(value))
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(verbatim: LocaleFormat.percent(value)))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: stepUp()
                    case .decrement: stepDown()
                    @unknown default: break
                    }
                }
            }

            HStack(spacing: 8) {
                stepButton(systemImage: "minus", disabled: value <= range.lowerBound, action: stepDown)
                    .accessibilityLabel(Text(verbatim: "\(AppLanguage.string(title)) −"))

                HStack(spacing: 4) {
                    ForEach(Array(barValues.enumerated()), id: \.offset) { _, stop in
                        let filled = value >= stop && (stop > 0 || value > 0)
                        Button {
                            onCommit(stop)
                        } label: {
                            Capsule(style: .continuous)
                                .fill(filled ? Color.white.opacity(0.84) : Color.white.opacity(0.12))
                                .frame(height: 6)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    }
                }

                stepButton(systemImage: "plus", disabled: value >= range.upperBound, action: stepUp)
                    .accessibilityLabel(Text(verbatim: "\(AppLanguage.string(title)) +"))
            }
            .opacity(isEnabled ? 1 : 0.45)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .accessibilityElement(children: .contain)
    }

    private func stepButton(systemImage: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(disabled ? Color.siloSettingsTextTertiary : Color.siloSettingsTextPrimary)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - Theatre Glass Picker Row & Choice List

struct TheatreGlassPickerRow: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource? = nil
    var isCustom: Bool = false
    let value: LocalizedStringResource
    let options: [SettingsChoice]
    @Binding var selection: String

    var body: some View {
        #if os(macOS)
        SettingsLabelValue {
            SettingsRowText(title: title, subtitle: subtitle, isCustom: isCustom)
        } value: {
            Menu {
                ForEach(options) { option in
                    Button {
                        selection = option.id
                    } label: {
                        if option.id == selection {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(value)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.095), lineWidth: 1)
                }
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(value))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: 46)
        #else
        TheatreGlassNavigationRow(
            title: title,
            subtitle: subtitle,
            value: value,
            isCustom: isCustom
        ) {
            TheatreGlassChoiceList(title: title, options: options, selection: $selection)
        }
        #endif
    }
}

#if !os(macOS)
struct TheatreGlassChoiceList: View {
    let title: LocalizedStringResource
    let options: [SettingsChoice]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TheatreGlassScrollPage {
            TheatreGlassSection {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    if index > 0 {
                        TheatreGlassDivider()
                    }
                    Button {
                        selection = option.id
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(option.label)
                                .font(.body.weight(option.id == selection ? .semibold : .regular))
                                .foregroundStyle(Color.siloSettingsTextPrimary)
                            Spacer(minLength: 16)
                            if option.id == selection {
                                Image(systemName: "checkmark")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Color.siloSwitchOn)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 46, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option.id == selection ? .isSelected : [])
                    .accessibilityIdentifier("\(title.key).\(option.id)")
                }
            }
        }
        .navigationTitle(Text(title))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
    }
}
#endif

// MARK: - Pinned Live Subtitle Preview Card

/// Cinema-frame subtitle preview with `SDR | HDR | Dolby Vision` dynamic-range
/// chips and luminance badge. Pinned above the Subtitles scroll body on iOS,
/// iPadOS, and macOS.
struct TheatreGlassSubtitlePreview: View {
    let appearance: SubtitleAppearance
    let offersBrightness: Bool
    let brightnessPercent: Int
    @Binding var previewRange: SubtitleDynamicRange
    let placement: SubtitlePlacement
    let measurement: SubtitleStackMeasurement

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let layout = typeSize >= .xLarge
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(ZStackLayout(alignment: .top))
        layout {
            ZStack {
                cinemaStillBackdrop
                SubtitleAppearancePreview(
                    appearance: appearance,
                    brightnessPercent: brightnessPercent,
                    height: 154,
                    showsBackdrop: false,
                    placement: placement,
                    measurement: measurement
                )
            }
            .frame(height: 154)
            .clipped()

            SettingsLabelValue {
                rangeChips
            } value: {
                if offersBrightness {
                    Text(verbatim: LocaleFormat.percent(brightnessPercent))
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.siloSettingsTextPrimary.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        }
                }
            }
            .padding(9)
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
    }

    private var rangeChips: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 2))
            : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            ForEach(SubtitleDynamicRange.allCases) { range in
                let isSelected = range == previewRange
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        previewRange = range
                    }
                } label: {
                    Text(chipLabel(for: range))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.siloSettingsCanvas : Color.siloSettingsTextPrimary.opacity(0.72))
                        .padding(.horizontal, 7)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.white.opacity(0.94))
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(2.5)
        .background(Color.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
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

    private var cinemaStillBackdrop: some View {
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

/// Theatre Glass banner for inline warnings, offline/unavailable states, or notices.
struct TheatreGlassNoticeCard: View {
    let message: String
    var systemImage: String = "info.circle"
    var tint: Color = .siloSettingsTextSecondary

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .font(.callout.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(verbatim: message)
                .font(.subheadline)
                .foregroundStyle(Color.siloSettingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.035))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 1)
        }
    }
}

/// Theatre Glass held-changes recovery card shared across Settings screens.
struct TheatreGlassHeldChangesCard: View {
    let retry: () async -> Void
    let discard: () async -> Void
    var message: String = HeldSettingChange.message

    var body: some View {
        TheatreGlassSection(
            title: .settingsHeldChangeHeader,
            footer: .verbatim(message)
        ) {
            TheatreGlassActionRow(title: .settingsHeldChangeTryAgain) {
                Task { await retry() }
            }
            TheatreGlassDivider()
            TheatreGlassActionRow(title: .settingsHeldChangeDiscard, isDestructive: true) {
                Task { await discard() }
            }
        }
    }
}
#endif
