import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#endif

#if os(iOS)
/// Routes every iOS streaming play through an engaged TV, and asks the
/// prompts a play can raise while no detail is open over the root view. An
/// open detail asks them itself (`ItemDetailRemotePlaybackPresentation`).
struct RemotePlaybackRoutingModifier: ViewModifier {
    let router: AppRouter
    let siloControl: SiloControlClient
    let audioStore: AudioPlaybackStore

    func body(content: Content) -> some View {
        content
            .onAppear {
                // One routing decision for every streaming play on iOS: an
                // engaged TV (including one mid-reconnect) takes the request;
                // otherwise the local player opens as before.
                router.remotePlaybackInterceptor = { [siloControl] request, replaceConsent in
                    await siloControl.launchOnEngagedTV(request, replaceConsent: replaceConsent)
                }
                router.remoteChannels = AppRouter.RemoteChannels(
                    isEngaged: { [siloControl] in siloControl.remotePlaybackEngaged && siloControl.takesChannels != false },
                    pick: { [siloControl] in siloControl.pickForEngagedTV() },
                    isSupported: { [siloControl] in await siloControl.channelSupport(for: $0) },
                    isOnChannel: { [siloControl] in siloControl.state?.channel != nil },
                    play: { [siloControl] channel, consent, pick in
                        await siloControl.launchOnEngagedTV(.channel(channel), replaceConsent: consent, pick: pick)
                    }
                )
                siloControl.playsSomethingHere = { [weak router, weak audioStore] in
                    router?.presentedPlayer != nil || audioStore?.player.isPlaying == true
                }
                router.reportEngagedTVLeft = { [siloControl] in siloControl.reportEngagedTVLeft() }
                router.isRemotePlaybackEngaged = { [siloControl] in siloControl.remotePlaybackEngaged }
                router.remotePlaybackCurrentTitle = { [siloControl] in
                    guard siloControl.remotePlaybackEngaged,
                          let state = siloControl.state, !state.isIdle else { return nil }
                    return (
                        // A channel by its name: its program can be the title
                        // the viewer just picked.
                        title: state.channel == nil ? state.title : state.subtitle ?? state.title,
                        // What the TV names when it asks for consent.
                        contentId: state.channel?.id ?? state.contentId,
                        targetName: siloControl.engagedTargetName
                            ?? AppLanguage.string(.shellRemotePlaybackFallbackTarget)
                    )
                }
            }
            .modifier(RemotePlaybackPrompts(
                router: router,
                siloControl: siloControl,
                isActive: router.presentedItemDetail == nil
            ))
    }
}

/// Asks before a play would replace the engaged TV's title or bypass the TV
/// for a download.
///
/// A view can only present over what is on screen, so the root view and an
/// open detail each carry these, and `isActive` picks the one on top. Asked
/// from underneath, a dialog never appears and its request is dropped.
private struct RemotePlaybackPrompts: ViewModifier {
    let router: AppRouter
    let siloControl: SiloControlClient
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                Text(.remoteReplaceTitle),
                isPresented: Binding(
                    get: { isActive && router.pendingReplaceRemotePlayback != nil },
                    // A prompt that closes because a detail opened over it
                    // stays pending for the detail to ask.
                    set: { if !$0, isActive { router.pendingReplaceRemotePlayback = nil } }
                ),
                titleVisibility: .visible,
                presenting: router.pendingReplaceRemotePlayback
            ) { choice in
                Button(.shellRemotePlaybackPlayOn(choice.targetName)) { router.confirmReplaceRemotePlayback() }
                Button(.commonCancel, role: .cancel) { router.pendingReplaceRemotePlayback = nil }
            } message: { choice in
                Text(.shellRemotePlaybackReplaceMessage(choice.targetName, choice.currentTitle))
            }
            .confirmationDialog(
                Text(.shellRemotePlaybackTvConnected),
                isPresented: Binding(
                    get: { isActive && router.pendingOfflinePlayChoice != nil },
                    set: { if !$0, isActive { router.pendingOfflinePlayChoice = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(siloControl.engagedTargetName
                    .map { LocalizedStringResource.shellRemotePlaybackPlayOn($0) } ?? .shellRemotePlaybackPlayOnTv) {
                    router.sendPendingOfflinePlayToTV()
                }
                Button(.shellRemotePlaybackPlayOnThisDevice(UIDevice.current.model)) {
                    router.confirmOfflinePlayHere()
                }
                Button(.commonCancel, role: .cancel) { router.pendingOfflinePlayChoice = nil }
            } message: {
                Text(.shellRemotePlaybackDownloadsPlayHere)
            }
    }
}

/// The TV remote and the remote-playback prompts over an open detail. Play
/// on a detail page sends the title to the engaged TV, and the remote that
/// reports it has to open over that page; presented from the root view it
/// would wait, unseen, until the detail closed.
struct ItemDetailRemotePlaybackPresentation: ViewModifier {
    let router: AppRouter

    @Environment(SiloControlClient.self) private var siloControl
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var statusColumn: StatusColumnLayout?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
                StatusColumnLayout(safeArea: proxy.safeAreaInsets)
            } action: { statusColumn = $0 }
            .modifier(RemotePlaybackPrompts(router: router, siloControl: siloControl, isActive: true))
            .modifier(WatchPartyDeparturePrompt(router: router, overDetail: true))
            .siloRemoteControl(
                isPresented: Binding(
                    get: { siloControl.isShowingRemoteControl },
                    set: { if !$0 { siloControl.hideRemoteControl() } }
                ),
                coversWindow: SiloControlRemotePresentation.coversWindow(
                    isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
                    presentsDetailFullWindow: router.presentsItemDetailFullWindow,
                    hasStatusColumn: statusColumn != nil,
                    horizontalSizeClass: horizontalSizeClass,
                    verticalSizeClass: verticalSizeClass
                ),
                controller: siloControl,
                onDismiss: { router.refitItemDetail() }
            )
    }
}
#endif

#if DEBUG
struct DebugPlayerPresentationModifier: ViewModifier {
    let contentId: String?
    @Binding var isPresented: Bool
    let router: AppRouter
    let overlayPrefs: OverlayPrefsStore

    func body(content: Content) -> some View {
        #if os(macOS)
        content.sheet(isPresented: $isPresented) {
            player
        }
        #else
        content.fullScreenCover(isPresented: $isPresented) {
            player
        }
        #endif
    }

    @ViewBuilder
    private var player: some View {
        if let contentId {
            PlayerView(contentId: contentId)
                .environment(router)
                .environmentObject(overlayPrefs)
        }
    }
}

enum DebugAutoPlayError: LocalizedError {
    case noPlayableEpisode(seriesTitle: String)
    case noSearchResults(query: String)

    var errorDescription: String? {
        switch self {
        case .noPlayableEpisode(let seriesTitle):
            return "No playable episode found for \(seriesTitle)"
        case .noSearchResults(let query):
            return "No search results found for \(query)"
        }
    }
}
#endif
