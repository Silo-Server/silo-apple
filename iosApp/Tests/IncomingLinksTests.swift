@testable import Silo
import XCTest

/// Links reach the app by `onOpenURL` or as a browsing user activity; both
/// go through `IncomingLinks`, which takes the same link once.
@MainActor
final class IncomingLinksTests: XCTestCase {
    func testTheSameLinkThroughBothRoutesIsTakenOnce() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let links = IncomingLinks(now: { clock })
        let link = URL(string: "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbQ.\(String(repeating: "A", count: 43))")!
        XCTAssertTrue(links.isNew(link))
        XCTAssertFalse(links.isNew(link), "the other route's copy")
        let other = URL(string: "https://connect.siloserver.org/setup#v1.aHR0cHM6Ly9tZWRpYS5leGFtcGxlLmNvbQ.\(String(repeating: "B", count: 43))")!
        XCTAssertTrue(links.isNew(other), "a different link is new")
        clock.addTimeInterval(IncomingLinks.repeatWindow + 1)
        XCTAssertTrue(links.isNew(other), "the same link tapped again later is taken again")
    }

    /// Both routes start an attempt for a setup link.
    func testASetupLinkFromEitherRouteStartsAnAttempt() {
        let suite = "IncomingLinksTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let attempts = SetupAttempt(defaults: UserDefaults(suiteName: suite))
        let code = String(repeating: "A", count: 43)
        let link = URL(string: SetupLink.make(server: "https://media.example.com", code: code))!
        XCTAssertTrue(SetupLinkRouting.receive(link, attempts: attempts))
        XCTAssertEqual(attempts.current?.usableCode(), code)
    }
}
