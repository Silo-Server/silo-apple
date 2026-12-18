#if !os(tvOS)
import SwiftUI

#if os(macOS)
private enum MacSettingsMetrics {
    /// Widest a settings page's column grows in a Mac window.
    static let columnWidth: CGFloat = 860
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
    /// Grouped Settings list styling. `paintsBackdrop` is false for a page
    /// shown over the first-run `MarqueeBackdrop` (Change Account while no
    /// profile is open), which must stay visible behind the rows.
    func settingsListChrome(paintsBackdrop: Bool = true) -> some View {
        #if os(macOS)
        siloGroupedListStyle()
            .formStyle(.grouped)
            .toggleStyle(SiloGreenSwitchToggleStyle())
            .siloScrollContentBackgroundHidden()
            .frame(maxWidth: MacSettingsMetrics.columnWidth)
            .frame(maxWidth: .infinity)
            .background { if paintsBackdrop { SettingsBackdrop() } }
        #else
        siloGroupedListStyle()
            .siloScrollContentBackgroundHidden()
            .background { if paintsBackdrop { SettingsBackdrop() } }
            .modifier(RebuiltOnDirectionChange())
        #endif
    }

    /// A grouped Mac list otherwise truncates a footer after its first
    /// line, including any warning or error appended below the explanation.
    func settingsFooterStyle(_ color: Color = .siloSecondaryText) -> some View {
        foregroundStyle(color)
            #if os(macOS)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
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
    func settingsPage(title: LocalizedStringResource) -> some View {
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

private struct TwoPaneSettingsDetailKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True when a Settings detail view is embedded directly inside the right
    /// pane of a 2-pane split layout (iPad / unfolded iPhone Duo), so it must
    /// not override the outer navigation bar title or apply full-screen side
    /// margins.
    var isTwoPaneSettingsDetail: Bool {
        get { self[TwoPaneSettingsDetailKey.self] }
        set { self[TwoPaneSettingsDetailKey.self] = newValue }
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
    @Environment(\.isTwoPaneSettingsDetail) private var isTwoPaneSettingsDetail
    @State private var metrics = LayoutMetrics()

    private var margins: (leading: CGFloat, trailing: CGFloat)? {
        guard !isTwoPaneSettingsDetail,
              horizontalSizeClass == .regular,
              verticalSizeClass == .regular,
              metrics.size.width > 0 else { return nil }
        return SettingsColumnLayout.balancedMargins(
            pageWidth: metrics.size.width,
            leadingInset: metrics.leadingInset,
            trailingInset: metrics.trailingInset,
            isLandscape: metrics.size.width > metrics.size.height
        )
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isTwoPaneSettingsDetail {
            content
        } else {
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
}
#endif
#endif
