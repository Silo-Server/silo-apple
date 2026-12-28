import SwiftUI

extension AppRouter {
    /// iPhone and iPad present catalog details as a native bottom sheet instead
    /// of pushing them into the tab or split-view navigation stack. A fresh UUID
    /// makes reopening the same title after dismissal a new presentation while
    /// keeping the content id itself available to the sheet root.
    struct ItemDetailPresentation: Identifiable, Equatable {
        let id = UUID()
        var contentId: String
        let libraryId: Int?
        var resumeContext: SeriesDetailContext?
        /// The audiobook a book's page opens on.
        var editionId: String?
        /// The card artwork this detail grows out of and shrinks back into
        /// (see `detailZoomSource`). Nil zooms from the centre of the screen.
        var zoomSourceID: UUID?
        /// Set when the card opens on a request detail (a TMDB title) rather
        /// than a catalog item; `contentId` is then only a page identity.
        let request: RequestRoot?
        /// Set when the card opens on a row's full page (Explore all) rather
        /// than a catalog item; `contentId` is then only a page identity.
        let section: SectionCatalogTarget?
        /// Set when the card opens on a movie box set; `contentId` is then
        /// only a page identity.
        let boxSet: BoxSetRoot?
        /// On iPad, presented as a sheet as large as the window instead of
        /// as a page sheet. An iPhone covers the window either way.
        /// Set when the detail opens and refit when the window changes shape
        /// (see `refitItemDetail`), once nothing covers the detail.
        var fillsWindow = false

        struct RequestRoot: Equatable {
            let mediaType: RequestMediaType
            let tmdbId: Int
        }

        struct BoxSetRoot: Equatable {
            let id: String
            let libraryId: Int
        }

        init(
            contentId: String,
            libraryId: Int? = nil,
            resumeContext: SeriesDetailContext? = nil,
            editionId: String? = nil,
            zoomSourceID: UUID? = nil
        ) {
            self.contentId = contentId
            self.libraryId = libraryId
            self.resumeContext = resumeContext
            self.editionId = editionId
            self.zoomSourceID = zoomSourceID
            self.request = nil
            self.section = nil
            self.boxSet = nil
        }

        init(request: RequestRoot) {
            self.contentId = "request:\(request.mediaType.rawValue):\(request.tmdbId)"
            self.libraryId = nil
            self.resumeContext = nil
            self.request = request
            self.section = nil
            self.boxSet = nil
        }

        init(section: SectionCatalogTarget) {
            self.contentId = "section:\(section.scope):\(section.sectionId)"
            self.libraryId = nil
            self.resumeContext = nil
            self.request = nil
            self.section = section
            self.boxSet = nil
        }

        init(boxSet: BoxSetRoot) {
            self.contentId = "box_set:\(boxSet.libraryId):\(boxSet.id)"
            self.libraryId = boxSet.libraryId
            self.resumeContext = nil
            self.request = nil
            self.section = nil
            self.boxSet = boxSet
        }
    }

    /// Payload for the full-screen player cover (iOS, iPadOS, tvOS).
    struct PlayerPresentation: Identifiable, Equatable {
        var libraryId: Int? = nil
        let id = UUID()
        /// The full-screen cover this player shows in. A new cover identity
        /// dismisses the cover and presents another, so a presentation that
        /// replaces a player in place keeps the outgoing one's.
        var coverID = UUID()
        let contentId: String
        let fileId: Int?
        /// The viewer picked `fileId` in a version picker.
        var pinsVersion = false
        let audioTrackIndex: Int?
        let subtitleTrackIndex: Int?
        let startFromBeginning: Bool
        let resumePosition: Double?
        /// Continue Watching asks playback to prefer the exact last-used
        /// source version over the profile's general automatic quality rule.
        let prefersLastUsedVersion: Bool
        /// Optional detail destination to install behind the full-screen
        /// player once playback has actually started.
        let returnToContentId: String?
        /// Set for offline playback of a completed download.
        var offlineDownloadId: String? = nil
        /// The iOS detail sheet that owns this cover. Nil means the app root.
        /// Keep ownership stable while the player is presented, rather than
        /// attaching competing covers to the root and the sheet.
        var detailPresentationID: UUID? = nil
        var watchPartyContext: WatchPartyPlaybackContext? = nil
        var remoteStart: SiloRemoteStart? = nil
        /// The shuffle this playback starts; its `current` is `contentId`.
        var shuffle: APIv2Shuffle? = nil
        /// Hints supplied by the originating screen (e.g. the detail page,
        /// which has just loaded the catalog item) so the player's now-
        /// playing widget can publish artwork without re-fetching the
        /// catalog item solely for poster URLs. Either may be nil.
        let posterURL: String?
        let backdropURL: String?
    }

    /// A presentation as the item of its full-screen cover, keyed on the
    /// cover rather than on the player inside it.
    struct PlayerCover: Identifiable {
        let presentation: PlayerPresentation
        var id: UUID { presentation.coverID }
    }
}
