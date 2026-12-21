#if os(iOS)
import SwiftUI

/// Mount this at the app root and on the detail sheet. A payload selects one
/// owner, so exiting playback cannot take the underlying detail with it.
struct PlayerPresentationModifier: ViewModifier {
    @Bindable var router: AppRouter
    var detailPresentationID: UUID? = nil

    func body(content: Content) -> some View {
        let payload = router.playerPresentation(forDetailID: detailPresentationID)
        content.fullScreenCover(item: Binding(
            get: { router.playerPresentation(forDetailID: detailPresentationID).map(AppRouter.PlayerCover.init) },
            set: { replacement in
                guard replacement == nil, let id = payload?.id else { return }
                router.dismissPlayerPresentation(id: id)
            }
        ), onDismiss: {
            // The window may have changed shape under the player.
            router.refitItemDetail()
        }) { cover in
            let presentation = cover.presentation
            PlayerView(
                contentId: presentation.contentId,
                libraryId: presentation.libraryId,
                preferredFileId: presentation.fileId,
                pinsVersion: presentation.pinsVersion,
                preferredAudioTrackIndex: presentation.audioTrackIndex,
                preferredSubtitleTrackIndex: presentation.subtitleTrackIndex,
                startFromBeginning: presentation.startFromBeginning,
                resumePositionOverride: presentation.resumePosition,
                prefersLastUsedVersion: presentation.prefersLastUsedVersion,
                offlineDownloadId: presentation.offlineDownloadId,
                posterURLHint: presentation.posterURL,
                backdropURLHint: presentation.backdropURL,
                watchPartyContext: presentation.watchPartyContext,
                remoteStart: presentation.remoteStart,
                shuffle: presentation.shuffle,
                onDismissRequested: { router.dismissPlayerPresentation(id: presentation.id) }
            )
            .onAppear {
                PlayerPresentationRestoration.presenter = router
                PlayerPresentationRestoration.recordPresentation(presentation)
            }
            .id(presentation.id)
            // Playback exits through its X button, never a downward gesture.
            // This affects only the player cover, not the underlying detail.
            .interactiveDismissDisabled()
        }
    }
}
#endif
