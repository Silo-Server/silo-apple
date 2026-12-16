#if os(tvOS)
import SwiftUI

struct HUDDropdownOption: Identifiable, Hashable {
    let id: String
    let label: String
    var colorHex: String? = nil
}

enum HUDPickerOptions {
    // Computed on each read, so the labels follow the app's language.
    static var subtitleSizes: [HUDDropdownOption] {
        SubtitleFontSizePreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    static var subtitlePositions: [HUDDropdownOption] {
        SubtitlePositionPreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    static func boolLabel(_ value: Bool) -> LocalizedStringResource {
        value ? .optionsOn : .optionsOff
    }

    static func delayLabel(_ milliseconds: Int) -> String {
        if milliseconds == 0 { return LocaleFormat.integer(0) + " ms" }
        return (milliseconds > 0 ? "+" : "") + LocaleFormat.integer(milliseconds) + " ms"
    }

    static func delayOptions(
        from lowerBound: Int,
        through upperBound: Int,
        by step: Int,
        including currentValue: Int
    ) -> [HUDDropdownOption] {
        var values = Array(stride(from: lowerBound, through: upperBound, by: step))
        values.append(currentValue)
        return Set(values)
            .sorted()
            .map { .init(id: String($0), label: delayLabel($0)) }
    }
}

/// The row to return to travels with the dialog it opened.
struct HUDPickerPresentation<Field: Hashable>: Identifiable {
    let id = UUID()
    let returnField: Field
    let title: LocalizedStringResource
    let options: [HUDDropdownOption]
    let selection: String
    let onSelect: (String) -> Void
}

/// Modal option list over a dimmed, `.disabled` pane — disabling the
/// background is what keeps focus contained in here. Movement and
/// keep-visible scrolling are native; focus is seeded onto the current
/// selection when the dialog appears.
struct HUDPickerDialog<Field: Hashable>: View {
    let presentation: HUDPickerPresentation<Field>
    let onClose: () -> Void
    var onCommit: (() -> Void)? = nil

    @FocusState private var focusedOptionID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(presentation.title)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: presentation.options.count > 7) {
                    VStack(spacing: 4) {
                        ForEach(presentation.options) { option in
                            HUDPickerOptionRow(
                                option: option,
                                isSelected: isSelected(option)
                            ) {
                                presentation.onSelect(option.id)
                                (onCommit ?? onClose)()
                            }
                            .focused($focusedOptionID, equals: option.id)
                            .id(option.id)
                        }
                    }
                }
                .frame(maxHeight: 520)
                .modifier(HUDPaneEntry {
                    if let initialFocusID {
                        proxy.scrollTo(initialFocusID, anchor: .center)
                        focusedOptionID = initialFocusID
                    }
                })
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 28)
        .frame(width: 620, alignment: .topLeading)
        .tvPlayerGlassPanel()
        .focusSection()
        .defaultFocus($focusedOptionID, initialFocusID)
        .onExitCommand(perform: onClose)
        .transition(.scale(scale: 0.96).combined(with: .opacity))
    }

    private func isSelected(_ option: HUDDropdownOption) -> Bool {
        option.id.caseInsensitiveCompare(presentation.selection) == .orderedSame
    }

    private var initialFocusID: String? {
        presentation.options.first(where: isSelected)?.id ?? presentation.options.first?.id
    }
}

struct HUDPickerOptionRow: View {
    let option: HUDDropdownOption
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HUDPickerOptionLabel(option: option, isSelected: isSelected)
        }
        .buttonStyle(HUDRowButtonStyle(isSelected: isSelected))
        .accessibilityLabel(option.label)
        .accessibilityValue(isSelected ? Text(.playerMenuSelected) : Text(verbatim: ""))
    }
}

struct HUDPickerOptionLabel: View {
    let option: HUDDropdownOption
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 14) {
            if let colorHex = option.colorHex {
                HUDColorSwatch(hex: colorHex)
            }
            Text(option.label)
                .font(.system(size: 24, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 12)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .semibold))
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

struct HUDColorSwatch: View {
    let hex: String

    var body: some View {
        Circle()
            .fill(Color(hex: hex))
            .frame(width: 18, height: 18)
            .overlay(Circle().stroke(Color.white.opacity(0.45), lineWidth: 1))
    }
}
#endif
