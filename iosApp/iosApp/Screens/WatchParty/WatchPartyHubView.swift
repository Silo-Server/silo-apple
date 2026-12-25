import SwiftUI

private extension WatchPartyRoom {
    var controlLabel: LocalizedStringResource {
        if guestsCanSeek { return .watchPartyNextEveryone }
        return guestControlPolicy == .guestPlayPause ? .watchPartyOptionsGuestsPlayPause : .watchPartyOptionsHostOnly
    }
}

/// The Watch Party route. Shows the create/join entry when nobody is engaged
/// and the room lobby while a party is active. The film is the room: its
/// artwork fills the screen and the lobby's members sit over it as seats.
struct WatchPartyHubView: View {
    var session: WatchPartySession = .shared
    @State private var openedDebugInvitation = false
    @State private var isCheckingSupport = false
    @State private var roomSheet: WatchPartyRoomSheet?
    @State private var confirmsEnd = false
    /// The app language, so a switch re-renders the resolved labels.
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            if session.isEngaged {
                WatchPartyLobbyView(session: session, sheet: $roomSheet, confirmsEnd: $confirmsEnd)
            } else if let preview = session.selectionPreview, session.isBusy {
                // Starting from a title: hold on its artwork, which the lobby
                // keeps, rather than flashing the create-or-join page.
                ZStack {
                    WatchPartyBackdrop(url: preview.backdropUrl ?? preview.posterUrl,
                                       thumbhash: preview.backdropUrl != nil ? preview.backdropThumbhash : preview.posterThumbhash,
                                       isPoster: preview.backdropUrl == nil,
                                       hidesStill: preview.hidesBackdrop(with: EpisodeSpoilerPreferences.shared.settings))
                    #if os(tvOS)
                    // Nothing else here can hold focus while the party starts;
                    // without an owner Menu cannot leave a slow request.
                    ProgressView().tint(Color.siloSecondaryText)
                        .tvPageFocusOwner(focusRequest: 0, isTopMenuFocused: false,
                                          accessibilityLabel: AppLanguage.string(.watchPartyPageStarting), onMoveUp: nil)
                    #else
                    ProgressView().tint(Color.siloSecondaryText)
                        .accessibilityLabel(.watchPartyPageStarting)
                    #endif
                }
            } else {
                WatchPartyEntryView(session: session, isCheckingSupport: isCheckingSupport,
                    onCheckSupport: { Task { await checkSupport() } })
            }
        }
        .modifier(WatchPartyRoomSheets(session: session, sheet: $roomSheet, confirmsEnd: $confirmsEnd))
        #if os(macOS)
        .frame(maxWidth: 920)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(.watchPartyTitle)
        #endif
        #if os(iOS)
        .navigationTitle(.watchPartyTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        #endif
        .onChange(of: session.isEngaged) { _, engaged in
            if !engaged, session.connection != .ended { Task { await checkSupport() } }
        }
        .sensoryFeedback(.success, trigger: session.isEngaged) { _, engaged in engaged }
        .task {
            if !session.isEngaged, session.connection != .ended || session.capabilities == nil { await checkSupport() }
            #if DEBUG
            guard !openedDebugInvitation else { return }
            openedDebugInvitation = true
            if let index = CommandLine.arguments.firstIndex(of: "-debugWatchPartyCode"),
               index + 1 < CommandLine.arguments.count {
                await session.join(code: CommandLine.arguments[index + 1])
            }
            #endif
        }
    }

    private func checkSupport() async {
        guard !isCheckingSupport else { return }
        isCheckingSupport = true
        await session.refreshCapabilities()
        isCheckingSupport = false
    }
}

/// Opened from Back inside party playback. The player stays mounted below.
struct WatchPartyRoomPanel: View {
    let session: WatchPartySession
    /// The player below reached the end of the title.
    var playbackEnded = false
    @Environment(\.dismiss) private var dismiss
    @State private var roomSheet: WatchPartyRoomSheet?
    @State private var confirmsEnd = false

    var body: some View {
        NavigationStack {
            Group {
                if session.isEngaged {
                    WatchPartyLobbyView(session: session, sheet: $roomSheet, confirmsEnd: $confirmsEnd,
                        onReturnToPlayback: { dismiss() }, playbackEnded: playbackEnded)
                }
            }
            .modifier(WatchPartyRoomSheets(session: session, sheet: $roomSheet, confirmsEnd: $confirmsEnd))
            #if os(iOS)
            .navigationTitle(.watchPartyTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            #endif
            .onChange(of: session.isEngaged) { _, engaged in
                if !engaged { dismiss() }
            }
        }
    }
}

enum WatchPartyRoomSheet: String, Identifiable {
    case select, suggest, invite
    #if os(tvOS)
    case end
    #endif
    var id: String { rawValue }
}

/// Attach presentation once to the containing view; a modifier on the
/// room's section Group creates one presenter for every generated row.
private struct WatchPartyRoomSheets: ViewModifier {
    let session: WatchPartySession
    @Binding var sheet: WatchPartyRoomSheet?
    @Binding var confirmsEnd: Bool
    @Environment(AppRouter.self) private var router

    /// tvOS sheets are fixed-size cards that clip the invitation and cramp the
    /// picker grid, so everything but the End confirmation gets a full-screen
    /// cover there.
    private var cardSheet: Binding<WatchPartyRoomSheet?> {
        #if os(tvOS)
        Binding(get: { sheet == .end ? sheet : nil }, set: { sheet = $0 })
        #else
        $sheet
        #endif
    }

    #if os(tvOS)
    private var coverSheet: Binding<WatchPartyRoomSheet?> {
        Binding(get: { sheet == .end ? nil : sheet }, set: { sheet = $0 })
    }
    #endif

    /// One stack per destination for both presenters. Choosing a title here
    /// must never start solo playback.
    private func destinationStack(_ destination: WatchPartyRoomSheet) -> some View {
        NavigationStack {
            switch destination {
            case .select: WatchPartyMediaPicker(session: session, purpose: .select)
            case .suggest: WatchPartyMediaPicker(session: session, purpose: .suggest)
            case .invite: WatchPartyInviteView(session: session)
            #if os(tvOS)
            case .end: WatchPartyEndConfirmation(session: session)
            #endif
            }
        }
        .environment(\.allowsDirectPlayback, false)
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 860, minHeight: 490, idealHeight: 640)
        #endif
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: cardSheet, onDismiss: { router.watchPartySheetDidDismiss() }) { destination in
                destinationStack(destination)
            }
            #if os(tvOS)
            .fullScreenCover(item: coverSheet, onDismiss: { router.watchPartySheetDidDismiss() }) { destination in
                // Same hosting as the tab shell: the stack sits edge-to-edge so
                // Skyline rows inside it see no horizontal safe area. Applying
                // this inside the stack instead leaves each row's scroll view
                // with an automatic inset that shows the moment focus leaves it.
                destinationStack(destination)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            }
            #endif
            .onChange(of: session.playbackContext) { _, context in
                if context != nil, sheet != nil { sheet = nil }
            }
            .onChange(of: session.isEngaged) { _, engaged in
                if !engaged {
                    sheet = nil
                    confirmsEnd = false
                }
            }
            #if !os(tvOS)
            .confirmationDialog(.watchPartyEndConfirmTitle, isPresented: $confirmsEnd, titleVisibility: .visible) {
                Button(.watchPartyEndConfirm, role: .destructive) { Task { await session.endParty() } }
            }
            #endif
    }
}

#if os(tvOS)
private struct WatchPartyEndConfirmation: View {
    let session: WatchPartySession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 32) {
            Text(.watchPartyEndConfirmTitle).font(.title2)
            HStack(spacing: 24) {
                Button { dismiss() } label: { Text(.commonCancel) }
                    .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                Button(role: .destructive) {
                    dismiss()
                    Task { await session.endParty() }
                } label: { Text(.watchPartyEndConfirm) }
                    .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
            }
        }
        .padding(64)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onExitCommand { dismiss() }
    }
}
#endif

// MARK: - Entry (not engaged)

private struct WatchPartyEntryView: View {
    let session: WatchPartySession
    let isCheckingSupport: Bool
    let onCheckSupport: () -> Void
    @State private var invitation = ""
    #if os(tvOS)
    @FocusState private var focused: EntryFocus?
    private enum EntryFocus: Hashable { case create, vote, rejoin, code, join, retry }
    #endif

    var body: some View {
        ZStack {
            WatchPartyBackdrop(url: nil)
            #if os(tvOS)
            tvLayout
            #else
            phoneLayout
            #endif
        }
    }

    private var headline: some View {
        VStack(alignment: .leading, spacing: WatchPartyMetrics.body * 0.6) {
            WatchPartyEyebrow(text: .watchPartyTitle)
            Text(.watchPartyPageHeadline)
                .font(.system(size: WatchPartyMetrics.heroTitle, weight: .bold))
                .tracking(-WatchPartyMetrics.heroTitle * 0.02)
                .lineSpacing(-WatchPartyMetrics.heroTitle * 0.05)
                .foregroundStyle(Color.siloOnSurface)
            Text(.watchPartyPageBody)
                .font(.system(size: WatchPartyMetrics.body))
                .foregroundStyle(Color.siloSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder
    private var statusBanner: some View {
        if let message = session.errorMessage {
            WatchPartyBanner(message: message, tone: .warning)
        } else if !session.supportsSynchronizedParty {
            WatchPartyBanner(isCheckingSupport
                ? LocalizedStringResource.watchPartyPageChecking
                : .watchPartyPageUnavailable)
        }
    }

    @ViewBuilder
    private var recentRow: some View {
        if let recent = session.recentRoom {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    Task { await session.rejoinRecent() }
                } label: {
                    Label(rejoinTitle(recent), systemImage: "arrow.clockwise")
                        .lineLimit(1)
                }
                .buttonStyle(WatchPartyButtonStyle(kind: .outlined))
                .disabled(session.locksControls || !session.supportsSynchronizedParty)
                #if os(tvOS)
                .focused($focused, equals: .rejoin)
                #endif
                if session.wasReplaced {
                    Text(.watchPartyRejoinTakeOver)
                        .font(.system(size: WatchPartyMetrics.caption))
                        .foregroundStyle(Color.siloSecondaryText)
                }
            }
        }
    }

    private func rejoinTitle(_ recent: WatchPartyRecentRoom) -> LocalizedStringResource {
        if session.wasReplaced { return .watchPartyRejoinContinueHere }
        return recent.selectedTitle.map { LocalizedStringResource.watchPartyRejoinTitle($0) } ?? .watchPartyRejoinRecent
    }

    private var createButtons: some View {
        Group {
            Button {
                Task { await session.create(mode: .hostPick) }
            } label: {
                Label(.watchPartyPageStart, systemImage: "plus")
            }
            .buttonStyle(WatchPartyButtonStyle(kind: .primary))
            .accessibilityIdentifier("watchParty.create")
            #if os(tvOS)
            .focused($focused, equals: .create)
            #endif
            Button {
                Task { await session.create(mode: .vote) }
            } label: {
                Text(.watchPartyPageStartVote)
            }
            .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
            #if os(tvOS)
            .focused($focused, equals: .vote)
            #endif
        }
        .disabled(session.locksControls || !session.supportsSynchronizedParty)
    }

    private var joinField: some View {
        HStack(spacing: 10) {
            TextField(text: $invitation, prompt: Text(.watchPartyHubCodeField)) { Text(.watchPartyHubCodeField) }
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                .textFieldStyle(.plain)
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .padding(.horizontal, 14)
                .frame(height: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.siloChromeRestingFill))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.siloChromeRestingBorder, lineWidth: 1))
                #endif
                .accessibilityIdentifier("watchParty.invitation")
                #if os(tvOS)
                .focused($focused, equals: .code)
                #endif
            #if os(iOS)
            PasteButton(payloadType: String.self) { values in
                if let value = values.first { invitation = value }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.roundedRectangle(radius: 14))
            .tint(Color.siloChromeRestingFill)
            #endif
        }
    }

    private var joinButton: some View {
        Button {
            Task { await session.join(invitation: invitation) }
        } label: {
            Text(.watchPartyCodeJoinParty)
        }
        .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
        .disabled(invitation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.locksControls || !session.supportsSynchronizedParty)
        .accessibilityIdentifier("watchParty.join")
        #if os(tvOS)
        .focused($focused, equals: .join)
        #endif
    }

    @ViewBuilder
    private var retryButton: some View {
        if !session.supportsSynchronizedParty {
            Button(action: onCheckSupport) { Text(.watchPartyPageCheckAgain) }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(isCheckingSupport)
                #if os(tvOS)
                .focused($focused, equals: .retry)
                #endif
        }
    }

    #if os(tvOS)
    private var tvLayout: some View {
        HStack(alignment: .top, spacing: 120) {
            VStack(alignment: .leading, spacing: 40) {
                headline
                statusBanner
            }
            .frame(width: 760, alignment: .topLeading)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 16) {
                    WatchPartyEyebrow(text: .watchPartyHubHostSection)
                    createButtons
                    recentRow
                }
                .focusSection()
                VStack(alignment: .leading, spacing: 16) {
                    WatchPartyEyebrow(text: .watchPartyHubJoinSection)
                    joinField
                    joinButton
                    retryButton
                }
                .focusSection()
            }
            .frame(width: 640, alignment: .topLeading)
        }
        .padding(.horizontal, WatchPartyMetrics.pageInset)
        .padding(.top, 220)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .defaultFocus($focused, session.recentRoom != nil ? .rejoin : .create, priority: .userInitiated)
    }
    #else
    private var phoneLayout: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                headline
                    .padding(.top, 24)
                statusBanner
                VStack(spacing: 10) {
                    createButtons
                    recentRow
                }
                VStack(alignment: .leading, spacing: 10) {
                    WatchPartyEyebrow(text: .watchPartyHubHaveCode)
                    joinField
                    joinButton
                    retryButton
                }
            }
            .padding(.horizontal, WatchPartyMetrics.pageInset)
            .padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.interactively)
    }
    #endif
}

// MARK: - Lobby (engaged)

struct WatchPartyLobbyView: View {
    let session: WatchPartySession
    @Binding var sheet: WatchPartyRoomSheet?
    @Binding var confirmsEnd: Bool
    var onReturnToPlayback: (() -> Void)? = nil
    var playbackEnded = false
    @Environment(AppRouter.self) private var router
    /// The app language, so a switch re-renders the resolved labels.
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @FocusState private var focused: LobbyFocus?
    private enum LobbyFocus: Hashable { case code, primary, secondary, more }
    @State private var showsHostControls = false
    /// End was chosen in the options; its confirmation opens once they close.
    @State private var opensEndConfirmation = false
    #endif

    var body: some View {
        if let room = displayRoom {
            ZStack {
                WatchPartyBackdrop(
                    url: displayedItem?.backdropUrl ?? displayedItem?.posterUrl ?? leadingSuggestionPoster,
                    thumbhash: displayedItem?.backdropUrl != nil ? displayedItem?.backdropThumbhash : displayedItem?.posterThumbhash,
                    isPoster: displayedItem?.backdropUrl == nil,
                    hidesStill: backdropHidesStill,
                    fallbackUrl: displayedItem?.standInBackdropUrl)
                #if os(tvOS)
                tvLobby(room)
                    .tvFocusCover(isPresented: showsHostControls, onDismiss: {
                        guard opensEndConfirmation else { return }
                        opensEndConfirmation = false
                        openSheet(.end)
                    }) {
                        WatchPartyHostControlsOverlay(session: session, room: room, onEnd: { opensEndConfirmation = true },
                            dismiss: { showsHostControls = false })
                    }
                #else
                phoneLobby(room)
                #endif
            }
            .animation(.easeOut(duration: SiloTheme.normalDuration), value: room.selectedContentId)
            .task(id: LobbyEntry(revision: lobbyEntryRevision, chooseTitle: session.wantsTitlePicker)) {
                // The full-screen player has its own room panel. Only the
                // lobby underneath it can present the next picker.
                guard lobbyEntryRevision != nil else { return }
                await Task.yield()
                guard !Task.isCancelled, lobbyEntryRevision != nil else { return }
                if session.takeTitlePickerRequest() {
                    openSheet(.select)
                    return
                }
                #if os(tvOS)
                // Default focus alone lets the first seat take focus when
                // the player cover is dismissed after a countdown.
                if case .start = primaryAction, !showsHostControls {
                    focused = .primary
                }
                #endif
            }
        }
    }

    // A cancellation receipt can arrive after the lobby is already visible.
    private struct LobbyEntry: Equatable {
        let revision: Int64?
        let chooseTitle: Bool
    }

    private var lobbyEntryRevision: Int64? {
        guard onReturnToPlayback == nil, router.presentedPlayer == nil, sheet == nil, !router.watchPartySheetPresented,
              session.room?.phase == .lobby, session.room?.selfCanManageRoom == true,
              session.room?.selectionMode == .hostPick, !session.locksControls, isConnected else { return nil }
        return session.room?.selectionRevision
    }

    /// The room as laid out. A host pick still in flight counts as chosen, so
    /// a party started from a title doesn't pass through the empty lobby.
    private var displayRoom: WatchPartyRoom? {
        guard var room = session.room else { return nil }
        if room.selectedContentId?.isEmpty ?? true, room.selectionMode == .hostPick,
           let preview = session.selectionPreview {
            room.selectedContentId = preview.contentId
        }
        return room
    }

    /// The loaded title, or the caller's preview of it until the catalog read lands.
    private var displayedItem: WatchPartySelectedItem? {
        if let item = session.selectedItem { return item }
        guard let preview = session.selectionPreview, preview.contentId == displayRoom?.selectedContentId else { return nil }
        return preview
    }

    /// Protection for whichever artwork the backdrop shows: the displayed
    /// item's own, or the leading suggestion's poster when it has none.
    private var backdropHidesStill: Bool {
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        if let item = displayedItem, item.backdropUrl != nil || item.posterUrl != nil {
            return item.hidesBackdrop(with: spoilers)
        }
        return leadingSuggestion?.hidesPoster(with: spoilers) ?? false
    }

    private var leadingSuggestion: WatchPartySuggestion? {
        guard session.room?.selectionMode == .vote else { return nil }
        return session.voteWinner ?? session.votes.rows.first
    }

    private var leadingSuggestionPoster: String? {
        let poster = leadingSuggestion?.posterUrl
        return poster?.isEmpty == false ? poster : nil
    }

    private func openSheet(_ destination: WatchPartyRoomSheet) {
        router.watchPartySheetWillPresent()
        sheet = destination
    }

    private var primaryAction: WatchPartyPrimaryAction {
        guard let room = displayRoom else { return .none }
        // A pending pick lays out as Start; the button stays disabled until the room confirms it.
        let pendingPick = session.room?.selectedContentId != room.selectedContentId
        return WatchPartyLobbyPolicy.primaryAction(room: room, capabilities: session.capabilities,
            canStart: session.canStartPlayback || pendingPick, winnerTitle: session.voteWinner?.title,
            selectionUnavailable: session.selectedItemUnavailable, playbackEnded: playbackEnded)
    }

    private var isConnected: Bool { session.connection == .connected }

    // MARK: Shared pieces

    private func connectionDot(_ room: WatchPartyRoom) -> some View {
        let hostAway = !room.hostConnected && room.selfRole != .host
        let (color, text): (Color, LocalizedStringResource) = {
            switch session.connection {
            case .connected where hostAway: return (.requestAmber, .watchPartyConnectionHostAway)
            case .connected:
                let here = room.members.filter(\.connected).count
                return (.requestEmerald, here <= 1 ? .watchPartyConnectionOpen : .watchPartyConnectionHere(here))
            case .connecting: return (.siloSecondaryText, .watchPartyConnectionConnecting)
            case .reconnecting: return (.requestAmber, .watchPartyConnectionReconnecting)
            case .ended, .failed, .idle: return (.requestRose, .watchPartyConnectionDisconnected)
            }
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: WatchPartyMetrics.caption * 0.55, height: WatchPartyMetrics.caption * 0.55)
            Text(text).font(.system(size: WatchPartyMetrics.caption)).foregroundStyle(Color.siloSecondaryText)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func statusBanner(_ room: WatchPartyRoom) -> some View {
        if let message = session.errorMessage {
            WatchPartyBanner(message: message, tone: .warning)
        } else if session.selectedItemUnavailable {
            WatchPartyBanner(room.selfCanManageRoom
                ? LocalizedStringResource.watchPartyBannerUnavailableManager
                : .watchPartyBannerUnavailableGuest(hostName(room)), tone: .warning)
        } else if !room.hostConnected && room.selfRole != .host {
            WatchPartyBanner(.watchPartyBannerHostAway(hostName(room)), tone: .warning)
        } else if session.connection == .reconnecting {
            WatchPartyBanner(.watchPartyBannerReconnecting)
        }
    }

    private func hostName(_ room: WatchPartyRoom) -> String {
        room.members.first(where: \.isHost)?.displayName ?? AppLanguage.string(.watchPartyTheHost)
    }

    /// Eyebrow + title + facts. In vote mode before a winner, the question is the title.
    private func heroText(_ room: WatchPartyRoom, titleSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: titleSize * 0.28) {
            if room.selectionMode == .vote && room.phase == .lobby {
                WatchPartyEyebrow(text: .watchPartyEyebrowVoting(session.votes.rows.count))
                Text(.watchPartyHeroVoteTitle)
                    .font(.system(size: titleSize, weight: .bold))
                    .tracking(-titleSize * 0.02)
                    .foregroundStyle(Color.siloOnSurface)
                Text(room.selfCanManageRoom
                     ? LocalizedStringResource.watchPartyHeroVoteCaptionManager
                     : .watchPartyHeroVoteCaptionGuest(hostName(room)))
                    .font(.system(size: WatchPartyMetrics.body))
                    .foregroundStyle(Color.siloSecondaryText)
            } else if let item = displayedItem {
                WatchPartyEyebrow(text: room.phase == .playing
                                  ? LocalizedStringResource.watchPartyEyebrowNowWatching : .watchPartyEyebrowUpNext)
                Text(item.title)
                    .font(.system(size: titleSize, weight: .bold))
                    .tracking(-titleSize * 0.02)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(3)
                    .minimumScaleFactor(0.7)
                factsLine(item)
                Text(room.selfRole == .host ? LocalizedStringResource.watchPartyHeroYouChose : .watchPartyHeroHostChose(hostName(room)))
                    .font(.system(size: WatchPartyMetrics.caption))
                    .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
            } else if room.selectedContentId != nil {
                WatchPartyEyebrow(text: room.phase == .playing
                                  ? LocalizedStringResource.watchPartyEyebrowNowWatching : .watchPartyEyebrowUpNext)
                Text(session.selectedItemUnavailable ? LocalizedStringResource.watchPartyHeroHidden : .watchPartyHeroLoading)
                    .font(.system(size: titleSize, weight: .bold))
                    .foregroundStyle(Color.siloSecondaryText)
                Text(room.selfRole == .host ? LocalizedStringResource.watchPartyHeroYouChose : .watchPartyHeroHostChose(hostName(room)))
                    .font(.system(size: WatchPartyMetrics.caption))
                    .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
            } else {
                WatchPartyEyebrow(text: .watchPartyEyebrowOpen)
                Text(room.selfCanManageRoom ? LocalizedStringResource.watchPartyHeroPick : .watchPartyHeroWaiting(hostName(room)))
                    .font(.system(size: titleSize, weight: .bold))
                    .tracking(-titleSize * 0.02)
                    .foregroundStyle(Color.siloOnSurface)
                Text(room.selfCanManageRoom
                     ? LocalizedStringResource.watchPartyHeroPickCaption
                     : .watchPartyHeroWaitingCaption(hostName(room)))
                    .font(.system(size: WatchPartyMetrics.body))
                    .foregroundStyle(Color.siloSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func factsLine(_ item: WatchPartySelectedItem) -> some View {
        HStack(spacing: 8) {
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                Text(subtitle)
            }
            ForEach(Array(item.factsLine.enumerated()), id: \.offset) { index, fact in
                if index > 0 || item.subtitle?.isEmpty == false { Text("·").foregroundStyle(Color.siloSecondaryText.opacity(0.5)) }
                Text(fact)
            }
            ForEach(item.qualityChips, id: \.self) { chip in
                Text(chip)
                    .font(.system(size: WatchPartyMetrics.caption * 0.85, weight: .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.siloSecondaryText.opacity(0.5), lineWidth: 1))
            }
        }
        .font(.system(size: WatchPartyMetrics.body - 1))
        .foregroundStyle(Color.siloSecondaryText)
        .lineLimit(1)
    }

    @ViewBuilder
    private func primaryButton(_ room: WatchPartyRoom) -> some View {
        switch primaryAction {
        case .chooseTitle:
            Button { openSheet(.select) } label: {
                Text(room.selectedContentId == nil ? LocalizedStringResource.watchPartyButtonChooseTitle : .watchPartyButtonChangeTitle)
            }
                .buttonStyle(WatchPartyButtonStyle(kind: .primary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.choose")
        case .start(let title):
            Button {
                Task { await session.startPlayback() }
            } label: {
                Label(startButtonTitle(room, winner: title), systemImage: "play.fill")
                    .lineLimit(1)
            }
            .buttonStyle(WatchPartyButtonStyle(kind: .primary))
            .disabled(!session.canStartPlayback || session.locksControls || !isConnected)
            .accessibilityIdentifier("watchParty.start")
        case .waitingForVotes:
            Button { openSheet(.suggest) } label: { Label(.watchPartyButtonSuggestTitle, systemImage: "plus") }
                .buttonStyle(WatchPartyButtonStyle(kind: .primary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.suggest")
        case .ready(let isReady):
            Button {
                session.setLobbyReady(!isReady)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isReady ? "checkmark" : "checkmark.circle")
                    Text(isReady ? LocalizedStringResource.watchPartyButtonYoureReady : .watchPartyButtonImReady)
                    if isReady {
                        Text(.watchPartyButtonTapToUndo).font(.system(size: WatchPartyMetrics.caption)).opacity(0.6)
                    }
                }
            }
            .buttonStyle(WatchPartyButtonStyle(kind: isReady ? .outlined : .primary))
            .disabled(!isConnected)
            .accessibilityIdentifier("watchParty.ready")
        case .returnToPlayback:
            Button {
                if let onReturnToPlayback { onReturnToPlayback() }
                else if let context = session.playbackContext { router.presentWatchParty(context) }
            } label: {
                Label(.watchPartyButtonReturnToPlayback, systemImage: "play.fill")
            }
            .buttonStyle(WatchPartyButtonStyle(kind: .primary))
        case .returnToLobby:
            Button { Task { await session.stopPlayback() } } label: {
                Label(.watchPartyButtonReturnToLobby, systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(WatchPartyButtonStyle(kind: .primary))
            .disabled(session.locksControls)
            .accessibilityIdentifier("watchParty.returnToLobby")
        case .none:
            EmptyView()
        }
    }

    private func startButtonTitle(_ room: WatchPartyRoom, winner: String?) -> LocalizedStringResource {
        if let winner { return .watchPartyButtonStartWinner(winner) }
        if let bookmark = room.bookmark, session.hasUpgrades {
            return .watchPartyNextResume(PlayerTimeFormatter.formatHMS(bookmark, locale: locale))
        }
        return .watchPartyButtonStartForEveryone
    }

    @ViewBuilder
    private func restartButton(_ room: WatchPartyRoom) -> some View {
        if room.selfCanManageRoom, session.hasUpgrades, room.bookmark != nil {
            Button(.watchPartyNextRestart) { Task { await session.startPlayback(fromBeginning: true) } }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(!session.canStartPlayback || session.locksControls || !isConnected)
                .accessibilityIdentifier("watchParty.restart")
        }
    }

    @ViewBuilder
    private func secondaryButton(_ room: WatchPartyRoom) -> some View {
        if room.phase == .lobby, room.selfCanManageRoom, room.selectionMode == .hostPick, room.selectedContentId != nil,
           case .start = primaryAction {
            Button { openSheet(.select) } label: { Text(.watchPartyButtonChangeTitle) }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.choose")
        } else if room.phase == .lobby, room.selectionMode == .vote, case .start = primaryAction {
            Button { openSheet(.suggest) } label: { Label(.watchPartyButtonSuggest, systemImage: "plus") }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.suggest")
        } else if room.phase == .lobby, room.selectionMode == .vote, !room.selfCanManageRoom {
            Button { openSheet(.suggest) } label: { Label(.watchPartyButtonSuggestTitle, systemImage: "plus") }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.suggest")
        } else if room.phase == .playing, room.selfCanManageRoom, room.selectionMode == .hostPick {
            // A new selection starts for everyone at once.
            Button { openSheet(.select) } label: { Text(.watchPartyButtonChooseSomethingElse) }
                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                .disabled(session.locksControls)
                .accessibilityIdentifier("watchParty.choose")
        }
    }

    @ViewBuilder
    private func hint(_ room: WatchPartyRoom) -> some View {
        let text: LocalizedStringResource? = {
            guard room.phase == .lobby else { return nil }
            if room.selfCanManageRoom {
                let waiting = WatchPartyLobbyPolicy.waitingNames(members: room.members)
                if room.selectionMode == .vote, session.voteWinner == nil {
                    return session.votes.rows.isEmpty ? .watchPartyHintSuggestToStart : .watchPartyHintNoVotes
                }
                if room.selectedContentId == nil, room.selectionMode == .hostPick { return nil }
                switch waiting.count {
                case 0: return room.members.filter(\.connected).count > 1 ? .watchPartyHintEveryoneReady : nil
                case 1: return .watchPartyHintNotReadyOneName(waiting[0])
                case 2: return .watchPartyHintNotReadyTwoNames(waiting[0], waiting[1])
                default: return .watchPartyHintNotReadyMoreNames(waiting[0], waiting[1])
                }
            }
            if room.selectionMode == .vote {
                if let winner = session.voteWinner?.title { return .watchPartyHintHostStartsWinner(hostName(room), winner) }
                return .watchPartyHintHostStartsTheWinner(hostName(room))
            }
            return room.selectedContentId == nil ? nil : .watchPartyHintHostStarts(hostName(room))
        }()
        if let text {
            Text(text)
                .font(.system(size: WatchPartyMetrics.caption))
                .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Phone

    #if !os(tvOS)
    private func phoneLobby(_ room: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack {
                        Button { openSheet(.invite) } label: { WatchPartyCodePill(code: room.code) }
                            .buttonStyle(.siloFlat)
                        connectionDot(room)
                        Spacer()
                        hostMenu(room)
                    }
                    .padding(.top, 8)
                    phoneHero(room)
                    statusBanner(room)
                    if room.phase == .lobby, room.selectionMode == .vote {
                        WatchPartyBallot(session: session, room: room, onSuggest: { openSheet(.suggest) })
                    } else if room.phase == .lobby, !session.votes.rows.isEmpty {
                        WatchPartyLobbySuggestions(session: session, room: room)
                    }
                    WatchPartySeatsRow(members: room.members, phase: room.phase, onInvite: { openSheet(.invite) })
                }
                .padding(.horizontal, WatchPartyMetrics.pageInset)
                .padding(.bottom, 16)
            }
            VStack(spacing: 10) {
                primaryButton(room)
                restartButton(room)
                secondaryButton(room)
                hint(room)
            }
            .padding(.horizontal, WatchPartyMetrics.pageInset)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.9), .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea())
        }
    }

    private func phoneHero(_ room: WatchPartyRoom) -> some View {
        // Keyed to the selection, not the loaded item, so the hero keeps its
        // shape while the title loads.
        let showsPoster = !(room.selectedContentId?.isEmpty ?? true) && !(room.selectionMode == .vote && room.phase == .lobby)
        return HStack(alignment: .bottom, spacing: 14) {
            if showsPoster {
                WatchPartyPoster(url: displayedItem?.posterUrl, thumbhash: displayedItem?.posterThumbhash, width: 112,
                                 hidesStill: displayedItem?.hidesPoster(with: EpisodeSpoilerPreferences.shared.settings) ?? false)
                    .shadow(color: .black.opacity(0.6), radius: 16, y: 10)
            }
            heroText(room, titleSize: WatchPartyMetrics.heroTitle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, showsPoster ? 120 : 40)
    }

    private func hostMenu(_ room: WatchPartyRoom) -> some View {
        Menu {
            if room.selfCanManageRoom {
                // Settings are submenus that show their current value, so
                // the top level reads as one aligned list.
                if room.phase == .lobby, session.capabilities?.selectionModeSwitch == true {
                    Picker(selection: Binding(get: { room.selectionMode }, set: { mode in
                        Task { await session.setMode(mode) }
                    })) {
                        Label(.watchPartyOptionsHost, systemImage: "person.fill").tag(WatchPartySelectionMode.hostPick)
                        Label(.watchPartyOptionsEveryoneVotes, systemImage: "hand.thumbsup").tag(WatchPartySelectionMode.vote)
                    } label: {
                        Label(.watchPartyOptionsWhoChooses, systemImage: "hand.point.up.left")
                        Text(room.selectionMode == .vote ? LocalizedStringResource.watchPartyOptionsEveryoneVotes : .watchPartyOptionsHost)
                    }
                    .pickerStyle(.menu)
                }
                if session.hasUpgrades {
                    Menu {
                        Button(.watchPartyNextHostOnly) { session.allowGuestControls(false) }
                        Button(.watchPartyNextSharedControls) { session.allowGuestControls(true) }
                    } label: {
                        Label(.watchPartyNextControls, systemImage: "playpause")
                        Text(room.controlLabel)
                    }
                    if room.selectionMode == .hostPick {
                        Toggle(isOn: Binding(get: { room.autoAdvance }, set: session.setAutoAdvance)) {
                            Label(.watchPartyNextAuto, systemImage: "forward.end")
                        }
                    }
                } else {
                    Picker(selection: Binding(get: { room.guestControlPolicy }, set: { policy in
                        Task { await session.setPolicy(policy) }
                    })) {
                        Label(.watchPartyOptionsHostOnly, systemImage: "person.fill").tag(WatchPartyGuestControlPolicy.hostOnly)
                        Label(.watchPartyOptionsHostAndGuests, systemImage: "person.2.fill").tag(WatchPartyGuestControlPolicy.guestPlayPause)
                    } label: {
                        Label(.watchPartyOptionsPlayPause, systemImage: "playpause")
                        Text(room.guestControlPolicy == .guestPlayPause ? LocalizedStringResource.watchPartyOptionsHostAndGuests : .watchPartyOptionsHostOnly)
                    }
                    .pickerStyle(.menu)
                }
                if room.phase == .playing, session.capabilities?.stopPlayback == true {
                    Button { Task { await session.stopPlayback() } } label: {
                        Label(.watchPartyOptionsReturnToLobby, systemImage: "arrow.uturn.backward")
                    }
                }
                Divider()
            }
            Button { session.leaveRoom() } label: {
                Label(.watchPartyOptionsLeave, systemImage: "rectangle.portrait.and.arrow.forward")
            }
            if room.selfCanManageRoom {
                Button(role: .destructive) { confirmsEnd = true } label: {
                    Label(.watchPartyEndButton, systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.siloChromeRestingFill))
                .overlay(Circle().stroke(Color.siloChromeRestingBorder, lineWidth: 1))
        }
        .disabled(session.locksControls)
        .accessibilityLabel(.watchPartyOptionsTitle)
        .accessibilityIdentifier("watchParty.options")
    }
    #endif

    // MARK: TV

    #if os(tvOS)
    private func tvLobby(_ room: WatchPartyRoom) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                HStack(spacing: 18) {
                    Text(.watchPartyTitle)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color.siloOnSurface)
                    connectionDot(room)
                }
                Spacer()
                HStack(spacing: 22) {
                    Button { openSheet(.invite) } label: { WatchPartyCodePill(code: room.code) }
                        .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                        .focused($focused, equals: .code)
                    TVCircleActionButton(
                        icon: "ellipsis",
                        title: AppLanguage.string(.watchPartyOptionsButton),
                        accessibilityLabel: AppLanguage.string(.watchPartyOptionsTitle),
                        stabilizesFocusMotion: true
                    ) {
                        showsHostControls = true
                    }
                    .focused($focused, equals: .more)
                    .accessibilityIdentifier("watchParty.options")
                }
            }
            .padding(.top, 56)
            .focusSection()

            if room.phase == .lobby, room.selectionMode == .vote {
                VStack(alignment: .leading, spacing: 20) {
                    heroText(room, titleSize: 60)
                        .padding(.top, 36)
                    WatchPartyBallot(session: session, room: room, onSuggest: { openSheet(.suggest) })
                    statusBanner(room)
                }
            } else {
                // Suggestions take the empty side of the screen so the hero
                // keeps its height and the seats stay put.
                HStack(alignment: .top, spacing: 40) {
                    VStack(alignment: .leading, spacing: 30) {
                        heroText(room, titleSize: WatchPartyMetrics.heroTitle)
                        if let overview = displayedItem?.visibleOverview(with: EpisodeSpoilerPreferences.shared.settings), !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 24))
                                .lineSpacing(6)
                                .foregroundStyle(Color.siloSecondaryText)
                                .lineLimit(3)
                        }
                        statusBanner(room)
                    }
                    .frame(width: 760, alignment: .leading)
                    if hostPickSuggestionsShown(room) {
                        Spacer(minLength: 0)
                        WatchPartyLobbySuggestions(session: session, room: room)
                            .frame(maxWidth: 820, alignment: .leading)
                    }
                }
                .padding(.top, 90)
            }

            Spacer(minLength: 24)

            HStack(alignment: .bottom) {
                WatchPartySeatsRow(members: room.members, phase: room.phase, onInvite: { openSheet(.invite) },
                                   seatSize: room.phase == .lobby && room.selectionMode == .vote ? 80 : WatchPartyMetrics.seat)
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 16) {
                    restartButton(room)
                    HStack(spacing: 18) {
                        secondaryButton(room).focused($focused, equals: .secondary)
                        primaryButton(room).focused($focused, equals: .primary)
                    }
                    .focusSection()
                    hint(room)
                }
            }
            .padding(.bottom, 96)
        }
        .padding(.horizontal, WatchPartyMetrics.pageInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .defaultFocus($focused, .primary, priority: .userInitiated)
        .onPlayPauseCommand {
            // Same predicate as the Start button, so the remote cannot start
            // playback the focused button refuses.
            if case .start = primaryAction, session.canStartPlayback, !session.locksControls, isConnected {
                Task { await session.startPlayback() }
            }
        }
    }

    private func hostPickSuggestionsShown(_ room: WatchPartyRoom) -> Bool {
        room.phase == .lobby && room.selectionMode == .hostPick && !session.votes.rows.isEmpty
    }
    #endif
}

// MARK: - Suggestions (host-pick mode)

/// Guests' suggestions in a host-pick lobby. The host still decides, so the
/// action stages a suggestion as the pick rather than starting it; everyone
/// else sees what has been put forward and can pull their own. (Promote
/// would start playback, so queueing goes through the selection instead.)
struct WatchPartyLobbySuggestions: View {
    let session: WatchPartySession
    let room: WatchPartyRoom

    private var canQueue: Bool {
        room.selfCanManageRoom && !session.locksControls && session.connection == .connected
    }

    /// Without staged selection the server starts whatever the host selects.
    private var queuesSelection: Bool { session.capabilities?.stagedSelection == true }

    private func isQueued(_ suggestion: WatchPartySuggestion) -> Bool {
        suggestion.contentId == room.selectedContentId
    }

    private func queue(_ suggestion: WatchPartySuggestion) {
        Task { await session.select(WatchPartySelection(contentId: suggestion.contentId)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WatchPartyMetrics.caption * 0.6) {
            HStack(alignment: .firstTextBaseline) {
                WatchPartyEyebrow(text: .watchPartyStripTitleCount(session.votes.rows.count))
                Spacer(minLength: 12)
                Text(room.selfCanManageRoom ? LocalizedStringResource.watchPartyStripManager : .watchPartyStripGuest)
                    .font(.system(size: WatchPartyMetrics.caption))
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            #if os(tvOS)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 24) {
                    ForEach(session.votes.rows) { suggestion in
                        WatchPartySuggestionCard(session: session, suggestion: suggestion,
                                                 canQueue: canQueue && !isQueued(suggestion),
                                                 queuesSelection: queuesSelection, onQueue: queue)
                    }
                }
                .padding(.vertical, 14)
            }
            .scrollClipDisabled()
            .focusSection()
            #else
            VStack(spacing: 8) {
                ForEach(session.votes.rows) { suggestion in
                    WatchPartySuggestionRow(session: session, suggestion: suggestion, canQueue: canQueue,
                                            isQueued: isQueued(suggestion), queuesSelection: queuesSelection, onQueue: queue)
                }
            }
            #endif
        }
    }
}

#if !os(tvOS)
private struct WatchPartySuggestionRow: View {
    let session: WatchPartySession
    let suggestion: WatchPartySuggestion
    let canQueue: Bool
    let isQueued: Bool
    let queuesSelection: Bool
    let onQueue: (WatchPartySuggestion) -> Void
    /// The app language, so a switch re-renders the resolved note line.
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            WatchPartyPoster(url: suggestion.posterUrl, width: WatchPartyMetrics.ballotPoster.width, cornerRadius: 6,
                             hidesStill: suggestion.hidesPoster(with: EpisodeSpoilerPreferences.shared.settings))
            VStack(alignment: .leading, spacing: 3) {
                Text(suggestion.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(Color.siloOnSurface)
                Text(suggestion.detailLine)
                    .font(.system(size: 12)).foregroundStyle(Color.siloSecondaryText).lineLimit(1)
            }
            Spacer(minLength: 4)
            if isQueued {
                Text(.watchPartySuggestionUpNext)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.horizontal, 8)
            } else if canQueue {
                Button(queuesSelection ? LocalizedStringResource.watchPartySuggestionQueue : .watchPartySuggestionPlay) { onQueue(suggestion) }
                    .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                    .fixedSize()
                    .accessibilityLabel(suggestion.queueAccessibilityLabel(queuesSelection: queuesSelection))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.siloChromeRestingFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.siloChromeRestingBorder, lineWidth: 1))
        .contextMenu {
            if session.canRemoveSuggestion(suggestion) {
                Button(role: .destructive) { Task { await session.deleteSuggestion(id: suggestion.id) } } label: {
                    Label(.watchPartyBallotRemove, systemImage: "trash")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(suggestion.title)
    }
}
#endif

extension WatchPartySuggestion {
    /// Subtitle and the member's note in quotation marks, joined by a separator.
    fileprivate var detailLine: String {
        [subtitle, note.isEmpty ? nil : AppLanguage.string(.watchPartyBallotNote(note))].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Without staged selection the server starts whatever the host selects.
    fileprivate func queueAccessibilityLabel(queuesSelection: Bool) -> LocalizedStringResource {
        queuesSelection ? .watchPartySuggestionQueueTitle(title) : .watchPartySuggestionPlayTitle(title)
    }
}

#if os(tvOS)
private struct WatchPartySuggestionCard: View {
    let session: WatchPartySession
    let suggestion: WatchPartySuggestion
    let canQueue: Bool
    let queuesSelection: Bool
    let onQueue: (WatchPartySuggestion) -> Void
    @FocusState private var isFocused: Bool
    @State private var isMenuOpen = false
    @Environment(\.locale) private var locale

    private static let poster = CGSize(width: 120, height: 180)

    /// Focus is in the card's long-press menu while that is open.
    private var showsFocus: Bool { isFocused || isMenuOpen }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Hosts press to queue. A guest's own suggestion stays focusable
            // so the context menu can remove it; other guests' cards are
            // display-only.
            Button {
                if canQueue { onQueue(suggestion) }
            } label: {
                WatchPartyPoster(url: suggestion.posterUrl, width: Self.poster.width, cornerRadius: 10,
                             hidesStill: suggestion.hidesPoster(with: EpisodeSpoilerPreferences.shared.settings))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(showsFocus ? Color.siloOnSurface : Color.siloChromeRestingBorder, lineWidth: showsFocus ? 5 : 1)
                        .padding(showsFocus ? -8 : 0))
                    .scaleEffect(showsFocus ? 1.05 : 1)
                    .animation(.easeOut(duration: SiloTheme.fastDuration), value: showsFocus)
            }
            .buttonStyle(.siloFlat)
            .focused($isFocused)
            .disabled(!canQueue && !session.canRemoveSuggestion(suggestion))
            .accessibilityLabel(canQueue ? Text(suggestion.queueAccessibilityLabel(queuesSelection: queuesSelection))
                                : Text(suggestion.title))
            .tvCardMenu(isOpen: $isMenuOpen) {
                session.canRemoveSuggestion(suggestion) ? [session.removeMenuAction(for: suggestion, locale: locale)] : []
            }
            Text(suggestion.title).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: Self.poster.width, alignment: .leading)
        }
    }
}
#endif

// MARK: - Ballot (vote mode)

/// Candidates with the vote count as a badge and voter tallies. The leader is
/// outlined. Suggest is the dashed card at the end.
struct WatchPartyBallot: View {
    let session: WatchPartySession
    let room: WatchPartyRoom
    let onSuggest: () -> Void

    private var leaderID: String? { session.voteWinner?.id }

    var body: some View {
        #if os(tvOS)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 28) {
                ForEach(session.votes.rows) { suggestion in
                    WatchPartyCandidateCard(session: session, room: room, suggestion: suggestion, isLeader: suggestion.id == leaderID)
                }
                Button(action: onSuggest) { WatchPartySuggestCardLabel() }
                    .buttonStyle(.siloFlat)
                    .accessibilityIdentifier("watchParty.suggest")
            }
            .padding(.vertical, 20)
        }
        .scrollClipDisabled()
        .focusSection()
        #else
        VStack(spacing: 8) {
            ForEach(session.votes.rows) { suggestion in
                WatchPartyCandidateRow(session: session, room: room, suggestion: suggestion, isLeader: suggestion.id == leaderID)
            }
            if session.votes.rows.isEmpty {
                Text(.watchPartyBallotEmpty)
                    .font(.system(size: WatchPartyMetrics.caption))
                    .foregroundStyle(Color.siloSecondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: onSuggest) {
                Label(.watchPartyButtonSuggestTitle, systemImage: "plus")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.siloSecondaryText)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                        .foregroundStyle(Color.siloSecondaryText.opacity(0.5)))
            }
            .buttonStyle(.siloFlat)
            .disabled(session.locksControls)
            .accessibilityIdentifier("watchParty.suggest")
        }
        #endif
    }
}

private struct WatchPartyVoteBadge: View {
    let count: Int
    let isLeader: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(count)")
                .font(.system(size: WatchPartyMetrics.code, weight: .bold, design: .monospaced))
            Text(.watchPartyBallotVotesLabel(count: count))
                .font(.system(size: WatchPartyMetrics.eyebrow, weight: .semibold))
                .tracking(1)
                .opacity(0.6)
        }
        .foregroundStyle(isLeader ? Color.black : Color.siloOnSurface)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Capsule().fill(isLeader ? Color.siloOnSurface : Color.black.opacity(0.7)))
        .overlay(Capsule().stroke(isLeader ? Color.clear : Color.siloChromeRestingBorder, lineWidth: 1))
        .accessibilityLabel(.watchPartyBallotVoteCount(count))
    }
}

#if !os(tvOS)
private struct WatchPartyCandidateRow: View {
    let session: WatchPartySession
    let room: WatchPartyRoom
    let suggestion: WatchPartySuggestion
    let isLeader: Bool
    /// The app language, so a switch re-renders the resolved note line.
    @Environment(\.locale) private var locale

    private var personalVote: Bool? { session.votes.personal[suggestion.id] }

    var body: some View {
        HStack(spacing: 12) {
            WatchPartyPoster(url: suggestion.posterUrl, width: WatchPartyMetrics.ballotPoster.width, cornerRadius: 6,
                             hidesStill: suggestion.hidesPoster(with: EpisodeSpoilerPreferences.shared.settings))
            VStack(alignment: .leading, spacing: 3) {
                Text(suggestion.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(Color.siloOnSurface)
                Text(suggestion.detailLine)
                    .font(.system(size: 12)).foregroundStyle(Color.siloSecondaryText).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(spacing: 2) {
                Text("\(suggestion.voteCount)")
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.siloOnSurface)
                Text(.watchPartyBallotVotesLabel(count: suggestion.voteCount))
                    .font(.system(size: 10, weight: .semibold)).tracking(1)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            .frame(minWidth: 48)
            Button {
                Task { await session.setVote(suggestionId: suggestion.id, voted: personalVote == false) }
            } label: {
                Image(systemName: personalVote == nil ? "clock" : personalVote == true ? "checkmark" : "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(personalVote == true ? Color.black : Color.siloSecondaryText)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(personalVote == true ? Color.siloOnSurface : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(personalVote == true ? Color.clear : Color.siloOutline, lineWidth: 1))
            }
            .buttonStyle(.siloFlat)
            .disabled(personalVote == nil || session.locksControls || session.connection != .connected)
            .accessibilityLabel(personalVote == nil ? LocalizedStringResource.watchPartyBallotLoadingVote
                                : personalVote == true ? .watchPartyBallotRemoveVote(suggestion.title) : .watchPartyBallotVote(suggestion.title))
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(isLeader ? Color.siloChromeSelectedFill : Color.siloChromeRestingFill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(isLeader ? Color.siloOnSurface.opacity(0.35) : Color.siloChromeRestingBorder, lineWidth: 1))
        .contextMenu {
            if room.selfCanManageRoom, room.selectionMode == .hostPick || session.capabilities?.voteHostOverride == true {
                Button { Task { await session.promoteSuggestion(id: suggestion.id) } } label: {
                    Label(.watchPartyBallotStartThis, systemImage: "play.fill")
                }
            }
            if session.canRemoveSuggestion(suggestion) {
                Button(role: .destructive) { Task { await session.deleteSuggestion(id: suggestion.id) } } label: {
                    Label(.watchPartyBallotRemove, systemImage: "trash")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isLeader ? LocalizedStringResource.watchPartyBallotCandidateLeading(suggestion.title, suggestion.voteCount)
                            : .watchPartyBallotCandidate(suggestion.title, suggestion.voteCount))
    }
}
#endif

#if os(tvOS)
private extension WatchPartySession {
    func removeMenuAction(for suggestion: WatchPartySuggestion, locale: Locale) -> TVCardMenuAction {
        TVCardMenuAction(
            title: AppLanguage.string(.watchPartyBallotRemove, locale: locale),
            systemImage: "trash", isDestructive: true
        ) {
            Task { await self.deleteSuggestion(id: suggestion.id) }
        }
    }
}

private struct WatchPartyCandidateCard: View {
    let session: WatchPartySession
    let room: WatchPartyRoom
    let suggestion: WatchPartySuggestion
    let isLeader: Bool
    @FocusState private var isFocused: Bool
    @State private var isMenuOpen = false
    /// The app language, so a switch re-renders the resolved note line.
    @Environment(\.locale) private var locale

    private var personalVote: Bool? { session.votes.personal[suggestion.id] }

    /// Focus is in the card's long-press menu while that is open.
    private var showsFocus: Bool { isFocused || isMenuOpen }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Button {
                Task { await session.setVote(suggestionId: suggestion.id, voted: personalVote == false) }
            } label: {
                ZStack(alignment: .topLeading) {
                    WatchPartyPoster(url: suggestion.posterUrl, width: WatchPartyMetrics.ballotPoster.width, cornerRadius: 12,
                             hidesStill: suggestion.hidesPoster(with: EpisodeSpoilerPreferences.shared.settings))
                    WatchPartyVoteBadge(count: suggestion.voteCount, isLeader: isLeader)
                        .padding(16)
                    if personalVote == true {
                        Circle().fill(Color.siloOnSurface)
                            .overlay { Image(systemName: "checkmark").font(.system(size: 22, weight: .heavy)).foregroundStyle(.black) }
                            .frame(width: 44, height: 44)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .topTrailing)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(showsFocus ? Color.siloOnSurface : (isLeader ? Color.siloOnSurface.opacity(0.35) : Color.siloChromeRestingBorder),
                            lineWidth: showsFocus ? 6 : 1)
                    .padding(showsFocus ? -10 : 0))
                .scaleEffect(showsFocus ? 1.05 : 1)
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: showsFocus)
            }
            .buttonStyle(.siloFlat)
            .focused($isFocused)
            .disabled(personalVote == nil || session.locksControls || session.connection != .connected)
            .accessibilityLabel(personalVote == nil ? LocalizedStringResource.watchPartyBallotLoadingVote
                                : personalVote == true ? .watchPartyBallotRemoveVote(suggestion.title) : .watchPartyBallotVote(suggestion.title))
            .tvCardMenu(isOpen: $isMenuOpen) {
                var actions: [TVCardMenuAction] = []
                if room.selfCanManageRoom, session.capabilities?.voteHostOverride == true || room.selectionMode == .hostPick {
                    actions.append(TVCardMenuAction(
                        title: AppLanguage.string(.watchPartyBallotStartThis, locale: locale), systemImage: "play.fill"
                    ) {
                        Task { await session.promoteSuggestion(id: suggestion.id) }
                    })
                }
                if session.canRemoveSuggestion(suggestion) {
                    actions.append(session.removeMenuAction(for: suggestion, locale: locale))
                }
                return actions
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(suggestion.title).font(.system(size: 26, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(Color.siloOnSurface)
                Text(suggestion.note.isEmpty ? (suggestion.subtitle.isEmpty ? " " : suggestion.subtitle)
                     : AppLanguage.string(.watchPartyBallotNote(suggestion.note)))
                    .font(.system(size: 20)).foregroundStyle(Color.siloSecondaryText).lineLimit(1)
            }
            .frame(width: WatchPartyMetrics.ballotPoster.width, alignment: .leading)
        }
    }
}

private struct WatchPartySuggestCardLabel: View {
    @Environment(\.isFocused) private var isFocused
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isFocused ? Color.siloChromeSelectedFill : Color.clear)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: isFocused ? 4 : 2, dash: isFocused ? [] : [10, 8]))
                    .foregroundStyle(isFocused ? Color.siloOnSurface : Color.siloSecondaryText.opacity(0.5)))
                .overlay { Image(systemName: "plus").font(.system(size: 72, weight: .ultraLight)).foregroundStyle(isFocused ? Color.siloOnSurface : Color.siloSecondaryText) }
                .frame(width: WatchPartyMetrics.ballotPoster.width, height: WatchPartyMetrics.ballotPoster.height)
                .scaleEffect(isFocused ? 1.05 : 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(.watchPartyButtonSuggestTitle).font(.system(size: 26, weight: .semibold)).foregroundStyle(Color.siloSecondaryText)
                Text(.watchPartyBallotAddCaption).font(.system(size: 20)).foregroundStyle(Color.siloSecondaryText.opacity(0.7))
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        .focusEffectDisabled()
    }
}

/// Host settings live behind the "···" pill so they never share a row with Start.
private struct WatchPartyHostControlsOverlay: View {
    let session: WatchPartySession
    let room: WatchPartyRoom
    let onEnd: () -> Void
    let dismiss: () -> Void
    @FocusState private var focused: Row?
    private enum Row: Hashable { case mode, policy, advance, stop, end, leave, close }

    var body: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea().onTapGesture(perform: dismiss)
            VStack(alignment: .leading, spacing: 18) {
                Text(.watchPartyOptionsTitle).font(.system(size: 38, weight: .semibold)).foregroundStyle(Color.siloOnSurface)
                if room.selfCanManageRoom {
                    if room.phase == .lobby, session.capabilities?.selectionModeSwitch == true {
                        row(.watchPartyOptionsWhoChooses,
                            value: room.selectionMode == .vote ? .watchPartyOptionsEveryoneVotes : .watchPartyOptionsHostChooses, id: .mode) {
                            Task { await session.setMode(room.selectionMode == .vote ? .hostPick : .vote) }
                        }
                    }
                    row(.watchPartyOptionsPlaybackControls, value: room.controlLabel, id: .policy) {
                        let policy = WatchPartyLobbyPolicy.toggledGuestPolicy(for: room)
                        if session.hasUpgrades {
                            session.allowGuestControls(policy == .guestPlayPause)
                        } else {
                            Task { await session.setPolicy(policy) }
                        }
                    }
                    if session.hasUpgrades, room.selectionMode == .hostPick {
                        row(.watchPartyNextAfter, value: room.autoAdvance ? .watchPartyNextAuto : .watchPartyNextWait, id: .advance) {
                            session.setAutoAdvance(!room.autoAdvance)
                        }
                    }
                    if room.phase == .playing, session.capabilities?.stopPlayback == true {
                        row(.watchPartyOptionsReturnToLobby, value: nil, id: .stop) { Task { await session.stopPlayback() }; dismiss() }
                    }
                    row(.watchPartyOptionsEnd, value: nil, id: .end, destructive: true) { dismiss(); onEnd() }
                }
                row(.watchPartyOptionsLeave, value: nil, id: .leave, destructive: true) { dismiss(); session.leaveRoom() }
                row(.watchPartyOptionsClose, value: nil, id: .close, action: dismiss)
            }
            .padding(48)
            .frame(width: 900)
            .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.siloSurfaceElevated))
            .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1))
            .focusSection()
            .defaultFocus($focused, .close, priority: .userInitiated)
        }
        // Menu must close the overlay, not pop the route beneath it. Exit
        // commands climb the focused responder chain, so the overlay claims
        // focus the moment it appears and handles Menu itself. Rows stay
        // enabled while a change is in flight: disabling the focused row
        // would push focus out of the overlay. The session ignores a second
        // mutation until the first one returns.
        .onExitCommand(perform: dismiss)
        .onAppear { focused = .close }
    }

    private func row(_ title: LocalizedStringResource, value: LocalizedStringResource?, id: Row, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 26, weight: .medium))
                Spacer()
                if let value { Text(value).font(.system(size: 24)).opacity(0.7) }
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle(isDestructive: destructive))
        .focused($focused, equals: id)
    }
}
#endif
