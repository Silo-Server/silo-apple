import XCTest
@testable import Silo

/// When and where a channel's logo stands. Every app and the web follow the
/// same rules, so viewers of one channel see it over the same pictures.
@MainActor
final class LiveTVOnScreenLogoTests: XCTestCase {
    private func logo(_ change: (inout LiveTVOnScreenLogo) -> Void = { _ in }) -> LiveTVOnScreenLogo {
        var logo = LiveTVOnScreenLogo(
            enabled: true, corner: .bottomRight, anchor: .picture, style: .color,
            widthPercent: 10, marginXPercent: 4, marginYPercent: 2, opacityPercent: 60,
            everySeconds: 600, showSeconds: 20, avoidCredits: true, showOnTune: true
        )
        change(&logo)
        return logo
    }

    /// The seconds at which the logo comes up and goes.
    private func edges(_ logo: LiveTVOnScreenLogo, until length: Int, quiet: [TimeRange] = []) -> [Int] {
        var edges: [Int] = []
        for second in 0..<length where logo.isUp(at: Double(second), quiet: quiet) != !edges.count.isMultiple(of: 2) {
            edges.append(second)
        }
        return edges
    }

    func testTheLogoComesUpOnceAPeriodByThePositionInTheFile() {
        XCTAssertEqual(edges(logo(), until: 1300), [0, 20, 600, 620, 1200, 1220])
        XCTAssertEqual(edges(logo { $0.everySeconds = 0 }, until: 200, quiet: [TimeRange(start: 50, end: 60)]), [0, 50, 60])
        XCTAssertFalse(logo().isUp(at: .nan))
        XCTAssertFalse(logo { $0.enabled = false }.isUp(at: 5))
    }

    func testAShowingDueInCreditsWaitsForTheirEndWithinItsPeriod() {
        // Through one range into the next.
        let intro = [TimeRange(start: 0, end: 45), TimeRange(start: 45, end: 90)]
        XCTAssertEqual(edges(logo(), until: 700, quiet: intro), [90, 110, 600, 620])
        // The period due at 1200 has no room; 1900 is in the one due at 1800.
        let credits = [TimeRange(start: 610, end: 1900)]
        XCTAssertEqual(edges(logo(), until: 2000, quiet: credits), [0, 20, 600, 610, 1900, 1920])
        // A short one takes its time from the showing.
        XCTAssertEqual(edges(logo(), until: 100, quiet: [TimeRange(start: 5, end: 10)]), [0, 5, 10, 20])
    }

    func testTheLogoStandsInThePictureOrOnTheScreen() {
        let phone = CGSize(width: 2000, height: 900)
        // 1600 wide between two bars of 200.
        XCTAssertEqual(logo().box(in: phone, pictureAspect: 16.0 / 9, fillsPlayer: false),
                       CGRect(x: 1800 - 64 - 160, y: 900 - 32 - 160, width: 160, height: 160))
        XCTAssertEqual(logo { $0.corner = .topLeft }.box(in: phone, pictureAspect: 16.0 / 9, fillsPlayer: false),
                       CGRect(x: 264, y: 32, width: 160, height: 160))
        let onScreen = CGRect(x: 2000 - 80 - 200, y: 900 - 40 - 200, width: 200, height: 200)
        XCTAssertEqual(logo().box(in: phone, pictureAspect: 16.0 / 9, fillsPlayer: true), onScreen)
        XCTAssertEqual(logo { $0.anchor = .screen }.box(in: phone, pictureAspect: nil, fillsPlayer: false), onScreen)
        XCTAssertNil(logo().box(in: phone, pictureAspect: nil, fillsPlayer: false), "It waits for the picture's shape")
    }

    func testTheLogoMovesByTheClock() {
        let start = Date(timeIntervalSince1970: 0)
        let steps = (0..<9).map { LiveTVOnScreenLogo.shift(at: start.addingTimeInterval(Double($0) * 180)) }
        XCTAssertEqual(Set(steps.map { "\($0)" }).count, 9)
        XCTAssertEqual(LiveTVOnScreenLogo.shift(at: start.addingTimeInterval(179)), steps[0])
    }

    /// What a later server may add costs the logo, never the channel.
    func testAnUnknownWordDrawsNoLogoAndKeepsTheChannel() throws {
        func channel(corner: String) throws -> LiveTVChannel {
            try HTTPClient.makeJSONDecoder().decode(LiveTVChannel.self, from: Data("""
            {"id":"1","name":"One","on_screen_logo_url":"https://silo.example/logo.png","on_screen_logo":{
            "enabled":true,"corner":"\(corner)","anchor":"picture","style":"white","width_percent":9,
            "margin_x_percent":4,"margin_y_percent":5,"opacity_percent":60,"every_seconds":900,"show_seconds":20,
            "avoid_credits":true,"show_on_tune":false}}
            """.utf8))
        }
        let known = try channel(corner: "top_left")
        XCTAssertEqual(known.onScreenLogo?.corner, .topLeft)
        XCTAssertEqual(known.onScreenLogo?.marginYPercent, 5)
        XCTAssertEqual(known.onScreenLogoUrl, "https://silo.example/logo.png")
        let unknown = try channel(corner: "center")
        XCTAssertNil(unknown.onScreenLogo)
        XCTAssertEqual(unknown.name, "One")
    }

    func testNoLogoIsDrawnWhenTheViewerTurnedThemOffOrThereIsNone() {
        var channel = LiveTVChannel(id: "1", name: "One")
        XCTAssertNil(channel.logoOverPicture(isOn: true))
        channel.onScreenLogo = logo()
        XCTAssertNil(channel.logoOverPicture(isOn: true), "It has no image")
        channel.onScreenLogoUrl = "https://silo.example/logo.png"
        XCTAssertEqual(channel.logoOverPicture(isOn: true)?.url, "https://silo.example/logo.png")
        XCTAssertNil(channel.logoOverPicture(isOn: false))
        channel.mode = "live"
        XCTAssertNil(channel.logoOverPicture(isOn: true), "A tuner channel has its own")
    }
}
