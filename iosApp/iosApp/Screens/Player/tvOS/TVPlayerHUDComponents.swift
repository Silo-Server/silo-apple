#if os(tvOS)
import SwiftUI

extension EnvironmentValues {
    @Entry var isTVChannelMenu = false
}

/// The presenting controls are disabled while the menu owns focus. Give the
/// new rows a turn to mount, including when tvOS returns from sleep.
struct HUDPaneEntry: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    @State private var wakeCount = 0
    let focus: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: phase) { _, newPhase in
            if newPhase == .active { wakeCount += 1 }
        }
        .task(id: wakeCount) {
            guard enabled else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            focus()
        }
    }
}

/// Measure the eager stack inside the scroll view so a two-track menu hugs
/// its rows and a long list scrolls without changing the focus hierarchy.
struct HUDMenuList<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat?
    @Environment(\.isTVChannelMenu) private var isChannel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18, content: content)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    contentHeight = $0
                }
        }
        .frame(width: 530, height: min(contentHeight ?? 540, 540))
        .padding(20)
        .tvPlayerGlassPanel(isDialog: false, tint: isChannel ? .black.opacity(0.4) : nil)
    }
}

// MARK: - Shared column header

struct HUDPaneColumn<Content: View>: View {
    @Environment(\.isTVChannelMenu) private var isChannel
    let header: LocalizedStringResource
    let containsRows: Bool
    let content: () -> Content

    init(_ header: LocalizedStringResource, containsRows: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.header = header
        self.containsRows = containsRows
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: containsRows ? 8 : 14) {
            Text(header)
                .font(.system(size: isChannel ? 17 : 14, weight: .semibold))
                .tracking(1.6)
                .foregroundStyle(.white.opacity(isChannel ? 0.82 : 0.5))
                .textCase(.uppercase)
                .padding(.leading, containsRows ? 14 : 0)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HUDScrollablePane<Content: View>: View {
    let accessibilityLabel: LocalizedStringResource
    let scrollTargetIDs: [String]
    let maxHeight: CGFloat
    let content: () -> Content

    @State private var scrollTargetIndex = 0
    @State private var position = ScrollPosition(edge: .top)
    @State private var scrollOffset: CGFloat = 0
    private struct ScrollHeights: Equatable {
        var visible: CGFloat = 0
        var content: CGFloat = 0
    }
    @State private var viewport = ScrollHeights()
    @FocusState private var isFocused: Bool

    init(
        accessibilityLabel: LocalizedStringResource,
        scrollTargetIDs: [String] = [],
        maxHeight: CGFloat = 320,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.scrollTargetIDs = scrollTargetIDs
        self.maxHeight = maxHeight
        self.content = content
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                content()
                    .padding(.trailing, 8)
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollHeights.self) { geometry in
                ScrollHeights(visible: geometry.containerSize.height, content: geometry.contentSize.height)
            } action: { _, size in
                viewport = size
            }
            .frame(height: viewport.content > 0 ? min(maxHeight, ceil(viewport.content)) : maxHeight)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .focusable(true)
            .focused($isFocused)
            .modifier(HUDPaneEntry { isFocused = true })
            .focusEffectDisabled()
            .accessibilityLabel(Text(accessibilityLabel))
            .onMoveCommand { direction in
                handleMove(direction, proxy: proxy)
            }
            .onChange(of: scrollTargetIDs) { _, targets in
                scrollTargetIndex = min(scrollTargetIndex, max(targets.count - 1, 0))
            }
        }
    }

    private func handleMove(_ direction: MoveCommandDirection, proxy: ScrollViewProxy) {
        guard isFocused else { return }

        // Free-form overviews have no section anchors. Page by just under a
        // screen so a line crossing the edge remains readable on the next page.
        if scrollTargetIDs.isEmpty {
            let step = viewport.visible * 0.85
            let end = max(0, viewport.content - viewport.visible)
            switch direction {
            case .up: scrollOffset = max(0, scrollOffset - step)
            case .down: scrollOffset = min(end, scrollOffset + step)
            default: return
            }
            withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
                position.scrollTo(y: scrollOffset)
            }
            return
        }

        let nextIndex: Int
        switch direction {
        case .up:
            nextIndex = max(scrollTargetIndex - 1, 0)
        case .down:
            nextIndex = min(scrollTargetIndex + 1, scrollTargetIDs.count - 1)
        default:
            return
        }

        guard nextIndex != scrollTargetIndex else { return }
        scrollTargetIndex = nextIndex

        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            proxy.scrollTo(scrollTargetIDs[nextIndex], anchor: .top)
        }
    }
}

/// Right-aligned "label — value" row used in the Info and options columns.
struct HUDLabelValueRow: View {
    let label: LocalizedStringResource
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
            Spacer(minLength: 16)
            Text(value)
                .font(.system(size: 22))
                .foregroundStyle(.white.opacity(0.7))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Row chrome

/// Shared row chrome for every interactive HUD row: white fill when focused,
/// optional faint wash when it represents the current selection. Owns all
/// focus appearance via `@Environment(\.isFocused)` and suppresses the system
/// halo — same idiom as `TVPillButtonStyle`.
struct HUDRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 10
    var isSelected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        HUDRowButtonBody(
            configuration: configuration,
            cornerRadius: cornerRadius,
            isSelected: isSelected
        )
    }
}

struct HUDRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let cornerRadius: CGFloat
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(background)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var background: Color {
        if isFocused { return .white }
        if isSelected { return .white.opacity(0.14) }
        return .clear
    }
}

/// Chevron row that opens a picker dialog. Label/value colors invert when
/// the row is focused; movement and Select handling are native.
struct HUDSettingRow: View {
    let label: LocalizedStringResource
    let value: String
    /// Optional secondary line under the label. Used to explain a disabled
    /// row — the trailing `value` slot is only ~165pt wide at 22pt semibold,
    /// which truncates any real sentence.
    var detail: String? = nil
    var colorHex: String? = nil
    var systemImage: String? = nil
    /// Off for rows that act in place rather than open a picker or menu.
    var showsChevron = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDSettingRowLabel(
                label: label,
                value: value,
                detail: detail,
                colorHex: colorHex,
                systemImage: systemImage,
                showsChevron: showsChevron
            )
        }
        .buttonStyle(HUDRowButtonStyle())
        .accessibilityLabel(Text(label))
        .accessibilityValue(value)
    }
}

/// Boolean row that flips on Select — one press instead of the previous
/// open-dialog → pick → close round-trip.
struct HUDToggleRow: View {
    let label: LocalizedStringResource
    let isOn: Bool
    let onToggle: (Bool) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Button { onToggle(!isOn) } label: {
            HUDSettingRowLabel(
                label: label,
                value: AppLanguage.string(HUDPickerOptions.boolLabel(isOn), locale: locale),
                showsChevron: false
            )
        }
        .buttonStyle(HUDRowButtonStyle())
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(HUDPickerOptions.boolLabel(isOn)))
        .accessibilityAddTraits(.isToggle)
    }
}

struct HUDSettingRowLabel: View {
    let label: LocalizedStringResource
    let value: String
    var detail: String? = nil
    var colorHex: String? = nil
    var systemImage: String? = nil
    let showsChevron: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 14) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
            }
            // Second line mirrors `HUDTrackRowLabel`'s attributes line: 17pt,
            // dimmed, focus-inverted. Only rendered when a `detail` is given,
            // so ordinary rows keep their exact single-line metrics.
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 22, weight: .medium))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 17))
                        .foregroundStyle(isFocused ? .black.opacity(0.62) : .white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 18)
            HStack(spacing: 10) {
                if let colorHex {
                    HUDColorSwatch(hex: colorHex)
                }
                Text(value)
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(isFocused ? .black.opacity(0.78) : .white.opacity(0.72))
                if showsChevron {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(isFocused ? .black.opacity(0.55) : .white.opacity(0.45))
                }
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

struct HUDCircleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HUDCircleButtonBody(configuration: configuration)
    }
}

struct HUDCircleButtonBody: View {
    let configuration: ButtonStyleConfiguration

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(width: 46, height: 46)
            .background(Circle().fill(isFocused ? Color.white : Color.white.opacity(0.14)))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }
}

struct HUDCloseButtonLabel: View {
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

// MARK: - Track row (shared by Audio + Subtitle panes)

struct HUDTrackRow: View {
    let name: String
    let attributes: String?
    let isSelected: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDTrackRowLabel(name: name, attributes: attributes, isSelected: isSelected)
        }
        .buttonStyle(HUDRowButtonStyle(cornerRadius: 8))
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.35 : 1.0)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(isSelected ? Text(.playerMenuSelected) : Text(verbatim: ""))
    }

    /// Rows lead with the language, so the name alone reads "English" for
    /// every English track; VoiceOver hears the detail line too.
    private var accessibilityName: String {
        guard let attributes else { return name }
        return "\(name), \(attributes.replacingOccurrences(of: " · ", with: ", "))"
    }
}

struct HUDTrackRowLabel: View {
    let name: String
    let attributes: String?
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused
    @Environment(\.isTVChannelMenu) private var isChannel

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if let attributes {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        trackName
                        detail(attributes)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) {
                        trackName
                        detail(attributes)
                    }
                }
            } else {
                trackName
            }
            Spacer(minLength: 8)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isFocused ? .black : .white)
            }
        }
    }

    private var trackName: some View {
        Text(name)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(isFocused ? .black : .white)
            .lineLimit(1)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: isChannel ? 19 : 17))
            .foregroundStyle(isFocused ? .black.opacity(isChannel ? 0.84 : 0.62) : .white.opacity(isChannel ? 0.82 : 0.55))
            .lineLimit(1)
    }
}
#endif
