#if !os(tvOS)
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import Silo

/// The title page rating control's commit rules: one write per visit to the
/// row, removal through Done or Clear, Undo, and the open row's fit.
final class PhoneRatingEditorTests: XCTestCase {
    private func opened(on saved: Int) -> PhoneRatingEditor {
        var editor = PhoneRatingEditor()
        editor.open(saved: RatingScore(saved))
        return editor
    }

    func testDoneSendsOnlyAChangedValue() {
        var unchanged = opened(on: 8)
        unchanged.setDraft(RatingScore(9))
        unchanged.setDraft(RatingScore(8))
        XCTAssertNil(unchanged.commit(), "back where it started sends nothing")
        XCTAssertFalse(unchanged.isOpen)

        var changed = opened(on: 8)
        changed.setDraft(RatingScore(5))
        changed.setDraft(RatingScore(7))
        XCTAssertEqual(changed.commit(), .set(7), "one write with the last draft")
        XCTAssertNil(changed.commit(), "a closed row commits nothing more")
    }

    func testDoneAtNoStarsRemovesASavedRatingAndOffersUndo() {
        var editor = opened(on: 9)
        editor.setDraft(.none)
        XCTAssertEqual(editor.commit(), .remove)
        XCTAssertEqual(editor.removal?.previous, RatingScore(9))
        XCTAssertEqual(editor.undo(), .set(9))
        XCTAssertNil(editor.removal)
        XCTAssertNil(editor.undo(), "Undo restores once")
    }

    func testDoneAtNoStarsOnAnUnratedTitleSendsNothing() {
        var editor = opened(on: 0)
        editor.setDraft(RatingScore(6))
        editor.setDraft(.none)
        XCTAssertNil(editor.commit())
        XCTAssertNil(editor.removal)
    }

    func testClearRemovesTheSavedRatingNotTheDraft() {
        var editor = opened(on: 4)
        editor.setDraft(RatingScore(10))
        XCTAssertEqual(editor.clear(), .remove)
        XCTAssertFalse(editor.isOpen)
        XCTAssertEqual(editor.undo(), .set(4), "Undo brings back what was saved")
    }

    func testClearOnAnUnratedTitleOnlyDropsTheDraft() {
        var editor = opened(on: 0)
        editor.setDraft(RatingScore(3))
        XCTAssertNil(editor.clear())
        XCTAssertFalse(editor.isOpen)
        XCTAssertNil(editor.removal)
    }

    func testEscapeDropsTheDraft() {
        var editor = opened(on: 6)
        editor.setDraft(RatingScore(2))
        editor.cancel()
        XCTAssertFalse(editor.isOpen)
        XCTAssertNil(editor.commit())
        XCTAssertEqual(editor.shown(saved: RatingScore(6)), RatingScore(6))
    }

    func testReopeningOrANewerRemovalRetiresTheToast() throws {
        var editor = opened(on: 7)
        editor.setDraft(.none)
        _ = editor.commit()
        let first = try XCTUnwrap(editor.removal)

        editor.open(saved: .none)
        XCTAssertNil(editor.removal, "opening the row dismisses the toast")
        editor.setDraft(RatingScore(5))
        _ = editor.commit()
        editor.open(saved: RatingScore(5))
        _ = editor.clear()
        let second = try XCTUnwrap(editor.removal)

        editor.dismissRemoval(id: first.id)
        XCTAssertEqual(editor.removal, second, "an older toast's timer leaves the newer one")
        editor.dismissRemoval(id: second.id)
        XCTAssertNil(editor.removal)
    }

    func testTheChipShowsAWriteUntilTheSavedRatingMoves() {
        var editor = opened(on: 4)
        editor.setDraft(RatingScore(9))
        _ = editor.commit()
        XCTAssertEqual(editor.shown(saved: RatingScore(4)), RatingScore(9), "no flash of the old value")

        editor.savedRatingChanged()
        XCTAssertEqual(
            editor.shown(saved: RatingScore(4)), RatingScore(4),
            "a refused write that put the old value back shows it"
        )
    }

    func testTheRowShrinksItsStarsBeforeDroppingTheReadout() {
        let full = PhoneRatingRowFit(width: 358)
        XCTAssertEqual(full.cell, 36)
        XCTAssertTrue(full.showsReadout)

        let narrow = PhoneRatingRowFit(width: 300)
        XCTAssertEqual(narrow.cell, 29.6, accuracy: 0.01)
        XCTAssertTrue(narrow.showsReadout)

        let narrower = PhoneRatingRowFit(width: 280)
        XCTAssertFalse(narrower.showsReadout, "below 28pt cells the readout goes")
        XCTAssertLessThanOrEqual(narrower.cell, 36)
        XCTAssertGreaterThanOrEqual(narrower.cell, 28)
    }

    @MainActor
    func testToolbarPressAndSlideCommitsChosenScoreOnRelease() {
        let controller = PhoneRatingController()
        var writtenScores: [Int?] = []
        controller.send = { writtenScores.append($0) }
        controller.toolbarAnchorGlobalFrame = CGRect(x: 881, y: 190, width: 44, height: 44)
        controller.toolbarTrackGlobalFrame = CGRect(x: 677, y: 190, width: 180, height: 44)

        controller.beginToolbarDrag(saved: .none)
        XCTAssertTrue(controller.isToolbarOverlayOpen)
        XCTAssertTrue(controller.isToolbarDragging)

        // Small drag still inside the rail button does not snap the draft yet.
        controller.updateToolbarDrag(globalX: 892, isRightToLeft: false)
        XCTAssertFalse(controller.hasToolbarDragScrubbed)
        XCTAssertEqual(controller.editor.draft, .none)

        // Sliding left across the star track updates the draft live (3.5 stars = 7).
        controller.updateToolbarDrag(globalX: 677 + 36 * 3.3, isRightToLeft: false)
        XCTAssertTrue(controller.hasToolbarDragScrubbed)
        XCTAssertEqual(controller.editor.draft, RatingScore(7))

        // Lifting commits the scrubbed score and closes the floating bar.
        controller.endToolbarDrag()
        XCTAssertFalse(controller.isToolbarOverlayOpen)
        XCTAssertFalse(controller.isToolbarDragging)
        XCTAssertEqual(writtenScores, [7])
    }

    @MainActor
    func testToolbarShortDragBeforeReachingStarsKeepsOverlayPinned() {
        let controller = PhoneRatingController()
        var writtenScores: [Int?] = []
        controller.send = { writtenScores.append($0) }
        controller.toolbarAnchorGlobalFrame = CGRect(x: 881, y: 190, width: 44, height: 44)

        controller.beginToolbarDrag(saved: RatingScore(8))
        controller.updateToolbarDrag(globalX: 890, isRightToLeft: false)
        controller.endToolbarDrag()

        // Never entered the stars, so the floating pill stays pinned for tapping.
        XCTAssertTrue(controller.isToolbarOverlayOpen)
        XCTAssertFalse(controller.isToolbarDragging)
        XCTAssertTrue(writtenScores.isEmpty)

        // A simultaneous native button tap-up right after drag end must not dismiss it.
        controller.toggleToolbarOverlay(saved: RatingScore(8))
        XCTAssertTrue(controller.isToolbarOverlayOpen)
    }

    #if os(iOS)
    @MainActor
    func testToolbarStarFinderLocatesNativeSidebarButtonWithoutVoiceOver() async throws {
        for score in [RatingScore.none, RatingScore(8)] {
            let controller = PhoneRatingController()
            let slot = PhoneRatingSlot(score: score, isWatched: true, controller: controller)
            let root = NavigationStack {
                Color.black
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button {} label: { Label("Close", systemImage: "xmark") }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            PhoneRatingToolbarButton(slot: slot)
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {} label: { Label("Remote", systemImage: "appletvremote.gen4") }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu { Button("Test") {} } label: { Label("More", systemImage: "ellipsis") }
                        }
                    }
            }
            let host = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()

            let expectedLabel = PhoneRatingToolbarButton.accessibilityLabel(for: score, locale: .current)
            let foundByLabel = try XCTUnwrap(
                DuoToolbarRatingGestureBridge.findStarButtonFrame(in: window, expectedLabel: expectedLabel),
                "Should find the native sidebar star UIControl without VoiceOver active (score=\(score.value))"
            )
            let foundBySymbolFallback = try XCTUnwrap(
                DuoToolbarRatingGestureBridge.findStarButtonFrameBySymbolImage(in: window),
                "Should locate the star button via non-AX CoreUI UIImage symbol (score=\(score.value))"
            )
            let foundByStructureFallback = try XCTUnwrap(
                DuoToolbarRatingGestureBridge.findStarButtonFrameByVerticalBarStructure(in: window),
                "Should locate the star button via vertical bar grouped-pill structure (score=\(score.value))"
            )

            XCTAssertGreaterThan(foundByLabel.midX, 850)
            XCTAssertGreaterThanOrEqual(foundByLabel.width, 44)
            XCTAssertGreaterThanOrEqual(foundByLabel.height, 44)
            XCTAssertEqual(foundByLabel.midX, foundBySymbolFallback.midX, accuracy: 2)
            XCTAssertEqual(foundByLabel.midY, foundBySymbolFallback.midY, accuracy: 2)
            XCTAssertEqual(foundByLabel.midX, foundByStructureFallback.midX, accuracy: 2)
            XCTAssertEqual(foundByLabel.midY, foundByStructureFallback.midY, accuracy: 2)
            window.isHidden = true
        }
    }

    @MainActor
    func testToolbarRatingOverlayAlignsTightlyBesideSidebarStarInFullScreenCover() async throws {
        let controller = PhoneRatingController()
        let score = RatingScore.none
        let slot = PhoneRatingSlot(score: score, isWatched: true, controller: controller)

        struct Harness: View {
            @State private var presented = true
            let slot: PhoneRatingSlot

            var body: some View {
                Color.blue
                    .fullScreenCover(isPresented: $presented) {
                        NavigationStack {
                            GeometryReader { geo in
                                ZStack {
                                    Color.black.ignoresSafeArea()
                                }
                                .frame(width: geo.size.width, height: geo.size.height + geo.safeAreaInsets.bottom)
                                .phoneRatingPage(
                                    slot.controller,
                                    savedScore: slot.score,
                                    hasToolbarRatingButton: true
                                ) { _ in }
                                .toolbar {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button {} label: { Label("Close", systemImage: "xmark") }
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        PhoneRatingToolbarButton(slot: slot)
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button {} label: { Label("Remote", systemImage: "appletvremote.gen4") }
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Menu { Button("Test") {} } label: { Label("More", systemImage: "ellipsis") }
                                    }
                                }
                            }
                            .toolbarBackground(.hidden, for: .navigationBar)
                        }
                        .ignoresSafeArea(.container, edges: .bottom)
                    }
            }
        }

        let host = UIHostingController(rootView: Harness(slot: slot))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()

        let expectedLabel = PhoneRatingToolbarButton.accessibilityLabel(for: score, locale: .current)
        let starFrame = try XCTUnwrap(
            DuoToolbarRatingGestureBridge.findStarButtonFrame(in: window, expectedLabel: expectedLabel)
        )
        let symbolFrame = try XCTUnwrap(
            DuoToolbarRatingGestureBridge.findStarButtonFrameBySymbolImage(in: window),
            "Non-AX CoreUI UIImage symbol finder should locate the sidebar star button"
        )
        let structuralFrame = try XCTUnwrap(
            DuoToolbarRatingGestureBridge.findStarButtonFrameByVerticalBarStructure(in: window),
            "Non-AX vertical bar structural finder should locate the top slot of the grouped pill"
        )
        XCTAssertEqual(symbolFrame.midX, starFrame.midX, accuracy: 2)
        XCTAssertEqual(symbolFrame.midY, starFrame.midY, accuracy: 2)
        XCTAssertEqual(structuralFrame.midX, starFrame.midX, accuracy: 2)
        XCTAssertEqual(structuralFrame.midY, starFrame.midY, accuracy: 2)
        let slideRecognizer = try XCTUnwrap(
            window.gestureRecognizers?.compactMap { $0 as? DuoToolbarRatingGestureBridge.ToolbarStarSlideRecognizer }.first,
            "ToolbarStarSlideRecognizer should attach to the active detail window"
        )
        XCTAssertTrue(slideRecognizer.isEnabled, "Recognizer should be enabled while detail page is visible")
        XCTAssertEqual(
            slideRecognizer.resolveStarFrame?(window), starFrame,
            "Recognizer should resolve the star button inside fullScreenCover"
        )

        controller.toolbarAnchorGlobalFrame = starFrame
        controller.beginToolbarDrag(saved: score)
        try await Task.sleep(for: .milliseconds(450))
        window.layoutIfNeeded()

        let trackFrame = controller.toolbarTrackGlobalFrame
        XCTAssertFalse(trackFrame.isNull, "Floating star track should report its global frame")
        // Track sits immediately inside the capsule (14pt trailing padding)
        // which sits 8pt left of the 48pt glass pill (24pt half-width) -> 46pt from star center.
        let expectedTrackMaxX = starFrame.midX - 46
        XCTAssertEqual(
            trackFrame.maxX, expectedTrackMaxX, accuracy: 4,
            "Floating star bar should sit tightly beside the star button (star=\(starFrame), track=\(trackFrame))"
        )
        XCTAssertEqual(
            trackFrame.midY, starFrame.midY, accuracy: 2,
            "Floating star bar should center vertically on the star button (star=\(starFrame), track=\(trackFrame))"
        )
        window.isHidden = true
    }

    @MainActor
    func testToolbarRatingGestureBridgeDoesNotAttachWithoutToolbarRatingButton() async throws {
        let controller = PhoneRatingController()

        struct AudiobookHarness: View {
            @State private var presented = true
            let controller: PhoneRatingController

            var body: some View {
                Color.blue
                    .fullScreenCover(isPresented: $presented) {
                        NavigationStack {
                            Color.black
                                .ignoresSafeArea()
                                .phoneRatingPage(
                                    controller,
                                    savedScore: .none,
                                    hasToolbarRatingButton: false
                                ) { _ in }
                                .toolbar {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button {} label: { Label("Close", systemImage: "xmark") }
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Button {} label: { Label("Remote", systemImage: "appletvremote.gen4") }
                                    }
                                    ToolbarItem(placement: .topBarTrailing) {
                                        Menu { Button("Test") {} } label: { Label("More", systemImage: "ellipsis") }
                                    }
                                }
                                .toolbarBackground(.hidden, for: .navigationBar)
                        }
                    }
            }
        }

        let host = UIHostingController(rootView: AudiobookHarness(controller: controller))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()

        let recognizers = window.gestureRecognizers?.compactMap {
            $0 as? DuoToolbarRatingGestureBridge.ToolbarStarSlideRecognizer
        } ?? []
        XCTAssertTrue(
            recognizers.isEmpty,
            "Pages without PhoneRatingToolbarButton must not attach ToolbarStarSlideRecognizer"
        )
        window.isHidden = true
    }

    func testDuoToolbarRatingButtonGateMatchesContentEligibility() {
        XCTAssertTrue(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: true, isAudiobook: false, type: "movie"
        ))
        XCTAssertTrue(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: true, isAudiobook: false, type: "series"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: false, isAudiobook: true, type: "audiobook"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: true, isAudiobook: true, type: "audiobook"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: false, isAudiobook: false, type: "movie"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: true, isAudiobook: false, type: "episodes"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: true, canRate: true, isAudiobook: false, type: "seasons"
        ))
        XCTAssertFalse(ItemDetailView.showsDuoToolbarRatingButton(
            isDuoLandscapeCanvas: false, canRate: true, isAudiobook: false, type: "movie"
        ))
    }

    @MainActor
    func testToolbarDragPreservesOpenDraftAndIgnoresGapBetweenRailAndTrack() {
        var sent: [Int?] = []
        let controller = PhoneRatingController()
        controller.send = { sent.append($0) }
        // Star centered at x=903 -> fallback track ends at x=857 (903 - 46).
        controller.toolbarAnchorGlobalFrame = CGRect(x: 881, y: 164, width: 44, height: 44)

        // 1. Stopping in the 46pt gap between rail and track must NOT scrub or save 5 stars.
        controller.beginToolbarDrag(saved: .none)
        controller.updateToolbarDrag(globalX: 878, isRightToLeft: false, anchorOnPhysicalRight: true)
        XCTAssertFalse(controller.hasToolbarDragScrubbed)
        XCTAssertEqual(controller.editor.draft, .none)
        controller.endToolbarDrag()
        XCTAssertTrue(controller.isToolbarOverlayOpen, "Releasing in the gap leaves the bar open without writing")
        XCTAssertTrue(sent.isEmpty)

        // 2. Starting a hold while the bar is already open with a 4-star draft preserves that draft.
        controller.setDraft(RatingScore(server: 8))
        controller.beginToolbarDrag(saved: RatingScore(server: 4))
        XCTAssertEqual(controller.editor.draft, RatingScore(server: 8))
        controller.updateToolbarDrag(globalX: 878, isRightToLeft: false, anchorOnPhysicalRight: true)
        controller.endToolbarDrag()
        XCTAssertEqual(controller.editor.draft, RatingScore(server: 8))
        XCTAssertTrue(sent.isEmpty)

        // 3. Crossing into the track (<= 857) scrubs and commits on lift.
        controller.beginToolbarDrag(saved: RatingScore(server: 4))
        controller.updateToolbarDrag(globalX: 850, isRightToLeft: false, anchorOnPhysicalRight: true)
        XCTAssertTrue(controller.hasToolbarDragScrubbed)
        XCTAssertEqual(controller.editor.draft, RatingScore(server: 10))
        controller.endToolbarDrag()
        XCTAssertFalse(controller.isToolbarOverlayOpen)
        XCTAssertEqual(sent, [10])

        // 4. Physical-left rail in RTL: star centered at x=48 -> track starts at x=94.
        sent.removeAll()
        controller.toolbarAnchorGlobalFrame = CGRect(x: 26, y: 164, width: 44, height: 44)
        controller.beginToolbarDrag(saved: .none)
        controller.updateToolbarDrag(globalX: 74, isRightToLeft: true, anchorOnPhysicalRight: false)
        XCTAssertFalse(controller.hasToolbarDragScrubbed, "Gap on left rail must not start scrubbing")
        controller.updateToolbarDrag(globalX: 100, isRightToLeft: true, anchorOnPhysicalRight: false)
        XCTAssertTrue(controller.hasToolbarDragScrubbed)
        controller.endToolbarDrag()
        XCTAssertEqual(sent.count, 1)
    }

    func testDuoToolbarRatingPlacementConvertsPhysicalEdgeForLTRAndRTL() {
        let overlay = CGRect(x: 0, y: 0, width: 951, height: 669)
        let rightRail = CGRect(x: 881, y: 164, width: 44, height: 44) // midX = 903
        let leftRail = CGRect(x: 26, y: 164, width: 44, height: 44)   // midX = 48

        // LTR + physical right rail -> logical trailing (.topTrailing), inset from right = 951 - (903 - 32) = 80.
        let ltrRight = DuoToolbarRatingPlacement.resolve(anchor: rightRail, overlayFrame: overlay, isRightToLeft: false)
        XCTAssertTrue(ltrRight.anchorOnLogicalTrailing)
        XCTAssertEqual(ltrRight.alignment, .topTrailing)
        XCTAssertEqual(ltrRight.trailingPadding, 80, accuracy: 0.5)
        XCTAssertEqual(ltrRight.leadingPadding, 12, accuracy: 0.5)

        // RTL + physical left rail -> logical trailing (.topTrailing, which is physical left in RTL),
        // inset from left = (48 + 32) - 0 = 80.
        let rtlLeft = DuoToolbarRatingPlacement.resolve(anchor: leftRail, overlayFrame: overlay, isRightToLeft: true)
        XCTAssertTrue(rtlLeft.anchorOnLogicalTrailing)
        XCTAssertEqual(rtlLeft.alignment, .topTrailing)
        XCTAssertEqual(rtlLeft.trailingPadding, 80, accuracy: 0.5)
        XCTAssertEqual(rtlLeft.leadingPadding, 12, accuracy: 0.5)

        // LTR + physical left rail -> logical leading (.topLeading), inset from left = 80.
        let ltrLeft = DuoToolbarRatingPlacement.resolve(anchor: leftRail, overlayFrame: overlay, isRightToLeft: false)
        XCTAssertFalse(ltrLeft.anchorOnLogicalTrailing)
        XCTAssertEqual(ltrLeft.alignment, .topLeading)
        XCTAssertEqual(ltrLeft.leadingPadding, 80, accuracy: 0.5)
        XCTAssertEqual(ltrLeft.trailingPadding, 12, accuracy: 0.5)

        // RTL + physical right rail -> logical leading (.topLeading, which is physical right in RTL),
        // inset from right = 80.
        let rtlRight = DuoToolbarRatingPlacement.resolve(anchor: rightRail, overlayFrame: overlay, isRightToLeft: true)
        XCTAssertFalse(rtlRight.anchorOnLogicalTrailing)
        XCTAssertEqual(rtlRight.alignment, .topLeading)
        XCTAssertEqual(rtlRight.leadingPadding, 80, accuracy: 0.5)
        XCTAssertEqual(rtlRight.trailingPadding, 12, accuracy: 0.5)
    }
    #endif
}
#endif
