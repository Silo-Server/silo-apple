#if os(iOS)
import AVFoundation
import SwiftUI
import XCTest
@testable import Silo

/// Returning to the app with the full-screen player still presented must end
/// automatic Picture in Picture; otherwise AVKit leaves an empty window over
/// the inline video until the player closes.
@MainActor
final class PictureInPictureForegroundReturnTests: XCTestCase {
    private typealias Coordinator = PictureInPictureCoordinator

    func testRemoteKeepsTheSameTaskUntilBackgroundPictureInPictureEnds() {
        func activity(_ phase: ScenePhase, engaged: Bool, switching: Bool = false, isReturning: Bool = false,
                      hasPlayer: Bool = true) -> ContentView.RemoteActivity {
            let profile = ContentView.ConfigurationKey(signedIn: true, server: "server", profile: "one",
                                                       generation: 1, switching: switching)
            return ContentView.RemoteActivity(profile: profile, phase: phase, isReturning: isReturning, hasPlayer: hasPlayer,
                                              showingSplash: false, pictureInPicture: engaged)
        }

        let playing = activity(.active, engaged: false)
        XCTAssertTrue(playing.enabled)
        XCTAssertEqual(activity(.active, engaged: true), playing)
        XCTAssertEqual(activity(.inactive, engaged: true), playing)
        XCTAssertEqual(activity(.background, engaged: true), playing)
        XCTAssertFalse(activity(.background, engaged: false).enabled)
        XCTAssertEqual(activity(.inactive, engaged: false), playing, "Control Center, or a banner")
        XCTAssertFalse(activity(.inactive, engaged: false, isReturning: true).enabled, "not back yet")
        XCTAssertTrue(activity(.inactive, engaged: false, hasPlayer: false).enabled)
        XCTAssertFalse(activity(.background, engaged: true, switching: true).enabled)
    }

    func testActivePictureInPictureStopsWhenTheOwningPlayerIsPresented() {
        XCTAssertEqual(
            Coordinator.foregroundReturnAction(ownsSession: true, isActive: true, isTransitioning: false),
            .stop
        )
    }

    func testStartStillInFlightStopsOnceItLands() {
        XCTAssertEqual(
            Coordinator.foregroundReturnAction(ownsSession: true, isActive: false, isTransitioning: true),
            .stopOnceStarted
        )
    }

    func testIdlePictureInPictureIsLeftAlone() {
        XCTAssertEqual(
            Coordinator.foregroundReturnAction(ownsSession: true, isActive: false, isTransitioning: false),
            .none
        )
    }

    /// An outgoing player can still be mounted while a newer session owns the
    /// window; its return must not close the newer session's PiP.
    func testAnotherSessionsPictureInPictureIsLeftAlone() {
        XCTAssertEqual(
            Coordinator.foregroundReturnAction(ownsSession: false, isActive: true, isTransitioning: false),
            .none
        )
        XCTAssertEqual(
            Coordinator.foregroundReturnAction(ownsSession: false, isActive: false, isTransitioning: true),
            .none
        )
    }

    // MARK: A channel's player closes as its window lifts off

    private final class Owner {}

    /// A live channel whose player asked for the window, just lifted off.
    private func liftedOff(_ owner: Owner, onRestore: @escaping () -> Void = {}) -> Coordinator {
        let window = Coordinator.shared
        window.bind(layer: AVPlayerLayer(), owner: owner, onEngagementEnded: {}, onRestoreUserInterface: { done in
            onRestore()
            done(true)
        })
        window.isStartingFromControl = true
        window.handleWillStart()
        window.windowDidLiftOff()
        return window
    }

    func testAChannelsPlayerClosesOnceForItsWindow() {
        let owner = Owner(), before = Coordinator.shared.controlStartToken
        var restores = 0
        let window = liftedOff(owner) { restores += 1 }
        defer { window.endSession(owner: owner) }
        XCTAssertTrue(window.isLeavingPlayer)
        XCTAssertEqual(window.controlStartToken, before + 1)
        window.handleDidStart()
        XCTAssertFalse(window.isLeavingPlayer)
        XCTAssertEqual(window.controlStartToken, before + 1)
        window.handleDidStop()
        XCTAssertEqual(restores, 0, "Closing the window leaves the channel in the small player")
    }

    func testAWindowStoppedBeforeItStartedBringsThePlayerBack() {
        let owner = Owner()
        var restores = 0
        let window = liftedOff(owner) { restores += 1 }
        defer { window.endSession(owner: owner) }
        window.handleDidStop()
        XCTAssertEqual(restores, 1)
        XCTAssertFalse(window.isLeavingPlayer)
    }

    func testASourceChangedDuringTheStartBringsThePlayerBackOnce() {
        let owner = Owner()
        var restores = 0
        let window = liftedOff(owner) { restores += 1 }
        defer { window.endSession(owner: owner) }
        window.shouldStopForSourceChange = true
        window.handleDidStart()
        XCTAssertEqual(restores, 1)
        window.handleDidStop()
        XCTAssertEqual(restores, 1)
    }

    func testAnInterruptedStartDoesNotMarkTheNextOne() {
        let first = Owner(), next = Owner()
        var window = liftedOff(first)
        window.handleDidStop()
        XCTAssertFalse(window.isStartingFromControl)
        window = liftedOff(first)
        window.endSession(owner: first)
        XCTAssertFalse(window.isStartingFromControl, "The viewer closed the channel meanwhile")
        let before = window.controlStartToken
        window.bind(layer: AVPlayerLayer(), owner: next, onEngagementEnded: {}, onRestoreUserInterface: { $0(true) })
        defer { window.endSession(owner: next) }
        window.handleWillStart()
        window.windowDidLiftOff()
        window.handleDidStart()
        XCTAssertEqual(window.controlStartToken, before, "Leaving the app keeps the player")
    }
}
#endif
