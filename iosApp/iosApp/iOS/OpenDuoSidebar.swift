#if os(iOS)
import SwiftUI

/// Pure layout rules for the Open iPhone Duo collapsible left sidebar.
enum OpenDuoSidebarLayout {
    enum Mode: Equatable {
        /// Open Duo landscape (`951 x 669 pt`): persistent side-by-side sidebar,
        /// collapsible by the user to reclaim the full canvas.
        case sideBySide
        /// Open Duo portrait (`669 x 951 pt`): collapsed by default, slides over
        /// the detail column as a floating Liquid Glass drawer when invoked.
        case overlay
    }

    static let sideBySideWidth: CGFloat = 248
    static let overlayWidth: CGFloat = 272
    static let panelCornerRadius: CGFloat = 24
    static let edgeSwipeActivationWidth: CGFloat = 24

    static func mode(for size: CGSize) -> Mode {
        size.width > size.height ? .sideBySide : .overlay
    }

    static func defaultExpanded(for mode: Mode) -> Bool {
        mode == .sideBySide
    }

    static let revealSwipeThreshold: CGFloat = 42
    static let dismissSwipeThreshold: CGFloat = 48

    /// Whether a drag translation moves inward from the leading edge enough
    /// to reveal the collapsed sidebar (rightward in LTR, leftward in RTL).
    static func triggersReveal(translation: CGSize, layoutDirection: LayoutDirection) -> Bool {
        let inward = layoutDirection == .rightToLeft ? -translation.width : translation.width
        return inward > revealSwipeThreshold && abs(translation.width) > abs(translation.height)
    }

    /// Whether a drag translation moves back toward the leading edge enough
    /// to dismiss the expanded overlay drawer (leftward in LTR, rightward in RTL).
    static func triggersDismiss(translation: CGSize, layoutDirection: LayoutDirection) -> Bool {
        let inward = layoutDirection == .rightToLeft ? -translation.width : translation.width
        return inward < -dismissSwipeThreshold && abs(translation.width) > abs(translation.height)
    }
}

/// Hosts the Open iPhone Duo collapsible Liquid Glass left sidebar beside (in
/// landscape) or overlaid above (in portrait) the detail navigation stack.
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
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var mode: OpenDuoSidebarLayout.Mode = .sideBySide
    @State private var isExpanded = true
    @State private var hasMeasuredInitialSize = false
    @State private var isShowingControlPicker = false

    private var showsSideBySideSidebar: Bool {
        mode == .sideBySide && isExpanded
    }

    private var showsOverlaySidebar: Bool {
        mode == .overlay && isExpanded
    }

    private var sidebarAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.24)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if showsSideBySideSidebar {
                    sidebarPanel(dismissAfterSelection: false)
                        .frame(width: OpenDuoSidebarLayout.sideBySideWidth)
                        .padding(.leading, 10)
                        .padding(.vertical, 10)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }

                detailContainer
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color.siloPageCanvas.ignoresSafeArea())

            if showsOverlaySidebar {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismissSidebar() }
                    .transition(.opacity)
                    .zIndex(1)

                sidebarPanel(dismissAfterSelection: true)
                    .frame(width: OpenDuoSidebarLayout.overlayWidth)
                    .padding(.leading, 12)
                    .padding(.vertical, 12)
                    .gesture(dismissSwipeGesture)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .zIndex(2)
            }
        }
        .onGeometryChange(for: OpenDuoSidebarLayout.Mode.self) { proxy in
            OpenDuoSidebarLayout.mode(for: proxy.size)
        } action: { newMode in
            if !hasMeasuredInitialSize {
                hasMeasuredInitialSize = true
                mode = newMode
                isExpanded = OpenDuoSidebarLayout.defaultExpanded(for: newMode)
            } else if newMode != mode {
                mode = newMode
                withAnimation(sidebarAnimation) {
                    isExpanded = OpenDuoSidebarLayout.defaultExpanded(for: newMode)
                }
            }
        }
        .sheet(isPresented: $isShowingControlPicker) {
            SiloControlTargetPickerView(request: nil, controller: siloControl)
        }
    }

    private var detailContainer: some View {
        detail()
            .environment(
                \.sidebarToggle,
                showsSideBySideSidebar ? nil : SidebarToggleAction(perform: toggleSidebar)
            )
            .environment(\.reservesSidebarToggleSpace, false)
            .environment(\.hidesHeaderTopBarActions, showsSideBySideSidebar)
            .environment(\.isSidebarLayout, true)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !showsSideBySideSidebar {
                    NowPlayingShelf(style: .card)
                }
            }
            .overlay(alignment: .leading) {
                if !isExpanded && canRevealFromEdge {
                    Color.clear
                        .frame(width: OpenDuoSidebarLayout.edgeSwipeActivationWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(revealEdgeSwipeGesture)
                        .allowsHitTesting(true)
                        .accessibilityHidden(true)
                }
            }
    }

    private func sidebarPanel(dismissAfterSelection: Bool) -> some View {
        OpenDuoSidebarPanel(
            sections: sections,
            highlightedDestinationID: highlightedDestinationID,
            onSelect: { destinationID in
                onSelect(destinationID)
                if dismissAfterSelection {
                    dismissSidebar()
                }
            },
            onCollapse: { dismissSidebar() },
            onOpenControlPicker: { isShowingControlPicker = true },
            onOpenSettings: {
                if dismissAfterSelection { dismissSidebar() }
                onOpenSettings()
            },
            onOpenRequests: {
                if dismissAfterSelection { dismissSidebar() }
                onOpenRequests()
            },
            onOpenWatchParty: {
                if dismissAfterSelection { dismissSidebar() }
                router.navigate(to: .watchParty)
            },
            onSwitchProfile: {
                if dismissAfterSelection { dismissSidebar() }
                onSwitchProfile()
            },
            onSignOut: {
                if dismissAfterSelection { dismissSidebar() }
                onSignOut()
            }
        )
    }

    private func toggleSidebar() {
        withAnimation(sidebarAnimation) {
            isExpanded.toggle()
        }
    }

    private func dismissSidebar() {
        guard isExpanded else { return }
        withAnimation(sidebarAnimation) {
            isExpanded = false
        }
    }

    private var revealEdgeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .local)
            .onEnded { value in
                guard OpenDuoSidebarLayout.triggersReveal(
                    translation: value.translation,
                    layoutDirection: layoutDirection
                ) else { return }
                withAnimation(sidebarAnimation) {
                    isExpanded = true
                }
            }
    }

    private var dismissSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .local)
            .onEnded { value in
                guard OpenDuoSidebarLayout.triggersDismiss(
                    translation: value.translation,
                    layoutDirection: layoutDirection
                ) else { return }
                dismissSidebar()
            }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // At accessibility text sizes, scroll the entire sidebar so
                // Search, destinations, Now Playing, and footer actions all
                // stay reachable even in short windows or the portrait overlay.
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        searchPill
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                        destinationsList
                        footerSection
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    searchPill
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)

                    ScrollView(.vertical, showsIndicators: false) {
                        destinationsList
                    }
                    .scrollBounceBehavior(.basedOnSize)

                    footerSection
                }
            }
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

    private var searchPill: some View {
        let isSelected = highlightedDestinationID == .app(.search)
        return Button {
            onSelect(.app(.search))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloSecondaryText)
                Text(.topBarSearch)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloSecondaryText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(
                Capsule()
                    .fill(Color.white.opacity(isSelected ? 0.18 : 0.08))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(isSelected ? 0.16 : 0.06), lineWidth: 0.75)
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.topBarSearch)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private func sidebarRow(_ destination: MainTabDestination) -> some View {
        let isSelected = highlightedDestinationID == destination.id
        return Button {
            onSelect(destination.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? destination.selectedIcon : destination.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 22)
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloOnSurface.opacity(0.72))

                Text(destination.title)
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
