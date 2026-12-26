import SwiftUI

/// Keep party playback in the app's existing player presentation. The same
/// cover survives lobby navigation and replaces its player on selection changes.
struct WatchPartyPresentationModifier: ViewModifier {
    let router: AppRouter
    private let session = WatchPartySession.shared

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .disabled(router.presentedPlayer?.watchPartyContext != nil)
            .overlay {
                if let context = router.presentedPlayer?.watchPartyContext {
                    PlayerView(contentId: context.contentId, libraryId: context.libraryId,
                               watchPartyContext: context, onCloseParty: {
                        guard router.presentedPlayer?.watchPartyContext == context else { return }
                        if session.playbackContext == context { session.leaveRoom() }
                        router.presentWatchParty(nil)
                    })
                        .id(context.selectionRevision)
                        .environment(router)
                }
            }
            #endif
            .modifier(WatchPartyDeparturePrompt(router: router, overDetail: false))
            .onChange(of: session.playbackContext, initial: true) { _, context in
                router.pendingSoloPlayback = nil
                router.presentWatchParty(context)
            }
            .onChange(of: session.isEngaged, initial: true) { _, engaged in
                router.pendingSoloPlayback = nil
                #if os(iOS) || os(tvOS)
                // A room can open in the lobby while a channel is docked.
                if engaged { LiveTVStore.shared.stream.stop() }
                #endif
            }
    }
}

/// An iPhone detail card owns its own alerts. Each presenter asks only
/// when it is the top presentation for this request.
struct WatchPartyDeparturePrompt: ViewModifier {
    let router: AppRouter
    let overDetail: Bool

    private var isOwner: Bool {
        #if os(iOS)
        (router.presentedItemDetail != nil) == overDetail
        #else
        true
        #endif
    }

    func body(content: Content) -> some View {
        content.alert(Text(.watchPartySoloGuardTitle), isPresented: Binding(
            get: { isOwner && router.pendingSoloPlayback != nil },
            set: { if !$0, isOwner { router.pendingSoloPlayback = nil } }
        ), presenting: router.pendingSoloPlayback) { choice in
            Button(.watchPartySoloGuardConfirm, role: .destructive) { router.leavePartyAndPlay(choice) }
            Button(.commonCancel, role: .cancel) { router.pendingSoloPlayback = nil }
        } message: { _ in
            Text(WatchPartySession.shared.room?.selfRole == .host
                ? LocalizedStringResource.watchPartyLeaveHostBody : .watchPartySoloGuardGuestBody)
        }
    }
}
