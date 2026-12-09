#if os(iOS)
import SwiftUI

/// Pure layout rules for the open iPhone Duo's collapsible left sidebar,
/// shown in landscape (`951 x 669 pt`). Portrait uses the tab bar.
enum OpenDuoSidebarLayout {
    static let width: CGFloat = 248
    static let panelCornerRadius: CGFloat = 24
    /// The panel's distance from the screen's top, bottom and leading edges.
    /// The panel runs under the home indicator rather than stopping above
    /// it, so its top and bottom margins match.
    static let panelInset: CGFloat = 10
    static let edgeSwipeActivationWidth: CGFloat = 24
    static let revealSwipeThreshold: CGFloat = 42

    /// Whether a drag translation moves inward from the leading edge enough
    /// to reveal the collapsed sidebar (rightward in LTR, leftward in RTL).
    static func triggersReveal(translation: CGSize, layoutDirection: LayoutDirection) -> Bool {
        let inward = layoutDirection == .rightToLeft ? -translation.width : translation.width
        return inward > revealSwipeThreshold && abs(translation.width) > abs(translation.height)
    }
}

/// Hosts the open iPhone Duo's collapsible Liquid Glass left sidebar beside
/// the detail navigation stack.
struct OpenDuoSidebarShell<Detail: View>: View {
    let sections: [MacSidebarSection]
    let highlightedDestinationID: MainTabDestinationID?
    let canRevealFromEdge: Bool
    let onSelect: (MainTabDestinationID) -> Void
    let onOpenSettings: () -> Void
    let onOpenRequests: () -> Void
    let onSwitchProfile: () -> Void
    let onSignOut: () -> Void
    @ViewBuilder let detail: () -> Detail

    @Environment(AppRouter.self) private var router
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var isExpanded = true
    @State private var isShowingControlPicker = false

    private var sidebarAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.24)
    }

    var body: some View {
        HStack(spacing: 0) {
            if isExpanded {
                OpenDuoSidebarPanel(
                    sections: sections,
                    highlightedDestinationID: highlightedDestinationID,
                    onSelect: onSelect,
                    onCollapse: { setExpanded(false) },
                    onOpenControlPicker: { isShowingControlPicker = true },
                    onOpenSettings: onOpenSettings,
                    onOpenRequests: onOpenRequests,
                    onOpenWatchParty: { router.navigate(to: .watchParty) },
                    onSwitchProfile: onSwitchProfile,
                    onSignOut: onSignOut
                )
                .frame(width: OpenDuoSidebarLayout.width)
                .padding(.leading, OpenDuoSidebarLayout.panelInset)
                .padding(.vertical, OpenDuoSidebarLayout.panelInset)
                // Also under the keyboard, which would otherwise squeeze the
                // panel while Search is typed into.
                .ignoresSafeArea(edges: .vertical)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            detailContainer
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.siloPageCanvas.ignoresSafeArea())
        .sheet(isPresented: $isShowingControlPicker) {
            SiloControlTargetPickerView(request: nil, controller: siloControl)
        }
    }

    private var detailContainer: some View {
        detail()
            .environment(
                \.sidebarToggle,
                isExpanded ? nil : SidebarToggleAction { setExpanded(true) }
            )
            .environment(\.reservesSidebarToggleSpace, false)
            .environment(\.hidesHeaderTopBarActions, isExpanded)
            .environment(\.isSidebarLayout, true)
            // Expanded, the sidebar's footer holds the now-playing card.
            // Collapsed, the card floats over the page. A safe-area inset
            // here never reached the pages inside the navigation stack, so
            // each page reserves the card's room itself
            // (`reservesOpenDuoNowPlayingCardRoom()`).
            .environment(\.openDuoNowPlayingCardCoversPage, !isExpanded)
            .overlay(alignment: .bottom) {
                if !isExpanded {
                    // Stays at the bottom, behind the keyboard, rather than
                    // riding up over the page's first rows while Search is
                    // typed into.
                    NowPlayingShelf(style: .card)
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                }
            }
            .overlay(alignment: .leading) {
                if !isExpanded && canRevealFromEdge {
                    Color.clear
                        .frame(width: OpenDuoSidebarLayout.edgeSwipeActivationWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(revealEdgeSwipeGesture)
                        .accessibilityHidden(true)
                }
            }
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        withAnimation(sidebarAnimation) {
            isExpanded = expanded
        }
    }

    private var revealEdgeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .local)
            .onEnded { value in
                guard OpenDuoSidebarLayout.triggersReveal(
                    translation: value.translation,
                    layoutDirection: layoutDirection
                ) else { return }
                setExpanded(true)
            }
    }
}

extension EnvironmentValues {
    /// Set on the open iPhone Duo where the now-playing card floats over the
    /// bottom of the page: by the sidebar shell while it is collapsed, and
    /// by the tab shell for pages pushed over the tabs.
    @Entry var openDuoNowPlayingCardCoversPage = false
}

extension View {
    /// Keeps a page's last row clear of the now-playing card the open iPhone
    /// Duo floats over it (`openDuoNowPlayingCardCoversPage`), sized by an
    /// invisible copy of the card (nothing while nothing plays). Apply to
    /// every page inside the shell's navigation stacks: the shells apply it
    /// to their root and pushed routes, and pages that push their own pages
    /// (Settings) apply it to those. A page reserves the room once however
    /// many of its layers apply this: the innermost one does. No-op
    /// everywhere else.
    func reservesOpenDuoNowPlayingCardRoom() -> some View {
        modifier(OpenDuoNowPlayingCardRoom())
    }
}

/// True when a layer inside the view already reserves the now-playing
/// card's room. Preferences flow up only within a page, never from a page
/// pushed over it, so this tells the layers of one page apart from the
/// pages it pushes.
private struct OpenDuoNowPlayingCardRoomReserved: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct OpenDuoNowPlayingCardRoom: ViewModifier {
    @Environment(\.openDuoNowPlayingCardCoversPage) private var cardCoversPage
    @State private var innerLayerReserves = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(OpenDuoNowPlayingCardRoomReserved.self) { innerLayerReserves = $0 }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if cardCoversPage, !innerLayerReserves {
                    NowPlayingShelf(style: .card)
                        .hidden()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .preference(key: OpenDuoNowPlayingCardRoomReserved.self, value: true)
    }
}

/// The floating Liquid Glass sidebar panel for Open iPhone Duo.
private struct OpenDuoSidebarPanel: View {
    let sections: [MacSidebarSection]
    let highlightedDestinationID: MainTabDestinationID?
    let onSelect: (MainTabDestinationID) -> Void
    let onCollapse: () -> Void
    let onOpenControlPicker: () -> Void
    let onOpenSettings: () -> Void
    let onOpenRequests: () -> Void
    let onOpenWatchParty: () -> Void
    let onSwitchProfile: () -> Void
    let onSignOut: () -> Void

    private let profileStore = CurrentProfileStore.shared
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.locale) private var locale

    private var coreDestinations: [MainTabDestination] {
        var result: [MainTabDestination] = []
        for section in sections where section.id != .libraries {
            for item in section.items where item.id != .app(.search) {
                result.append(item)
            }
        }
        return result
    }

    private var libraryDestinations: [MainTabDestination] {
        sections.first(where: { $0.id == .libraries })?.items ?? []
    }

    var body: some View {
        // The header, the Search row and the footer stay put and only the
        // destinations scroll, however many libraries there are. The list
        // asks for a fixed ideal height, so the number of libraries never
        // decides the fit; only when the pinned parts themselves do not fit
        // (accessibility text sizes) does the whole panel scroll instead,
        // which keeps every control reachable.
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 0) {
                header
                paddedSearchRow

                ScrollView(.vertical, showsIndicators: false) {
                    destinationsList
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: 120, idealHeight: 120, maxHeight: .infinity, alignment: .top)

                footerSection
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    paddedSearchRow
                    destinationsList
                    footerSection
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .siloGlass(in: RoundedRectangle(cornerRadius: OpenDuoSidebarLayout.panelCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OpenDuoSidebarLayout.panelCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .task { await profileStore.refresh() }
    }

    private var destinationsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(coreDestinations) { destination in
                sidebarRow(destination)
            }

            if !libraryDestinations.isEmpty {
                Text(.shellSidebarSectionLibraries)
                    .font(.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .foregroundStyle(Color.siloSecondaryText.opacity(0.85))
                    .padding(.horizontal, 12)
                    .padding(.top, 14)
                    .padding(.bottom, 4)

                ForEach(libraryDestinations) { destination in
                    sidebarRow(destination)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var footerSection: some View {
        if NowPlayingShelf.hasActiveAccessory(control: siloControl, audio: audioStore) {
            sidebarNowPlayingCard
                .padding(.horizontal, 10)
                .padding(.top, 8)
        }

        Divider()
            .overlay(Color.white.opacity(0.08))
            .padding(.horizontal, 12)
            .padding(.top, 8)

        footer
    }

    private var header: some View {
        HStack(spacing: 8) {
            SiloWordmarkView(width: 68)
                .padding(.leading, 4)

            Spacer(minLength: 0)

            Button(action: onCollapse) {
                Image(systemName: "sidebar.leading")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.siloOnSurface.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(.shellSidebarClose)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    /// Search is a destination like the rows below it, so it reads as one
    /// and shows as selected while Search is open; the page has the field.
    private var searchRow: some View {
        sidebarRow(
            id: .app(.search),
            title: Text(.topBarSearch),
            icon: "magnifyingglass",
            selectedIcon: "magnifyingglass"
        )
    }

    private var paddedSearchRow: some View {
        searchRow
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
    }

    private func sidebarRow(_ destination: MainTabDestination) -> some View {
        sidebarRow(
            id: destination.id,
            title: Text(destination.title),
            icon: destination.icon,
            selectedIcon: destination.selectedIcon
        )
    }

    private func sidebarRow(
        id: MainTabDestinationID,
        title: Text,
        icon: String,
        selectedIcon: String
    ) -> some View {
        let isSelected = highlightedDestinationID == id
        return Button {
            onSelect(id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? selectedIcon : icon)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 22)
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloOnSurface.opacity(0.72))

                title
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloOnSurface.opacity(0.84))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.15))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    @ViewBuilder
    private var sidebarNowPlayingCard: some View {
        if siloControl.remotePlaybackEngaged {
            let targetName = siloControl.engagedTargetName ?? "Silo TV"
            let stateTitle = siloControl.state?.title
            let titleText = (!siloControl.isReconnecting && siloControl.hasRemotePlayback)
                ? ((stateTitle?.isEmpty == false ? stateTitle : nil) ?? targetName)
                : targetName
            HStack(spacing: 8) {
                Button {
                    siloControl.showRemoteControl()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "appletvremote.gen4.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.siloOnSurface)
                            .frame(width: 34, height: 34)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.white.opacity(0.10))
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(titleText)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.siloOnSurface)
                                .lineLimit(1)
                            Text(targetName)
                                .font(.caption2)
                                .foregroundStyle(Color.siloSecondaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !siloControl.isReconnecting && siloControl.hasRemotePlayback {
                    Button {
                        siloControl.togglePlayPauseOptimistic()
                    } label: {
                        Image(systemName: siloControl.clock.isPlaying() ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.siloOnSurface)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(siloControl.clock.isPlaying() ? Text(.playerAudioPause) : Text(.playerAudioPlay))
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
        } else if audioStore.player.hasActiveSession {
            let player = audioStore.player
            HStack(spacing: 8) {
                Button {
                    audioStore.showFullPlayer()
                } label: {
                    HStack(spacing: 8) {
                        AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 6)
                            .frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.siloOnSurface)
                                .lineLimit(1)
                            if let chapter = player.currentChapter {
                                Text(chapter.displayTitle(locale: locale))
                                    .font(.caption2)
                                    .foregroundStyle(Color.siloSecondaryText)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            ProfileAvatarMenu(
                profile: profileStore.profile,
                showsName: true,
                onOpenSettings: onOpenSettings,
                onOpenRequests: onOpenRequests,
                onOpenWatchParty: onOpenWatchParty,
                onSwitchProfile: onSwitchProfile,
                onSignOut: onSignOut
            )

            SiloControlModeButton(controller: siloControl, onChooseTarget: onOpenControlPicker)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}
#endif
