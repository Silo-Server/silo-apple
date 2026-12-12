#if !os(tvOS)
import SwiftUI

// MARK: - Video play

/// Play for a title an engaged TV takes: a movie, an episode, a box set's
/// next movie. While a TV is engaged on iPhone or iPad, the button carries a
/// TV glyph and names the TV underneath, so it is plain before the tap that
/// playback starts there and not on this device.
struct PhoneVideoPlayButton: View {
    let title: String
    let action: () -> Void
    var fullWidth: Bool = true

    #if os(iOS)
    /// Optional: the Mac has no TV control, and a preview may omit it.
    @Environment(SiloControlClient.self) private var siloControl: SiloControlClient?
    #endif

    var body: some View {
        VStack(alignment: fullWidth ? .center : .leading, spacing: 8) {
            PhonePrimaryPillButton(
                icon: remoteStatus == nil ? "play.fill" : "play.tv.fill",
                title: title,
                action: action,
                fullWidth: fullWidth
            )
            if let remoteStatus {
                HStack(spacing: 6) {
                    Image(systemName: "appletvremote.gen4.fill")
                    Text(remoteStatus)
                        .lineLimit(1)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.siloOnSurface.opacity(0.8))
                .accessibilityElement(children: .combine)
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: remoteStatus != nil)
    }

    /// "Connected to Living Room" while a TV is engaged.
    private var remoteStatus: LocalizedStringResource? {
        #if os(iOS)
        siloControl?.engagedStatus
        #else
        nil
        #endif
    }
}

// MARK: - Primary play

/// Solid-white capsule play button. Phone-sized — comfortable 52pt
/// touch target with the play icon and label sitting inline.
///
/// `fullWidth` lets the button expand to its container — used in the
/// Apple-TV-style centered hero where Play is the dominant CTA.
///
/// `progress` (0...1) draws a thin track along the bottom of the pill for
/// items resumed from a saved position, such as a half-listened audiobook.
struct PhonePrimaryPillButton: View {
    let icon: String
    let title: String
    let action: () -> Void
    var fullWidth: Bool = false
    var progress: Double? = nil

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.body.bold())
                Text(title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundColor(.black)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(minHeight: 52)
            .background {
                ZStack {
                    Capsule().fill(Color.white)
                    if let progress, progress > 0 {
                        progressTrack(progress)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func progressTrack(_ progress: Double) -> some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 48)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.black.opacity(0.14))
                Capsule()
                    .fill(Color.black.opacity(0.78))
                    .frame(width: max(4, width * min(1, progress)))
            }
            .frame(width: width, height: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 6)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Open Duo landscape

/// Play with the track droplets beside it on the open iPhone Duo landscape
/// canvas, stacked under it at accessibility text sizes. It tells the page's
/// scroll state when Play has scrolled off the top, so the toolbar rail shows
/// its own Play.
struct DuoCanvasPlayRow<Play: View, Selectors: View>: View {
    @ViewBuilder let play: () -> Play
    @ViewBuilder let selectors: () -> Selectors

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.duoDetailScrollState) private var scrollState

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        layout {
            play()
                .onGeometryChange(for: Bool.self) { proxy in
                    let frame = proxy.frame(in: .named(PhoneDetailScrollCoordinateSpace.name))
                    return frame.height > 0 && frame.maxY <= 12
                } action: { scrolledPast in
                    scrollState?.setHeroScrolledPast(scrolledPast)
                }
            selectors()
        }
    }
}

extension DuoCanvasPlayRow where Selectors == EmptyView {
    init(@ViewBuilder play: @escaping () -> Play) {
        self.play = play
        selectors = { EmptyView() }
    }
}

/// Both the action row and the Duo menu use the same state and action.
/// The caption stays short while VoiceOver describes what the button does.
struct DetailActionToggle {
    let title: LocalizedStringResource
    let spokenAction: LocalizedStringResource
    let systemImage: String
    let isOn: Bool
    var isDisabled = false
    let action: () -> Void

    static func favorite(_ isOn: Bool, action: @escaping () -> Void) -> Self {
        Self(
            title: .detailFavorite,
            spokenAction: isOn ? .detailMoreRemoveFavorite : .detailMoreAddFavorite,
            systemImage: "heart",
            isOn: isOn,
            action: action
        )
    }

    static func watchlist(_ isOn: Bool, action: @escaping () -> Void) -> Self {
        Self(
            title: .detailWatchlist,
            spokenAction: isOn ? .personalWatchlistRemove : .cardMenuAddWatchlist,
            systemImage: "bookmark",
            isOn: isOn,
            action: action
        )
    }
}

#if os(iOS)
/// The open iPhone Duo landscape detail page's controls in iOS's trailing
/// vertical toolbar: Play once the hero's Play has scrolled off, Rate,
/// Remote, and More, which holds the page's toggles, its download actions
/// and its overflow items. Every item stays a plain `Button` or `Menu` so iOS
/// keeps them in the rail's glass pill.
struct DetailDuoToolbarRail<DownloadItems: View, OverflowItems: View>: ToolbarContent {
    let scrollState: PhoneDetailScrollState
    /// Play's spoken label.
    let playTitle: String
    /// Whether Play takes an engaged TV's glyph; a book plays here.
    var playsOnTV = true
    let canPlay: Bool
    let play: () -> Void
    let ratingSlot: PhoneRatingSlot?
    let toggles: [DetailActionToggle]
    /// A seed's toggles and menus act on state it doesn't have yet.
    let isProvisional: Bool
    @ViewBuilder let downloadItems: () -> DownloadItems
    @ViewBuilder let overflowItems: () -> OverflowItems

    @Environment(SiloControlClient.self) private var siloControl: SiloControlClient?
    @Environment(\.detailDuoRemoteControl) private var remote

    var body: some ToolbarContent {
        if scrollState.isHeroScrolledPast {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: play) {
                    Image(systemName: playsOnTV && siloControl?.engagedStatus != nil ? "play.tv.fill" : "play.fill")
                        .foregroundStyle(.black)
                }
                .accessibilityLabel(Text(playTitle))
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .disabled(!canPlay)
            }
            .siloVisibilityPriority(.high)
        }

        if !isProvisional, let ratingSlot {
            ToolbarItem(placement: .topBarTrailing) {
                PhoneRatingToolbarButton(slot: ratingSlot)
            }
            .siloVisibilityPriority(.high)
        }

        if let remote {
            ToolbarItem(placement: .topBarTrailing) {
                DetailRemoteToolbarButton(control: remote)
            }
            .siloVisibilityPriority(
                SiloRootToolbarLayout.remoteVisibilityPriority(isRemoteEngaged: remote.isEngaged)
            )
        }

        ToolbarItem(placement: .topBarTrailing) {
            DetailDuoMoreMenu(toggles: toggles, downloadItems: downloadItems, overflowItems: overflowItems)
                .disabled(isProvisional)
        }
        .siloVisibilityPriority(.high)
    }
}

private struct DetailDuoMoreMenu<DownloadItems: View, OverflowItems: View>: View {
    let toggles: [DetailActionToggle]
    let downloadItems: () -> DownloadItems
    let overflowItems: () -> OverflowItems

    /// A light tap for each toggle, as the action row's toggles give.
    @State private var toggleCount = 0

    var body: some View {
        Menu {
            ControlGroup {
                ForEach(toggles, id: \.systemImage) { toggle in
                    Toggle(isOn: Binding(get: { toggle.isOn }, set: { _ in
                        toggleCount += 1
                        toggle.action()
                    })) {
                        Label(
                            toggle.title,
                            systemImage: toggle.isOn ? "\(toggle.systemImage).fill" : toggle.systemImage // i18n-ignore: SF Symbol name
                        )
                    }
                    .disabled(toggle.isDisabled)
                }
            }
            Section {
                downloadItems()
            }
            Section {
                overflowItems()
            }
        } label: {
            Label(.detailMore, systemImage: "ellipsis")
        }
        .sensoryFeedback(.impact(weight: .light), trigger: toggleCount)
    }
}
#endif

#endif
