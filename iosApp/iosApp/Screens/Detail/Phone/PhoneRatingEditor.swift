#if !os(tvOS)
import SwiftUI

/// What the title page's rating control is showing and what each action
/// saves. The closed chip opens a row with a draft; nothing is written while
/// the row is open, so one visit to the row costs at most one write. Done,
/// a tap outside, starting playback and leaving the page all commit the
/// draft the same way; Escape discards it.
struct PhoneRatingEditor: Equatable {
    /// A write the page should send.
    enum Write: Equatable {
        case set(Int)
        case remove
    }

    /// A removal Undo can still restore. `id` tells one removal's toast from
    /// the next, so an old toast's timer cannot hide a newer one.
    struct Removal: Equatable {
        let id: Int
        let previous: RatingScore
    }

    private(set) var isOpen = false
    /// The rating the open row shows.
    private(set) var draft: RatingScore = .none
    /// The saved rating when the row opened.
    private(set) var original: RatingScore = .none
    /// The latest removal; nil when there is nothing to undo.
    private(set) var removal: Removal?
    /// What the closed chip shows after a write until the page's saved
    /// rating reflects it, so closing the row never flashes the old value.
    private(set) var unsavedShown: RatingScore?
    private var removalCount = 0

    /// The rating the closed chip shows.
    func shown(saved: RatingScore) -> RatingScore {
        unsavedShown ?? saved
    }

    /// The page's saved rating moved: a write landed or a failed one was
    /// put back. The chip follows it from now on.
    mutating func savedRatingChanged() {
        unsavedShown = nil
    }

    /// Opens the row on `saved`. Opening dismisses the removal toast.
    mutating func open(saved: RatingScore) {
        isOpen = true
        draft = saved
        original = saved
        removal = nil
    }

    /// Returns whether the draft changed.
    @discardableResult
    mutating func setDraft(_ score: RatingScore) -> Bool {
        guard isOpen, score != draft else { return false }
        draft = score
        return true
    }

    /// Closes the row and saves the draft: a new rating sets it, no stars
    /// over a saved rating removes it, and an unchanged draft sends nothing.
    mutating func commit() -> Write? {
        guard isOpen else { return nil }
        isOpen = false
        guard draft != original else { return nil }
        guard draft.isRated else { return recordRemoval() }
        unsavedShown = draft
        return .set(draft.value)
    }

    /// Closes the row and removes the saved rating. With none saved there is
    /// nothing to remove, and the draft is dropped.
    mutating func clear() -> Write? {
        guard isOpen else { return nil }
        isOpen = false
        guard original.isRated else { return nil }
        return recordRemoval()
    }

    /// Closes the row and drops the draft.
    mutating func cancel() {
        isOpen = false
    }

    /// Restores the rating the last removal took away.
    mutating func undo() -> Write? {
        guard let removal, !isOpen else { return nil }
        self.removal = nil
        unsavedShown = removal.previous
        return .set(removal.previous.value)
    }

    /// Hides removal `id`'s toast when its time is up. A newer removal stays.
    mutating func dismissRemoval(id: Int) {
        if removal?.id == id { removal = nil }
    }

    private mutating func recordRemoval() -> Write {
        removalCount += 1
        removal = Removal(id: removalCount, previous: original)
        unsavedShown = RatingScore.none
        return .remove
    }
}

/// The page's rating control state, shared by the hero's rating line, the
/// removal toast and the page-level commit triggers (an outside tap,
/// playback, the page leaving). `send` writes a rating; nil removes it.
@Observable
@MainActor
final class PhoneRatingController {
    private(set) var editor = PhoneRatingEditor()
    /// Counts saved changes and removals, so the views can play one haptic
    /// for each.
    private(set) var savedCount = 0
    private(set) var removedCount = 0
    /// The open row's frame in `PhoneRatingController.pageSpace`; a page tap
    /// inside it is the row's own and commits nothing.
    @ObservationIgnored var openRowFrame: CGRect = .null
    /// Global frame of `PhoneRatingToolbarButton` in iPhone Duo's trailing
    /// vertical bar, used to anchor the floating Liquid Glass rating pill.
    @ObservationIgnored var toolbarAnchorGlobalFrame: CGRect = .null
    /// Global frame of the 5-star cells inside the floating toolbar rating pill,
    /// used to map finger X directly to half-star ratings during press-and-slide.
    @ObservationIgnored var toolbarTrackGlobalFrame: CGRect = .null
    /// True while the floating Liquid Glass rating pill is shown beside the
    /// Duo vertical toolbar (either pinned by tap or actively scrubbed).
    private(set) var isToolbarOverlayOpen = false
    /// True while a continuous touch-and-slide gesture from the toolbar star is
    /// actively tracking the viewer's finger.
    private(set) var isToolbarDragging = false
    /// True once the active drag has entered the star pill so lifting the finger
    /// commits immediately instead of leaving the pill pinned open.
    private(set) var hasToolbarDragScrubbed = false
    /// Bumped when a drag first pops the floating rating pill open, driving a
    /// light tactile confirmation.
    private(set) var toolbarDragOpenedCount = 0
    /// Monotonic timestamp of the most recent completed drag, preventing a
    /// simultaneous native `Button` tap-up from toggling the overlay right after
    /// a press-and-slide commits.
    @ObservationIgnored private var lastToolbarDragEndedUptime: TimeInterval = 0
    @ObservationIgnored var send: (Int?) -> Void = { _ in }

    /// The named coordinate space the page and the open row share.
    static let pageSpace = "phone-rating-page"

    func open(saved: RatingScore) {
        // Unknown until the row lays out; page taps wait for it.
        openRowFrame = .null
        editor.open(saved: saved)
    }

    func toggleToolbarOverlay(saved: RatingScore) {
        guard !isToolbarDragging,
              ProcessInfo.processInfo.systemUptime - lastToolbarDragEndedUptime > 0.25 else {
            return
        }
        if isToolbarOverlayOpen {
            commit()
        } else {
            open(saved: saved)
            toolbarTrackGlobalFrame = .null
            isToolbarOverlayOpen = true
            isToolbarDragging = false
            hasToolbarDragScrubbed = false
        }
    }

    func beginToolbarDrag(saved: RatingScore) {
        if !isToolbarOverlayOpen {
            open(saved: saved)
            toolbarTrackGlobalFrame = .null
        }
        isToolbarOverlayOpen = true
        isToolbarDragging = true
        hasToolbarDragScrubbed = false
        toolbarDragOpenedCount += 1
    }

    /// Maps a global window X coordinate from a continuous press-and-slide
    /// starting on the Duo toolbar star onto the floating 5-star track.
    /// `anchorOnPhysicalRight` tells which physical side of the window holds
    /// the vertical rail (independent of `isRightToLeft` when the rail stays
    /// on the physical right or mirrors to the physical left).
    func updateToolbarDrag(
        globalX: CGFloat,
        isRightToLeft: Bool,
        anchorOnPhysicalRight: Bool? = nil
    ) {
        guard isToolbarOverlayOpen, isToolbarDragging else { return }

        let anchor = toolbarAnchorGlobalFrame
        let isAnchorOnPhysicalRight = anchorOnPhysicalRight ?? !isRightToLeft
        let expectedTrackWidth = PhoneRatingRowFit.fullCell * CGFloat(RatingScore.starCount)
        let trackFrame: CGRect
        // Use the measured track once it finishes scaling in; during the first
        // spring frames its scaled width is narrower, so fall back to the exact
        // resting geometry (48pt glass pill half-width 24 + 8pt gap + 14pt bar
        // padding = 46pt from star center to the rail-side edge of the track).
        if !toolbarTrackGlobalFrame.isNull, toolbarTrackGlobalFrame.width >= expectedTrackWidth - 2 {
            trackFrame = toolbarTrackGlobalFrame
        } else if !anchor.isNull {
            let centerToTrackEdge: CGFloat = 46
            let minX = isAnchorOnPhysicalRight
                ? anchor.midX - centerToTrackEdge - expectedTrackWidth
                : anchor.midX + centerToTrackEdge
            trackFrame = CGRect(x: minX, y: anchor.minY, width: expectedTrackWidth, height: anchor.height)
        } else {
            return
        }

        // Wait until the thumb actually crosses the rail-side edge of the 5-star
        // track before overwriting the draft, so a hold or stopping in the gap
        // between the rail and the floating capsule never saves 5 stars.
        if !hasToolbarDragScrubbed {
            let enteredTrack = isAnchorOnPhysicalRight
                ? globalX <= trackFrame.maxX
                : globalX >= trackFrame.minX
            guard enteredTrack else { return }
            hasToolbarDragScrubbed = true
        }

        let cellWidth = trackFrame.width / CGFloat(RatingScore.starCount)
        let leadingOffset = RatingScore.leadingOffset(
            x: globalX - trackFrame.minX,
            width: trackFrame.width,
            isRightToLeft: isRightToLeft
        )
        setDraft(RatingScore.fromTrack(x: leadingOffset, cellWidth: cellWidth))
    }

    func endToolbarDrag() {
        guard isToolbarDragging else { return }
        lastToolbarDragEndedUptime = ProcessInfo.processInfo.systemUptime
        isToolbarDragging = false
        if hasToolbarDragScrubbed {
            hasToolbarDragScrubbed = false
            commit()
        }
    }

    func cancelToolbarDrag() {
        lastToolbarDragEndedUptime = ProcessInfo.processInfo.systemUptime
        isToolbarDragging = false
        hasToolbarDragScrubbed = false
        cancel()
    }

    func savedRatingChanged() {
        editor.savedRatingChanged()
    }

    func setDraft(_ score: RatingScore) {
        editor.setDraft(score)
    }

    func commit() {
        clearToolbarOverlayState()
        perform(editor.commit())
    }

    func clear() {
        clearToolbarOverlayState()
        perform(editor.clear())
    }

    func cancel() {
        clearToolbarOverlayState()
        editor.cancel()
    }

    private func clearToolbarOverlayState() {
        isToolbarOverlayOpen = false
        isToolbarDragging = false
        hasToolbarDragScrubbed = false
        toolbarTrackGlobalFrame = .null
    }

    func undo() {
        perform(editor.undo())
    }

    func dismissRemoval(id: Int) {
        editor.dismissRemoval(id: id)
    }

    /// A tap anywhere on the page. Outside the open row it commits, as Done.
    func pageTapped(at location: CGPoint) {
        // The tap that opened the row arrives before the row has a frame.
        guard editor.isOpen, !isToolbarDragging, !openRowFrame.isNull, !openRowFrame.contains(location) else { return }
        commit()
    }

    private func perform(_ write: PhoneRatingEditor.Write?) {
        switch write {
        case .set(let score):
            savedCount += 1
            send(score)
        case .remove:
            removedCount += 1
            send(nil)
        case nil:
            break
        }
    }
}
#endif
