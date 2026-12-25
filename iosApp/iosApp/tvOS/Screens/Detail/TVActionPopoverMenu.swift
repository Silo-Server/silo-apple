#if os(tvOS)
import SwiftUI
import UIKit

/// One row in an app-owned action popover.
struct TVActionPopoverItem: Identifiable, Equatable {
    let id: String
    let title: String
    var detail: String? = nil
    var systemImage: String? = nil
    var isSelected = false
    var isEnabled = true
    /// Tints the row red until it is highlighted.
    var isDestructive = false
    /// Draws a subtle divider above this row when it is not the first row.
    var startsSection = false
    /// Non-empty children turn this row into an in-place submenu trigger.
    var children: [TVActionPopoverItem]? = nil
    /// Selecting this row pops the current submenu (equivalent to pressing Back).
    var navigatesBack = false

    var hasSubmenu: Bool {
        guard let children else { return false }
        return !children.isEmpty
    }
}

/// Anchored popover that replaces the system `Menu` on the detail action
/// row. tvOS presents a `Menu` as a context-menu interaction whose spring
/// present and dismiss each run over a second, and the interaction owns
/// input until the dismiss spring completes. That was the 1–2 s dead zone
/// after confirming a Version/Audio/Subtitle choice.
///
/// Options are native focus targets so touchpad swipes and directional presses
/// use the same focus graph. `TVActionMenuPresenter` shows it and gets focus
/// back to the trigger.
struct TVActionPopoverMenu: View {
    let items: [TVActionPopoverItem]
    var maxHeight: CGFloat? = nil
    /// False while the menu is drawn but can't take focus yet. The row focus
    /// will land on is highlighted meanwhile.
    var hasFocus = true
    let onSelect: (TVActionPopoverItem) -> Void
    let onClose: () -> Void

    @FocusState private var highlightedId: String?
    @Environment(\.layoutDirection) private var layoutDirection
    @Namespace private var optionFocusScope
    /// Stack of entered parent item IDs. Submenu rows are resolved live from
    /// `items` so dynamic state updates (e.g. `isEnabled`) stay fresh while open.
    @State private var submenuPath: [String] = []
    /// Target row for the next focus resolution (e.g. returning to the submenu
    /// trigger when popping a submenu) so tvOS lands on it on the first frame
    /// instead of flashing on the top row first.
    @State private var preferredFocusId: String?
    @State private var focusTask: Task<Void, Never>?
    @State private var measuredListHeight: CGFloat = 0

    static let width: CGFloat = 560
    private static let maxRows = 8
    private static let shape = RoundedRectangle(
        cornerRadius: SiloTheme.Skyline.dropdownCornerRadius,
        style: .continuous
    )

    private var currentItems: [TVActionPopoverItem] {
        var list = items
        for parentId in submenuPath {
            guard let parent = list.first(where: { $0.id == parentId }),
                  let children = parent.children, !children.isEmpty else {
                break
            }
            list = children
        }
        return list
    }

    private var currentSubmenuTitle: String? {
        guard !submenuPath.isEmpty else { return nil }
        var list = items
        var title: String?
        for parentId in submenuPath {
            guard let parent = list.first(where: { $0.id == parentId }),
                  let children = parent.children, !children.isEmpty else {
                break
            }
            title = parent.title
            list = children
        }
        return title
    }

    private var isInSubmenu: Bool {
        !submenuPath.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let submenuTitle = currentSubmenuTitle {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 14, weight: .semibold))
                    Text(submenuTitle)
                        .font(.system(size: 18, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.white.opacity(0.55))
                .padding(.horizontal, SiloTheme.Skyline.cascadeRowPaddingHorizontal)
                .padding(.top, 4)
                .padding(.bottom, 10)
                .accessibilityAddTraits(.isHeader)
            }
            rows
        }
        .padding(SiloTheme.Skyline.dropdownPadding)
        .frame(width: Self.width, alignment: .leading)
        // Native tvOS context-menu look: Liquid Glass with a dark tint so
        // the page shows through, plus a faint lip so the edge reads on
        // bright backdrops.
        .siloGlass(in: Self.shape, tint: Color.black.opacity(0.45))
        .overlay(Self.shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 32, y: 18)
        .contentShape(Self.shape)
        .focusScope(optionFocusScope)
        .defaultFocus($highlightedId, initialOptionId, priority: .userInitiated)
        .onMoveCommand { direction in
            switch direction.inLayout(layoutDirection) {
            case .left:
                if isInSubmenu {
                    handleExit()
                }
            case .right:
                if let current = currentItems.first(where: { $0.id == highlightedId }),
                   current.hasSubmenu, current.isEnabled {
                    enterSubmenu(current)
                }
            default:
                break
            }
        }
        .onExitCommand(perform: handleExit)
        // A Menu press that races a focus move would otherwise pop the page.
        .background(
            TVWindowMenuPressCatcher(onExit: handleExit)
                .frame(width: 0, height: 0)
        )
        .task(id: hasFocus) {
            guard hasFocus else { return }
            await Task.yield()
            guard !Task.isCancelled, highlightedId == nil else { return }
            highlightedId = initialOptionId
        }
        .onChange(of: currentItems) { _, _ in
            measuredListHeight = 0
        }
        .onDisappear {
            focusTask?.cancel()
            focusTask = nil
        }
        .accessibilityAction(.escape, handleExit)
    }

    private var initialOptionId: String? {
        if let preferredFocusId,
           currentItems.contains(where: { $0.id == preferredFocusId && $0.isEnabled }) {
            return preferredFocusId
        }
        return firstOptionId(in: currentItems)
    }

    private func firstOptionId(in list: [TVActionPopoverItem]) -> String? {
        list.first(where: { $0.isSelected && $0.isEnabled })?.id
            ?? list.first(where: \.isEnabled)?.id
    }

    private func handleRowAction(_ item: TVActionPopoverItem) {
        if item.navigatesBack {
            handleExit()
        } else if item.hasSubmenu {
            enterSubmenu(item)
        } else {
            onSelect(item)
        }
    }

    private func enterSubmenu(_ item: TVActionPopoverItem) {
        guard let children = item.children,
              let targetId = firstOptionId(in: children) else { return }
        focusTask?.cancel()
        preferredFocusId = targetId
        submenuPath.append(item.id)
        highlightedId = targetId
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, highlightedId == nil else { return }
            highlightedId = targetId
        }
    }

    private func handleExit() {
        focusTask?.cancel()
        focusTask = nil
        if let returnId = submenuPath.popLast() {
            preferredFocusId = returnId
            highlightedId = returnId
            focusTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, highlightedId == nil else { return }
                highlightedId = returnId
            }
        } else {
            onClose()
        }
    }

    @ViewBuilder
    private var rows: some View {
        let list = VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(currentItems.enumerated()), id: \.element.id) { index, item in
                if index > 0 && item.startsSection {
                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                        .frame(height: 1)
                        .padding(.horizontal, SiloTheme.Skyline.cascadeRowPaddingHorizontal)
                        .padding(.vertical, 6)
                }
                Button { handleRowAction(item) } label: {
                    TVActionPopoverRow(
                        item: item,
                        isHighlighted: item.id == (highlightedId ?? initialOptionId)
                    )
                }
                .buttonStyle(TVActionPopoverButtonStyle())
                .focused($highlightedId, equals: item.id)
                .prefersDefaultFocus(item.id == initialOptionId, in: optionFocusScope)
                .disabled(!item.isEnabled)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel([item.title, item.detail].compactMap { $0 }.joined(separator: ", "))
                .accessibilityAddTraits(item.isSelected ? .isSelected : [])
                .id(item.id)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            measuredListHeight = height
        }
        let maxListHeight = effectiveMaxListHeight
        let needsScroll = currentItems.count > Self.maxRows
            || (maxHeight != nil && max(estimatedListHeight, measuredListHeight) > maxAvailableListHeight)
        if needsScroll {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    list
                }
                .frame(height: min(measuredListHeight > 0 ? measuredListHeight : estimatedListHeight, maxListHeight))
                .onAppear {
                    if let initialOptionId {
                        proxy.scrollTo(initialOptionId, anchor: .center)
                    }
                }
            }
        } else {
            list
        }
    }

    private var maxAvailableListHeight: CGFloat {
        guard let maxHeight else { return .infinity }
        return max(0, maxHeight - SiloTheme.Skyline.dropdownPadding * 2)
    }

    private var effectiveMaxListHeight: CGFloat {
        let rowCap = Self.rowHeightEstimate * CGFloat(Self.maxRows)
        return min(rowCap, maxAvailableListHeight)
    }

    private var estimatedListHeight: CGFloat {
        var total: CGFloat = 0
        for (index, item) in currentItems.enumerated() {
            if index > 0 {
                total += 2
                if item.startsSection {
                    total += 15
                }
            }
            let hasDetail = !(item.detail?.isEmpty ?? true)
            total += hasDetail ? 78 : 56
        }
        return total
    }

    private static let rowHeightEstimate: CGFloat = 72
}

/// Own the focus appearance completely; tvOS's plain style adds a second halo
/// around the row even when a custom rounded highlight is already present.
private struct TVActionPopoverButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.94 : 1)
            .focusEffectDisabled()
    }
}

private struct TVActionPopoverRow: View {
    let item: TVActionPopoverItem
    let isHighlighted: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: item.isSelected ? "checkmark" : (item.systemImage ?? "checkmark"))
                .font(.system(size: 20, weight: .bold))
                .frame(width: 26)
                .opacity(item.isSelected || item.systemImage != nil ? 1 : 0)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: SiloTheme.Skyline.dropdownRowTextSize, weight: .semibold))
                    .lineLimit(1)
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(foreground.opacity(0.7))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            if item.hasSubmenu {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(foreground.opacity(0.55))
            }
        }
        .foregroundStyle(foreground)
        .opacity(item.isEnabled ? 1 : 0.4)
        .padding(.horizontal, SiloTheme.Skyline.cascadeRowPaddingHorizontal)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: SiloTheme.Skyline.cascadeRowCornerRadius, style: .continuous)
                .fill(isHighlighted ? Color.white : Color.clear)
        )
        .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: isHighlighted)
    }

    private var foreground: Color {
        if isHighlighted { return .siloBackground }
        return item.isDestructive ? .red : .white.opacity(0.9)
    }
}
#endif
