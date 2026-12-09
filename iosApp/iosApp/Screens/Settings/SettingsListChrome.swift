#if !os(tvOS)
import SwiftUI

#if os(macOS)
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
        let size = SiloTheme.macSettingsSwitchSize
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
            .frame(maxWidth: SiloTheme.macSettingsColumnWidth)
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

    /// A Settings page's title and column on the open iPhone Duo; elsewhere
    /// only the navigation title. `isOverview` gives the Settings root its
    /// large title. Apply to the page's list, after its own chrome.
    func settingsPage(title: LocalizedStringResource, isOverview: Bool = false) -> some View {
        #if os(iOS)
        modifier(SettingsDuoPageChrome(title: title, isOverview: isOverview))
        #else
        navigationTitle(Text(title))
        #endif
    }
}

#if os(iOS)
/// The width of the Settings form on the open iPhone Duo, where an
/// edge-to-edge list puts each label and its value a whole screen apart.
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
}

/// On the open iPhone Duo the system navigation bar puts Back (and the
/// sidebar button beside it) under the time in landscape, where the window
/// reports a status column. Settings pages there draw their own header
/// instead: Back on the leading side in the row beside the time, the title
/// over the form's column. Every other window keeps the navigation bar.
private struct SettingsDuoPageChrome: ViewModifier {
    let title: LocalizedStringResource
    let isOverview: Bool

    @Environment(\.systemStatusBand) private var band
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sidebarToggle) private var sidebarToggle
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var scrollState = PageChromeScrollState()
    /// The page's place in the window, measured only beside the band.
    @State private var page: PageGeometry?

    private struct PageGeometry: Equatable {
        var width: CGFloat
        var leadingInset: CGFloat
        var trailingInset: CGFloat
        /// The inset on the window's physical right, where the time is in
        /// both layout directions.
        var rightInset: CGFloat
    }

    func body(content: Content) -> some View {
        // Always the same structure, so the page keeps its scroll position
        // and state when folding or unfolding adds or removes the band; the
        // band's parts do nothing without it.
        let layout = band.flatMap { band in page.map { (band: band, page: $0) } }
        // The list's margins run from its full width, including the
        // landscape inset beside the time.
        let margin = layout.map {
            SettingsColumnLayout.sideMargin(
                pageWidth: $0.page.width + $0.page.leadingInset + $0.page.trailingInset,
                isLandscape: $0.band.isLandscape
            )
        }
        content
            // Each Settings page, including the ones Settings pushes, keeps
            // its last row clear of the open Duo's floating now-playing card.
            .reservesOpenDuoNowPlayingCardRoom()
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                guard band != nil else { return 0 }
                let offset = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                return min(offset, PageChromeGlass.fadeEnd)
            } action: { _, offset in
                scrollState.update(offset)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let layout, let margin {
                    // The page reaches the window's right edge, so its edges
                    // come from the window's width rather than from where the
                    // page sits, which moves while the stack slides it in or
                    // out; measuring that froze a pop into this page.
                    let pageMaxX = layout.band.windowWidth - layout.page.rightInset
                    let columnMaxX = layout.band.windowWidth - margin
                    header(
                        band: layout.band,
                        titleInset: margin - layout.page.leadingInset,
                        rowMaxX: pageMaxX,
                        columnClearsStatus: columnMaxX
                            <= layout.band.statusFrame.minX - SystemStatusBand.horizontalClearance
                    )
                    .background(PageChromeGlass(scrollState: scrollState))
                }
            }
            // Measured outside the header and the margins it sets, so they
            // never feed back into the width they are computed from.
            .onGeometryChange(for: PageGeometry?.self) { proxy in
                guard band != nil else { return nil }
                let insets = proxy.safeAreaInsets
                return PageGeometry(
                    width: proxy.size.width.rounded(),
                    leadingInset: insets.leading.rounded(),
                    trailingInset: insets.trailing.rounded(),
                    rightInset: (isRightToLeft ? insets.leading : insets.trailing).rounded()
                )
            } action: { page = $0 }
            .navigationTitle(Text(title))
            .toolbar(band == nil ? .automatic : .hidden, for: .navigationBar)
            .keepsBackSwipeWithHiddenBar(isEnabled: band != nil)
            .systemStatusBandPage()
    }

    /// The overview's title gets its own row under Back in portrait, as a
    /// large title; everywhere else the title shares Back's row.
    ///
    /// The row's room beside and below the time comes from the page's
    /// reader rather than from `systemStatusBandHeaderRow()`, which always
    /// reserves room below the landscape time: when the form's column
    /// ends left of the time, the form may start beside it.
    private func header(
        band: SystemStatusBand,
        titleInset margin: CGFloat,
        rowMaxX: CGFloat,
        columnClearsStatus: Bool
    ) -> some View {
        let titleOwnsRow = isOverview && !band.isLandscape
        let trailing = band.trailingInset(forEdgeAt: rowMaxX)
        let rowBottom = band.rowTop + SystemStatusBand.rowHeight
        let bottom = columnClearsStatus ? 0 : band.bottomExtension(forRowBottomAt: rowBottom)
        return VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .leading) {
                if !titleOwnsRow {
                    titleText(ownsRow: false)
                        .padding(.leading, max(margin, leadingControlsWidth + SiloTheme.smallPadding))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: SiloTheme.smallPadding) {
                    SidebarToggleButton()
                    if isPresented {
                        backButton
                    }
                }
                .padding(.leading, SiloTheme.padding)
            }
            .frame(maxWidth: .infinity, minHeight: SystemStatusBand.rowHeight, alignment: .leading)
            // The time is on the physical right in both layout directions.
            .padding(isRightToLeft ? .leading : .trailing, trailing)
            .padding(.bottom, bottom)
            .padding(.top, SystemStatusBand.rowTopPadding)

            if titleOwnsRow {
                // Fades as the form scrolls under it, as root page titles do.
                titleText(ownsRow: true)
                    .pageChromeTitleFadesOut(scrollState: scrollState)
                    .padding(.leading, margin)
                    .padding(.top, SiloTheme.smallPadding)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, SiloTheme.smallPadding)
    }

    private var isRightToLeft: Bool { layoutDirection == .rightToLeft }

    /// Where the leading controls end, so a title never runs under them.
    private var leadingControlsWidth: CGFloat {
        let count = (sidebarToggle == nil ? 0 : 1) + (isPresented ? 1 : 0)
        guard count > 0 else { return 0 }
        return SiloTheme.padding
            + CGFloat(count) * SiloTheme.topBarIconHitSize
            + CGFloat(count - 1) * SiloTheme.smallPadding
    }

    /// The overview's title is a large title on its own row, and the size
    /// of the other root titles beside the time in landscape; a sub-page's
    /// is the inline navigation title's.
    @ViewBuilder
    private func titleText(ownsRow: Bool) -> some View {
        let text = Text(title)
            .foregroundStyle(Color.siloOnSurface)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
        if ownsRow {
            text.font(.largeTitle.bold())
        } else if isOverview {
            // Fades like the other root titles beside the time.
            text.rootPageTitleFont()
                .pageChromeTitleFadesOut(scrollState: scrollState)
        } else {
            text.font(.headline)
        }
    }

    private var backButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
                .siloGlass(in: Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.commonBack))
    }
}
#endif
#endif
