#if os(iOS)
import SwiftUI

/// The live player's buttons in a column at the side of an iPhone Duo, in the
/// size of the bars iOS floats there on Silo's main pages. The folded phone
/// keeps the column for the time and status and leaves it free below. The
/// rows the buttons had go to the channel list.
struct LiveTVSideControls<Browsing: View, Playback: View>: View {
    /// Whether guide, filter and search stand here too.
    let holdsBrowsing: Bool
    /// Room kept for this many player buttons. Some come and go as a channel
    /// tunes, and the group above must not move with them.
    var reservedIcons = 0
    @ViewBuilder let browsing: Browsing
    @ViewBuilder let playback: Playback

    var body: some View {
        VStack(spacing: LiveTVSideLayout.groupSpacing) {
            if holdsBrowsing { LiveTVSideBar { browsing } }
            LiveTVSideBar { playback }
                .frame(minHeight: LiveTVSideLayout.length(icons: reservedIcons), alignment: .bottom)
        }
        .accessibilityElement(children: .contain)
    }
}

/// One floating bar of icons, upright or lying.
struct LiveTVSideBar<Content: View>: View {
    var axis = Axis.vertical
    @ViewBuilder let content: Content

    var body: some View {
        let layout = axis == .vertical
            ? AnyLayout(VStackLayout(spacing: LiveTVSideLayout.spacing))
            : AnyLayout(HStackLayout(spacing: LiveTVSideLayout.spacing))
        layout { content }
            .padding(LiveTVSideLayout.padding)
            .font(.system(size: 20, weight: .medium))
            .buttonStyle(.plain)
            .foregroundStyle(Color.siloOnSurface)
            // Bars keep their size. iOS shows a held icon large instead.
            .dynamicTypeSize(.large)
            .siloGlass(in: Capsule())
    }
}

/// An icon for a side bar. Its word is what VoiceOver says, and what iOS
/// shows for a long press at the large text sizes.
struct LiveTVSideButton: View {
    let title: LocalizedStringResource
    let systemImage: String
    var isOn = false
    let action: () -> Void
    @Environment(\.locale) private var locale

    init(_ title: LocalizedStringResource, systemImage: String, isOn: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isOn = isOn
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: LiveTVSideLayout.button, height: LiveTVSideLayout.button)
                .background { if isOn { Capsule().fill(.white.opacity(0.18)) } }
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityShowsLargeContentViewer {
            Label(AppLanguage.string(title, locale: locale), systemImage: systemImage)
        }
    }
}

/// Filter, marked while it hides channels, and search.
struct LiveTVBrowseButtons: View {
    let store: LiveTVStore
    let open: (LiveTVBrowseRequest) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        LiveTVSideButton(
            .tvGuideFilterLabel,
            systemImage: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease",
            isOn: store.filter != .all || store.listing.completeScope != nil
        ) { open(.filters) }
            .accessibilityValue(Text(verbatim: store.filterSummary(locale: locale)))
        LiveTVSideButton(.searchTitle, systemImage: "magnifyingglass") { open(.search) }
    }
}

/// The measures of the bars iOS 27 floats at the side of a page, and what fits
/// into the column.
enum LiveTVSideLayout {
    static let button: CGFloat = 44
    static let spacing: CGFloat = 8
    static let padding: CGFloat = 2
    static let groupSpacing: CGFloat = 12
    static let bottomMargin: CGFloat = 24

    /// The room the open phone gives up for the column. Folded, iOS keeps it.
    static let ownColumnWidth: CGFloat = button + 2 * padding + 24

    static func length(icons: Int) -> CGFloat {
        icons == 0 ? 0 : CGFloat(icons) * (button + spacing) - spacing + 2 * padding
    }

    /// Whether `icons` player buttons and the three for browsing fit between
    /// `top`, where the status or the picture ends, and the bottom of a window
    /// of this height.
    static func holdsBrowsing(icons: Int, top: CGFloat, windowHeight: CGFloat) -> Bool {
        length(icons: 3) + groupSpacing + length(icons: icons) + groupSpacing
            <= windowHeight - top - bottomMargin
    }

    /// Two lines of a caption stand between the bars at the bottom and the
    /// buttons in the middle of the screen. The folded phone has no room
    /// there, so they rise above the buttons.
    static func captionObstruction(barsHeight: CGFloat, windowHeight: CGFloat) -> CGFloat {
        let playButton = MobilePlayerControls.playButtonSize / 2
        let gap = windowHeight / 2 - playButton - barsHeight
        return gap >= 72 ? barsHeight : windowHeight / 2 + playButton
    }
}
#endif
