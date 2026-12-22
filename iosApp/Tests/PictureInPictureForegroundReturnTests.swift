#if os(iOS)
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
}
#endif
