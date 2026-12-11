#if !os(tvOS)
import SwiftUI

#if os(macOS)
private enum MacSettingsMetrics {
    /// Widest a settings page's column grows in a Mac window.
    static let columnWidth: CGFloat = 860
    /// Size of the monochrome switch on the Mac's settings pages.
    static let switchSize = CGSize(width: 34, height: 18)
}

/// A settings switch with its label on the leading side and the switch on
/// the trailing side, the same shape as a pop-up row. The Mac's default
/// checkbox made toggle rows shorter than the rows around them.
private struct MacSettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Button {
                configuration.isOn.toggle()
            } label: {
                MacSettingsSwitch(isOn: configuration.isOn)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(Text(configuration.isOn ? LocalizedStringResource.settingsOn : .settingsOff))
        } label: {
            configuration.label
        }
        // One named switch for assistive technology, as the system toggle
        // is: the drawn capsule has no name of its own.
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

/// A monochrome switch: white with a dark knob when on, a dim track with a
/// light knob when off. The system switch is green when on, which was the
/// only colour on the Mac's settings pages, and a white tint on it hides
/// its white knob.
private struct MacSettingsSwitch: View {
    let isOn: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let size = MacSettingsMetrics.switchSize
        let knob = size.height - 4
        Capsule()
            .fill(isOn ? Color.siloPrimary : Color.white.opacity(0.16))
            .frame(width: size.width, height: size.height)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(isOn ? Color.siloPageCanvas : Color.white.opacity(0.85))
                    .frame(width: knob, height: knob)
                    .padding(2)
            }
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
            .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration), value: isOn)
    }
}

/// Keeps ``MacSettingsToggleStyle`` out of menus. A menu builds the options
/// of a picker inside it as toggles, and a custom toggle style cannot become
/// a menu item: each item keeps its checkmark but loses its title, and the
/// menu opens blank.
private struct MacSettingsMenuStyle: MenuStyle {
    func makeBody(configuration: Configuration) -> some View {
        Menu(configuration)
            .toggleStyle(.automatic)
    }
}
#endif

/// Rebuilds a list when the layout direction changes. After a live switch
/// from a right-to-left language back to a left-to-right one, a list that
/// was shown right to left keeps its rows mirrored until it is made again.
private struct RebuiltOnDirectionChange: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.id(layoutDirection)
    }
}

extension View {
    func settingsListChrome() -> some View {
        #if os(macOS)
        // A desktop window is far wider than a settings row needs: an
        // unconstrained list puts each label and its control at opposite
        // edges. Keep settings in a centred column, and give forms the
        // grouped style so their rows lay out as labelled cards.
        // The list itself is narrowed: a Mac list ignores content margins,
        // so insetting only its content is not an option.
        siloGroupedListStyle()
            .formStyle(.grouped)
            .toggleStyle(MacSettingsToggleStyle())
            .menuStyle(MacSettingsMenuStyle())
            .siloScrollContentBackgroundHidden()
            .frame(maxWidth: MacSettingsMetrics.columnWidth)
            .frame(maxWidth: .infinity)
            .background(SettingsBackdrop())
        #else
        siloGroupedListStyle()
            .siloScrollContentBackgroundHidden()
            .background(SettingsBackdrop())
            .modifier(RebuiltOnDirectionChange())
        #endif
    }

    /// Settings pickers open as a menu on macOS and push a choice list on iOS.
    func settingsPickerStyle() -> some View {
        #if os(macOS)
        return pickerStyle(.menu)
        #else
        return pickerStyle(.navigationLink)
        #endif
    }

    /// A Settings page's title and adaptive column margins on wide regular
    /// screens (Open iPhone Duo and iPad); keeps the native navigation bar
    /// and Back behavior everywhere.
    func settingsPage(title: LocalizedStringResource, isOverview: Bool = false) -> some View {
        #if os(iOS)
        modifier(SettingsAdaptiveColumnChrome(title: title))
        #else
        navigationTitle(Text(title))
        #endif
    }
}

#if os(iOS)
/// The width of the Settings form on wide regular displays (Open iPhone Duo
/// and iPad), where an edge-to-edge list puts each label and its value far
/// apart.
enum SettingsColumnLayout {
    static let portraitWidth: CGFloat = 560
    static let landscapeWidth: CGFloat = 500
    /// The list's own side margin, kept when the page is narrower than the
    /// column.
    static let minimumMargin: CGFloat = 20

    static func columnWidth(isLandscape: Bool) -> CGFloat {
        isLandscape ? landscapeWidth : portraitWidth
    }

    /// The side margin that centres the column in a page `pageWidth` wide.
    static func sideMargin(pageWidth: CGFloat, isLandscape: Bool) -> CGFloat {
        max(minimumMargin, ((pageWidth - columnWidth(isLandscape: isLandscape)) / 2).rounded(.down))
    }

    /// Leading and trailing `.scrollContent` margins that center the column on
    /// the physical display even when an asymmetric side safe-area inset
    /// (iPhone Duo's vertical bar) is present. `List` measures `.contentMargins`
    /// from its full display edges (replacing the safe-area inset on that
    /// edge), so symmetric margins computed from `fullWidth` center the column
    /// on the display while clamping each side to stay at least `minimumMargin`
    /// clear of its safe-area inset.
    static func balancedMargins(
        pageWidth: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        isLandscape: Bool
    ) -> (leading: CGFloat, trailing: CGFloat) {
        let fullWidth = pageWidth + leadingInset + trailingInset
        let symmetric = sideMargin(pageWidth: fullWidth, isLandscape: isLandscape)
        return (
            leading: max((leadingInset + minimumMargin).rounded(.up), symmetric),
            trailing: max((trailingInset + minimumMargin).rounded(.up), symmetric)
        )
    }
}

/// Applies adaptive centered form margins on wide regular displays while
/// keeping the system navigation bar and Back navigation everywhere.
private struct SettingsAdaptiveColumnChrome: ViewModifier {
    let title: LocalizedStringResource

    private struct LayoutMetrics: Equatable {
        var size: CGSize = .zero
        var leadingInset: CGFloat = 0
        var trailingInset: CGFloat = 0
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var metrics = LayoutMetrics()

    private var margins: (leading: CGFloat, trailing: CGFloat)? {
        guard horizontalSizeClass == .regular,
              verticalSizeClass == .regular,
              metrics.size.width > 0 else { return nil }
        return SettingsColumnLayout.balancedMargins(
            pageWidth: metrics.size.width,
            leadingInset: metrics.leadingInset,
            trailingInset: metrics.trailingInset,
            isLandscape: metrics.size.width > metrics.size.height
        )
    }

    func body(content: Content) -> some View {
        content
            .contentMargins(.leading, margins?.leading, for: .scrollContent)
            .contentMargins(.trailing, margins?.trailing, for: .scrollContent)
            .onGeometryChange(for: LayoutMetrics.self) { proxy in
                guard horizontalSizeClass == .regular, verticalSizeClass == .regular else { return LayoutMetrics() }
                return LayoutMetrics(
                    size: CGSize(width: proxy.size.width.rounded(), height: proxy.size.height.rounded()),
                    leadingInset: proxy.safeAreaInsets.leading.rounded(),
                    trailingInset: proxy.safeAreaInsets.trailing.rounded()
                )
            } action: { metrics = $0 }
            .navigationTitle(Text(title))
    }
}
#endif
#endif
