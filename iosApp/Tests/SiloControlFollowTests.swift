#if os(iOS)
import Network
import SwiftUI
import XCTest
@testable import Silo

/// The phone's Remote goes along when playback moves to another TV. Anything on
/// the network can claim to be that TV, and a Play gives a TV a sign-in.
@MainActor
final class SiloControlFollowTests: XCTestCase {
    private static let moved = "moved-session"
    private let serverId = "follow-test-\(UUID().uuidString.lowercased())"
    /// The server, where a TV's sign-in is looked up and approved.
    private var server: LoopbackHTTPListener!

    override func setUp() async throws {
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        let prior = ServerRegistry.shared.activeServerId, serverId = serverId
        addTeardownBlock { @MainActor in
            UserDefaults.standard.removeObject(forKey: "silocontrol.lastTarget")
            if let prior, ServerRegistry.shared.entry(with: prior) != nil { _ = await ServerRegistry.shared.switchTo(serverId: prior) }
            _ = await ServerRegistry.shared.remove(serverId: serverId)
        }
        // Answers the lookup and the decision.
        server = try LoopbackHTTPListener(status: 200, body: Data("""
        {"status":"approved","user_code":"4821-7730","match_code":"MATCH","device_name":"TV","device_platform":"tvos",
         "ip_address_hint":"","client_purpose":"remote_playback","temporary":true}
        """.utf8), headers: ["Content-Type": "application/json"])
        let port = try await server.start()
        addTeardownBlock { [server] in server?.stop() }
        XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(
            ServerEntry(id: serverId, url: "http://127.0.0.1:\(port)", fetchedName: "Follow", lastUsedAt: Date())))
        let switched = await ServerRegistry.shared.switchTo(serverId: serverId)
        XCTAssertTrue(switched)
        _ = await TokenStore.shared.saveTokens(accessToken: "access", refreshToken: "refresh")
        await TokenStore.shared.setProfileId("profile")
    }

    func testATVThatDoesNotNameTheMovedPlaybackNeverGetsTheRemote() async throws {
        let ways: [(name: String, answer: FakeTV.Answer)] = [
            ("closes at once", { _, session in await session.close() }),
            ("says goodbye", { _, session in await session.closeGracefully() }),
            ("names another session", { tv, session in session.enqueue(tv.state("another")) }),
            ("never answers", { _, _ in }),
        ]
        for (name, answer) in ways {
            let (client, old) = try await controlled()
            let other = try await FakeTV.start("other", serverId: serverId, answer: answer)
            await client.follow(to: other.target, playing: Self.moved)
            XCTAssertEqual(client.activeTarget?.id, "old", name)
            XCTAssertEqual(old.connections, 1, "\(name): that connection was never touched")
            try await expectPlay(from: client, reaches: old, not: other, name)
            client.disconnect()
        }
    }

    func testATVThatIsGoneRightAfterTheSwitchGivesTheRemoteBack() async throws {
        let ways: [(name: String, leave: (SiloControlSession) async -> Void)] = [
            ("lost", { await $0.close() }), ("goodbye", { await $0.closeGracefully() }),
        ]
        for (name, leave) in ways {
            let (client, old) = try await controlled()
            let other = try await FakeTV.start("other", serverId: serverId) { tv, session in
                session.enqueue(tv.state(Self.moved))
                try? await Task.sleep(for: .milliseconds(700))
                await leave(session)
            }
            await client.follow(to: other.target, playing: Self.moved)
            XCTAssertEqual(client.activeTarget?.id, "other", name)
            try await waitUntil("back after \(name)") { client.activeTarget?.id == "old" && client.hasActiveSession }
            XCTAssertEqual(client.activeTarget?.isFollowed, false, "the viewer picked that one")
            try await expectPlay(from: client, reaches: old, not: other, name)
            client.disconnect()
        }
    }

    func testWhatTheViewerDoesMeanwhileEndsTheFollow() async throws {
        for name in ["Play", "another TV", "letting go"] {
            let (client, old) = try await controlled()
            let picked = try await FakeTV.start("picked", serverId: serverId) { tv, session in session.enqueue(tv.state("picked")) }
            let other = try await FakeTV.start("other", serverId: serverId) { tv, session in
                try? await Task.sleep(for: .milliseconds(800))
                session.enqueue(tv.state(Self.moved))
            }
            async let follow: Void = client.follow(to: other.target, playing: Self.moved)
            try await waitUntil("asked before \(name)") { other.connections == 1 }
            switch name {
            case "Play": try await expectPlay(from: client, reaches: old, not: other, name)
            case "another TV": _ = await client.connect(to: picked.target)
            default: client.disconnect()
            }
            await follow
            XCTAssertEqual(client.activeTarget?.id, ["Play": "old", "another TV": "picked"][name], name)
            XCTAssertFalse(other.received.contains(where: \.isMoreThanAHello), name)
            client.disconnect()
        }
    }

    func testTheRemoteGoesAlongToTheTVThatPlaysOn() async throws {
        let (client, old) = try await controlled()
        let other = try await FakeTV.start("other", serverId: serverId) { tv, session in
            // It still loads.
            session.enqueue(tv.state(nil))
            try? await Task.sleep(for: .milliseconds(300))
            session.enqueue(tv.state(Self.moved))
        }
        let began = ContinuousClock.now
        await client.follow(to: other.target, playing: Self.moved)
        XCTAssertLessThan(began.duration(to: .now), .seconds(2))
        XCTAssertEqual(client.activeTarget?.id, "other")
        XCTAssertEqual(client.state?.sessionId, Self.moved)
        XCTAssertEqual(remembered, "other")
        // The page of what plays leads to the remote, that of anything else to Play.
        let playing = try XCTUnwrap(client.state?.contentId)
        XCTAssertEqual(client.targetName(playing: playing), other.target.pickerTitle)
        XCTAssertNil(client.targetName(playing: "something else"))
        XCTAssertNil(client.targetName(playing: nil))
        try await waitUntil("told both") {
            old.received.contains { if case .close = $0 { true } else { false } }
                && other.received.contains(.presence(SiloControlPresence(passive: false)))
        }
        XCTAssertEqual(other.connections, 1, "the one that confirmed")
        try await expectPlay(from: client, reaches: other, not: old, "after the move")
        client.disconnect()
    }

    /// It named the playback, which is no proof of anything. A real one is
    /// signed in already, so it never asks.
    func testATVThatWasOnlyFollowedIsNeverSignedIn() async throws {
        for way in ["right after", "after a reconnect", "in the app opened again"] {
            var (client, _) = try await controlled()
            let other = try await FakeTV.start("other", serverId: serverId, signIn: .asks) { tv, session in
                session.enqueue(tv.state(Self.moved))
            }
            await client.follow(to: other.target, playing: Self.moved)
            XCTAssertEqual(client.activeTarget?.isFollowed, true, way)
            switch way {
            case "after a reconnect":
                // Any sooner, the remote would go back to the TV before.
                try await Task.sleep(for: .seconds(5.2))
                await other.drop()
                try await waitUntil("reconnected") { other.connections == 2 && client.hasActiveSession && !client.isReconnecting }
            case "in the app opened again":
                client = SiloControlClient()
                client.browser.found = [other.target]
                client.attemptAutoResumeIfIdle()
                try await waitUntil("resumed") { client.state?.sessionId == Self.moved && !client.isAutoResuming }
            default: break
            }
            await client.launchOnEngagedTV(request)
            let offer = try XCTUnwrap(other.offers.last, way)
            XCTAssertNil(offer.resumeToken, way)
            XCTAssertNil(offer.profileName, way)
            XCTAssertNil(offer.serverEndpoints, way)
            XCTAssertNil(offer.title, way)
            XCTAssertEqual(signIns, [], way)
            XCTAssertFalse(other.received.contains(where: \.isApprovalOrLaunch), way)
            XCTAssertEqual(client.errorMessage, SiloControlHandoffError.notPicked.errorDescription, way)
            XCTAssertTrue(client.isShowingRemoteControl, "with its way to choose a TV: \(way)")
            client.disconnect()
        }
    }

    func testATVTheViewerPicksIsSignedInAsBefore() async throws {
        let (client, old) = try await controlled()
        let other = try await FakeTV.start("other", serverId: serverId, signIn: .asks) { tv, session in
            session.enqueue(tv.state(Self.moved))
        }
        await client.follow(to: other.target, playing: Self.moved)
        // From the list, while the remote is already there by itself.
        await client.play(on: other.target, request: request)
        XCTAssertEqual(other.connections, 2, "not over the connection it followed on")
        XCTAssertEqual(client.activeTarget?.isFollowed, false)
        XCTAssertEqual(signIns.count, 2, "looked up and approved: \(signIns)")
        try await waitUntil("plays") { other.received.contains { if case .launch = $0 { true } else { false } } }

        // The token it got then stays with the phone when it is followed.
        try await waitUntil("started") { client.pendingLaunch == nil }
        await client.connect(to: old.target)
        await client.follow(to: other.target, playing: Self.moved)
        XCTAssertEqual(client.activeTarget?.isFollowed, true)
        await client.launchOnEngagedTV(request)
        XCTAssertEqual(other.offers.count, 2)
        XCTAssertNil(other.offers.last?.resumeToken)
        XCTAssertEqual(signIns.count, 2, "none for the second")
        await client.play(on: other.target, request: request)
        XCTAssertEqual(other.offers.last?.resumeToken, "token-1")
        client.disconnect()
    }

    func testATVThatWasFollowedAndIsSignedInPlaysAtOnce() async throws {
        let (client, _) = try await controlled()
        let other = try await FakeTV.start("other", serverId: serverId, signIn: .isSignedIn) { tv, session in
            session.enqueue(tv.state(Self.moved))
        }
        await client.follow(to: other.target, playing: Self.moved)
        await client.launchOnEngagedTV(request)
        try await waitUntil("plays") { other.received.contains { if case .launch = $0 { true } else { false } } }
        XCTAssertNil(client.errorMessage)
        XCTAssertNil(client.pendingReplace)
        XCTAssertEqual(signIns, [])
        try await waitUntil("started") { client.pendingLaunch == nil }
        // It sent a token, which nobody asked for.
        await client.play(on: other.target, request: request)
        XCTAssertNil(other.offers.last?.resumeToken)
        client.disconnect()
    }

    /// Anything can advertise the ID of a TV that is out of reach.
    func testAReconnectOnlyDialsTheTVItLost() async throws {
        let (client, old) = try await controlled()
        let impostor = try await FakeTV.start("old", serverId: serverId) { tv, session in session.enqueue(tv.state("before")) }
        client.browser.found = [impostor.target]
        await old.vanish()
        try await waitUntil("reconnects") { client.isReconnecting }
        // The first attempt takes six seconds, and the second comes one later.
        for _ in 0..<90 {
            client.browser.found = [impostor.target]
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(impostor.connections, 0)
        client.disconnect()
    }

    /// The slider in the rooms picker, dragged for three seconds at the rate of
    /// the display. A TV drops what comes faster than it allows.
    func testAVolumeDragInThePickerStaysBelowTheLimitAndEndsOnItsLastValue() async throws {
        let (client, tv) = try await controlled()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: SiloRemoteVolume(control: client))
        window.isHidden = false
        defer { window.isHidden = true }
        func find(_ view: UIView) -> UISlider? { view as? UISlider ?? view.subviews.lazy.compactMap(find).first }
        try await waitUntil("shows") { window.layoutIfNeeded(); return find(window) != nil }
        let slider = try XCTUnwrap(find(window))
        var levels: [Double] { tv.received.compactMap { if case .control(let command) = $0 { command.volume } else { nil } } }

        // Without a finger on it, SwiftUI takes every change for a whole gesture.
        let isTracking = try XCTUnwrap(class_getInstanceMethod(UISlider.self, #selector(getter: UIControl.isTracking)))
        let real = method_getImplementation(isTracking)
        let touched: @convention(block) (UIControl) -> Bool = { _ in true }
        method_setImplementation(isTracking, imp_implementationWithBlock(touched))
        defer { method_setImplementation(isTracking, real) }

        let began = ContinuousClock.now
        for change in 1...180 {
            try await Task.sleep(until: began + .seconds(Double(change) / 60), clock: .continuous)
            slider.value = change == 180 ? 0.25 : 1 - Float(change) / 360
            slider.sendActions(for: .valueChanged)
        }
        XCTAssertGreaterThan(levels.count, 10, "the TV follows the thumb")
        // The finger lifts, and the picker closes at once.
        method_setImplementation(isTracking, real)
        slider.sendActions(for: .valueChanged)
        window.rootViewController = nil
        let took = began.duration(to: .now) / .seconds(1)
        try await waitUntil("the last value") { levels.last.map { abs($0 - 0.25) < 0.001 } == true }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThan(Double(levels.count), took * SiloControlReceiverPolicy.CommandBudget.perSecond)
        XCTAssertEqual(try XCTUnwrap(levels.last), 0.25, accuracy: 0.001)
        client.disconnect()
    }

    /// The launch on its way ends with the state that repeats its request,
    /// not with one of the channel before it.
    func testAChannelIsLaunchedAndMatchedByItsRequest() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in
            session.enqueue(tv.state(nil))
        }
        let connected = await client.connect(to: tv.target)
        XCTAssertTrue(connected)
        try await waitUntil("idle") { client.state != nil }
        XCTAssertEqual(client.takesChannels, true)
        XCTAssertFalse(client.hasRemotePlayback)

        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "ch-5", number: "5", name: "News")))
        try await waitUntil("the launch") { tv.channelLaunches.count == 1 }
        let launch = try XCTUnwrap(tv.channelLaunches.first)
        XCTAssertEqual(launch.channelId, "ch-5")
        XCTAssertEqual(tv.offers.last?.title, "5 News")
        XCTAssertEqual(client.pendingLaunch?.title, "News")

        tv.send(tv.channelState("before", requestId: nil))
        // The same channel, as an earlier request had opened it.
        tv.send(tv.channelState("ch-5", requestId: "earlier"))
        try await waitUntil("the earlier one") { client.state?.channel?.requestId == "earlier" }
        XCTAssertNotNil(client.pendingLaunch)
        tv.send(tv.channelState("ch-5", requestId: launch.requestId, isLoading: true))
        try await waitUntil("it loads") { client.pendingLaunch?.hasSeenTargetLoading == true }
        tv.send(tv.channelState("ch-5", requestId: launch.requestId))
        try await waitUntil("it plays") { client.pendingLaunch == nil }
        XCTAssertNil(client.state?.contentId)
        XCTAssertTrue(client.hasRemotePlayback, "A channel without a library item is not idle")

        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "ch-6", name: "Full")))
        XCTAssertNotNil(client.pendingLaunch)
        tv.send(.error(SiloControlErrorMessage(code: "stream_limit", message: "English")))
        try await waitUntil("it is refused") { client.pendingLaunch == nil }
        XCTAssertEqual(client.errorMessage, AppLanguage.string(.tvLiveRefusedLimitTitle))

        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "ch-7", name: "Back")))
        XCTAssertNotNil(client.pendingLaunch)
        tv.send(.handoffCancel(SiloControlHandoffCancel(
            requestId: try XCTUnwrap(tv.offers.last?.requestId), reason: "launch_timeout", message: nil)))
        try await waitUntil("the TV went back") { client.pendingLaunch == nil }
    }

    /// Back on the TV ends what the phone starts, for a title as for a channel.
    func testATitleThatTheTVCallsOffIsNoLongerOnItsWay() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        tv.playsTitles = false
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        await client.launchOnEngagedTV(.title(SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil)))
        XCTAssertEqual(client.pendingLaunch?.phase, .starting)
        let offer = try XCTUnwrap(tv.offers.last?.requestId)
        tv.send(.handoffCancel(SiloControlHandoffCancel(requestId: "earlier", reason: "controller_cancelled", message: nil)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(client.pendingLaunch, "That is about another one")
        tv.send(.handoffCancel(SiloControlHandoffCancel(requestId: offer, reason: "controller_cancelled", message: nil)))
        try await waitUntil("the TV went back") { client.pendingLaunch == nil }
        XCTAssertEqual(client.errorMessage, AppLanguage.string(.castRemoteErrorCancelledOnTv))
        XCTAssertTrue(client.isCancelledOnTV)
        XCTAssertTrue(client.hasActiveSession)
        // The launch had crossed it, and its answer says nothing new.
        tv.send(.error(SiloControlErrorMessage(code: "handoff_required", message: "Prepare the phone profile before playing.")))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(client.errorMessage, AppLanguage.string(.castRemoteErrorCancelledOnTv))
        try await waitUntil("it goes, though the TV says nothing more") { client.errorMessage == nil }

        // Of a launch that the TV only refuses, the phone says why.
        await client.launchOnEngagedTV(.title(SiloControlPlaybackRequest(
            contentId: "next", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil)))
        tv.send(.error(SiloControlErrorMessage(code: "handoff_required", message: "Prepare the phone profile before playing.")))
        try await waitUntil("says why") { client.errorMessage != nil }
        XCTAssertNil(client.pendingLaunch)
    }

    /// The TV was ready and is not any more, and the launch is not out yet.
    func testALaunchThatTheTVCallsOffBeforeItIsSentStaysHere() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        var stopping: CheckedContinuation<Void, Never>?, back: [String] = []
        client.stopChannelHere = {
            await withCheckedContinuation { stopping = $0 }
            return SiloControlStoppedChannel(channel: LiveTVChannel(id: "here", name: "Here"), isPaused: false, scope: .current)
        }
        var notice: LiveTVMessage?
        client.resumeChannelHere = { stopped, message in
            back.append(stopped.channel.id)
            notice = message
        }
        let launch = Task { await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "next", name: "Next"))) }
        try await waitUntil("the TV is ready") { stopping != nil }
        let offer = try XCTUnwrap(tv.offers.last?.requestId)
        tv.send(.handoffCancel(SiloControlHandoffCancel(requestId: offer, reason: "controller_cancelled", message: "English")))
        try await Task.sleep(for: .milliseconds(200))
        stopping?.resume()
        await launch.value
        XCTAssertNil(client.pendingLaunch)
        XCTAssertFalse(client.isConnecting)
        XCTAssertEqual(client.errorMessage, AppLanguage.string(.castRemoteErrorCancelledOnTv))
        XCTAssertEqual(notice.map { AppLanguage.string($0.title) }, client.errorMessage)
        XCTAssertEqual(back, ["here"])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tv.channelLaunches.count, 0)
        XCTAssertTrue(client.hasActiveSession)
    }

    /// The next press is not on its way yet when the TV refuses the one before,
    /// or when the viewer stops it all.
    func testWhatTheTVSaysOfOneChannelLeavesTheNextPressAlone() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "one", name: "One")))
        try await waitUntil("the first") { tv.channelLaunches.count == 1 }
        client.changeChannel(to: LiveTVChannel(id: "two", name: "Two"))
        tv.send(.error(SiloControlErrorMessage(code: "stream_limit", message: "English")))
        try await waitUntil("the second") { tv.channelLaunches.count == 2 }
        XCTAssertEqual(tv.channelLaunches.last?.channelId, "two")
        XCTAssertEqual(client.pendingLaunch?.channel?.id, "two")
        XCTAssertNil(client.errorMessage)

        // The TV's last word is still that it plays nothing.
        client.changeChannel(to: LiveTVChannel(id: "three", name: "Three"))
        client.send(.stop)
        try await waitUntil("the Stop") { tv.stops.count == 1 }
        XCTAssertNil(tv.stops.first?.sessionId, "The TV has left the viewing that it named last")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(tv.channelLaunches.count, 2, "The third never goes out")
        XCTAssertNil(client.pendingLaunch)
    }

    /// However a launch ends, a later Stop names what the TV says is on.
    func testAStopAfterARefusedLaunchNamesWhatPlays() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in
            session.enqueue(tv.channelState("before", requestId: nil))
        }
        _ = await client.connect(to: tv.target)
        try await waitUntil("plays") { client.state?.channel != nil }
        for (index, code) in ["player_not_ready", "launch_pending", "stream_limit", "cancelled"].enumerated() {
            await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "ch-\(index)", name: "Next")))
            try await waitUntil("launch \(index)") { tv.channelLaunches.count == index + 1 }
            if code == "cancelled" {
                let offer = try XCTUnwrap(tv.offers.last?.requestId)
                tv.send(.handoffCancel(SiloControlHandoffCancel(requestId: offer, reason: code, message: nil)))
            } else {
                tv.send(.error(SiloControlErrorMessage(code: code, message: "English")))
            }
            try await waitUntil(code) { client.pendingLaunch == nil }
            client.send(.stop)
            try await waitUntil("the Stop") { tv.stops.count == index + 1 }
            XCTAssertEqual(tv.stops.last?.sessionId, "viewing-before", code)
        }
    }

    /// The next press is still on its way when the TV answers the one before.
    func testAnyErrorOfAnEarlierLaunchLeavesTheNextPressAlone() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        for (index, code) in ["player_not_ready", "launch_pending", "unauthorized"].enumerated() {
            await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "one", name: "One")))
            try await waitUntil("the first") { tv.channelLaunches.count == 2 * index + 1 }
            client.changeChannel(to: LiveTVChannel(id: "two", name: "Two"))
            tv.send(.error(SiloControlErrorMessage(code: code, message: "English")))
            try await waitUntil("the second after \(code)") { tv.channelLaunches.count == 2 * index + 2 }
            XCTAssertEqual(tv.channelLaunches.last?.channelId, "two")
            XCTAssertNil(client.errorMessage)
            let request = try XCTUnwrap(tv.channelLaunches.last?.requestId)
            tv.send(tv.channelState("two", requestId: request))
            try await waitUntil("plays") { client.pendingLaunch == nil }
        }
    }

    /// The channel that stopped here for the TV comes back when the TV does not
    /// take the next one, and not when the viewer wanted something else since.
    func testAChannelComesBackHereWhenTheTVRefusesTheNextOne() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        client.stopChannelHere = {
            SiloControlStoppedChannel(channel: LiveTVChannel(id: "here", name: "Here"), isPaused: false, scope: .current)
        }
        var back: [String] = [], notice: LiveTVMessage?
        client.resumeChannelHere = { stopped, message in
            back.append(stopped.channel.id)
            notice = message
        }
        var launches = 0
        func launch() async throws {
            launches += 1
            await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "next", name: "Next")))
            try await waitUntil("launch \(launches)") { tv.channelLaunches.count == launches }
        }
        let refusal = SiloControlMessage.error(SiloControlErrorMessage(code: "stream_limit", message: "English"))

        try await launch()
        tv.send(refusal)
        try await waitUntil("back") { back == ["here"] }
        XCTAssertEqual(notice.map { AppLanguage.string($0.title) }, AppLanguage.string(.tvLiveRefusedLimitTitle))
        XCTAssertFalse(client.isShowingRemoteControl, "The small player is under it")

        try await launch()
        client.send(.stop)
        tv.send(refusal)
        try await waitUntil("refused") { client.errorMessage != nil }
        XCTAssertEqual(back, ["here"], "The viewer stopped it all")

        try await launch()
        client.playsSomethingHere = { true }
        tv.send(refusal)
        try await waitUntil("refused") { client.pendingLaunch == nil }
        XCTAssertEqual(back, ["here"], "A film plays here now")
        client.playsSomethingHere = { false }

        try await launch()
        tv.send(tv.channelState("next", requestId: tv.channelLaunches.last?.requestId))
        try await waitUntil("plays") { client.pendingLaunch == nil }
        tv.send(refusal)
        try await waitUntil("says so") { client.errorMessage != nil }
        XCTAssertEqual(back, ["here"], "The TV took it")
    }

    /// By the time the TV can take it, someone else uses this phone.
    func testAPickIsOnlyCarriedOutForWhoeverMadeIt() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn, helloAfter: .milliseconds(600)) { tv, session in
            session.enqueue(tv.state(nil))
        }
        _ = await client.connect(to: tv.target)
        let pick = client.pickForEngagedTV()
        let waiting = Task { await client.channelSupport(for: pick) }
        try await Task.sleep(for: .milliseconds(100))
        await TokenStore.shared.setProfileId("other")
        let support = await waiting.value
        XCTAssertNil(support)
        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "one", name: "One")), pick: pick)
        client.changeChannel(to: LiveTVChannel(id: "two", name: "Two"))
        await TokenStore.shared.setProfileId("profile")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(tv.offers.count, 0)
        XCTAssertNil(client.pendingLaunch)
        XCTAssertNil(client.errorMessage)
    }

    /// A TV that says nothing, and one that leaves before it says anything, over
    /// and over. Neither answers whether it plays channels.
    func testATVThatDoesNotAnswerIsReportedAndPlaysNothingHere() async throws {
        for leaves in [false, true] {
            let client = SiloControlClient()
            defer { client.disconnect() }
            let tv = try await FakeTV.start("tv", serverId: serverId, helloAfter: .seconds(60)) { _, _ in }
            _ = await client.connect(to: tv.target)
            let dropping = Task {
                while leaves, !Task.isCancelled {
                    await tv.drop()
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            let pick = SiloControlPick(scope: .current, tvId: "tv", endedSessions: 0, deadline: .now + .seconds(2))
            let began = ContinuousClock.now
            let support = await client.channelSupport(for: pick)
            dropping.cancel()
            XCTAssertNil(support)
            XCTAssertLessThan(began.duration(to: .now), .seconds(3))
            XCTAssertNotNil(client.errorMessage)
            XCTAssertTrue(client.isShowingRemoteControl)
        }
    }

    /// A channel that plays on this phone goes on until the TV is ready for it,
    /// and a launch ends with its connection.
    func testALaunchEndsWithItsConnectionAndThePhonesChannelPlaysOn() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        var stops = 0
        client.stopChannelHere = { stops += 1; return nil }
        let silent = try await FakeTV.start("silent", serverId: serverId) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: silent.target)
        try await waitUntil("idle") { client.state != nil }
        let launch = Task { await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "one", name: "One"))) }
        try await waitUntil("the offer") { !silent.offers.isEmpty }
        XCTAssertNotNil(client.pendingLaunch)
        await silent.drop()
        try await waitUntil("it ends") { client.pendingLaunch == nil }
        try await waitUntil("back") { silent.connections == 2 && client.hasActiveSession }
        _ = await launch.value
        XCTAssertNil(client.pendingLaunch)
        XCTAssertEqual(stops, 0)
        client.disconnect()

        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        try await waitUntil("idle") { client.state != nil }
        client.stopChannelHere = {
            stops += 1
            XCTAssertEqual(tv.channelLaunches.count, 0, "The TV may need the stream")
            return nil
        }
        await client.launchOnEngagedTV(.channel(LiveTVChannel(id: "one", name: "One")))
        try await waitUntil("the launch") { tv.channelLaunches.count == 1 }
        XCTAssertEqual(stops, 1)
    }

    /// What a TV can do is known with its hello, for each connection anew.
    func testATVSaysWhetherItPlaysChannels() async throws {
        for (features, plays) in [([SiloControlFeature.multiController], false), (FakeTV.allFeatures, true)] {
            let client = SiloControlClient()
            defer { client.disconnect() }
            let tv = try await FakeTV.start("tv", serverId: serverId, features: features, helloAfter: .milliseconds(400)) { tv, session in
                session.enqueue(tv.state(nil))
            }
            _ = await client.connect(to: tv.target)
            XCTAssertNil(client.takesChannels)
            let support = await client.channelSupport(for: client.pickForEngagedTV())
            XCTAssertEqual(support, plays)
            XCTAssertEqual(client.takesChannels, plays)

            // The app there is another version when the connection is back.
            tv.features = plays ? [SiloControlFeature.multiController] : FakeTV.allFeatures
            await tv.drop()
            try await waitUntil("dropped") { client.takesChannels == nil }
            let later = await client.channelSupport(for: client.pickForEngagedTV())
            XCTAssertEqual(later, !plays)
            XCTAssertEqual(tv.connections, 2)
            let pick = client.pickForEngagedTV()
            client.disconnect()
            let gone = await client.channelSupport(for: pick)
            XCTAssertNil(gone)
        }
    }

    func testEverySeekStaysInTheChannelsWindow() async throws {
        let client = SiloControlClient()
        defer { client.disconnect() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .isSignedIn) { tv, session in
            session.enqueue(tv.channelState("one", requestId: nil, window: 100...200))
        }
        _ = await client.connect(to: tv.target)
        try await waitUntil("plays") { client.state?.channel != nil }
        client.seekOptimistic(to: 20)
        client.seekOptimistic(to: 900)
        func sought() -> [Double] { tv.received.compactMap { if case .control(let command) = $0 { command.seconds } else { nil } } }
        try await waitUntil("both") { sought().count == 2 }
        XCTAssertEqual(sought(), [100, 200])
    }

    private let request = SiloControlPlaybackRequest(
        contentId: "title", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil,
        startFromBeginning: true, resumePosition: nil)

    /// What the phone asked the server about signing a TV in.
    private var signIns: [String] { server.requestLines().filter { $0.contains("/auth/device") } }

    /// A phone that controls the TV "old", which plays something.
    private func controlled() async throws -> (SiloControlClient, FakeTV) {
        let client = SiloControlClient()
        let old = try await FakeTV.start("old", serverId: serverId) { tv, session in session.enqueue(tv.state("before")) }
        let connected = await client.connect(to: old.target)
        XCTAssertTrue(connected)
        try await waitUntil("controls the old TV") { client.state?.sessionId == "before" }
        return (client, old)
    }

    /// Play sends its offer to one TV, and the other never got anything but
    /// greetings.
    private func expectPlay(from client: SiloControlClient, reaches tv: FakeTV, not other: FakeTV, _ name: String) async throws {
        XCTAssertEqual(remembered, tv.id, name)
        let play = Task { [request] in await client.launchOnEngagedTV(request) }
        defer { play.cancel() }
        try await waitUntil("\(name): the offer") { tv.received.contains { if case .handoffOffer = $0 { true } else { false } } }
        XCTAssertFalse(other.received.contains(where: \.isMoreThanAHello), name)
    }

    /// The TV that a later launch of the app would go back to.
    private var remembered: String? {
        UserDefaults.standard.data(forKey: "silocontrol.lastTarget")
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["id"] as? String
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private extension SiloControlMessage {
    var isMoreThanAHello: Bool {
        switch self {
        case .hello, .ping, .pong, .close, .presence: false
        default: true
        }
    }

    var isApprovalOrLaunch: Bool {
        switch self {
        case .handoffApproved, .launch: true
        default: false
        }
    }
}

/// A listener on the loopback interface that speaks a TV's side.
@MainActor
private final class FakeTV {
    typealias Answer = @MainActor (FakeTV, SiloControlSession) async -> Void
    /// What it says to an offer: that it has the profile already, or that it
    /// needs a sign-in, and is ready once that is approved.
    enum SignIn { case isSignedIn, asks }

    let id: String
    let target: SiloControlTarget
    private(set) var received: [SiloControlMessage] = []
    private(set) var connections = 0
    private var sessions: [SiloControlSession] = []
    private let listener: NWListener
    private let signIn: SignIn?
    private let answer: Answer
    /// What it says it can do from its next connection on, and how soon.
    var features: [String]
    var helloAfter: Duration
    /// A title that is launched plays at once.
    var playsTitles = true
    static let allFeatures = [SiloControlFeature.multiController, SiloControlFeature.presence, SiloControlFeature.handoffApproved,
                              SiloControlFeature.resumeToken, SiloControlFeature.liveTV, SiloControlFeature.commandReceipt]

    var offers: [SiloControlHandoffOffer] {
        received.compactMap { if case .handoffOffer(let offer) = $0 { offer } else { nil } }
    }

    var stops: [SiloControlCommand] {
        received.compactMap { if case .control(let command) = $0, command.name == .stop { command } else { nil } }
    }

    var channelLaunches: [SiloControlChannelLaunch] {
        received.compactMap { if case .launchChannel(let launch) = $0 { launch } else { nil } }
    }

    func send(_ message: SiloControlMessage) {
        for session in sessions { session.enqueue(message) }
    }

    func channelState(_ id: String, requestId: String?, isLoading: Bool = false, window: ClosedRange<Double>? = nil) -> SiloControlMessage {
        guard case .state(var state) = state("viewing-\(id)") else { preconditionFailure() }
        state.contentId = nil
        state.isPlaying = !isLoading
        state.isLoading = isLoading
        state.channel = SiloControlChannelState(
            id: id, kind: SiloControlChannelState.Kind.live, canPause: true, seekStart: window?.lowerBound,
            livePosition: window?.upperBound, requestId: requestId
        )
        return .state(state)
    }

    private init(id: String, serverId: String, listener: NWListener, port: NWEndpoint.Port, signIn: SignIn?,
                 features: [String], helloAfter: Duration, answer: @escaping Answer) {
        self.features = features
        self.helloAfter = helloAfter
        self.id = id
        self.listener = listener
        self.signIn = signIn
        self.answer = answer
        target = SiloControlTarget(id: id, name: id, endpoint: .hostPort(host: "127.0.0.1", port: port), serverId: serverId,
                                   serverName: nil, protocolVersion: 2, isPlaying: true)
    }

    deinit { listener.cancel() }

    /// `answer` runs once the phone has said hello.
    static func start(_ id: String, serverId: String, signIn: SignIn? = nil, features: [String] = allFeatures,
                      helloAfter: Duration = .zero, answer: @escaping Answer) async throws -> FakeTV {
        let parameters = SiloControlSession.tlsParameters()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (incoming, sink) = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { sink.yield($0) }
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.resume(returning: listener.port!)
                case .failed(let error): continuation.resume(throwing: error)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: .main)
        }
        let tv = FakeTV(id: id, serverId: serverId, listener: listener, port: port, signIn: signIn,
                        features: features, helloAfter: helloAfter, answer: answer)
        Task { [weak tv] in for await connection in incoming { tv?.accept(connection) } }
        return tv
    }

    /// The connection breaks. The TV is still there.
    func drop() async {
        for session in sessions { await session.close() }
    }

    func vanish() async {
        listener.cancel()
        await drop()
    }

    private func ready(for offer: SiloControlHandoffOffer, reused: Bool) -> SiloControlMessage {
        .handoffReady(SiloControlHandoffReady(
            requestId: offer.requestId, serverId: offer.serverId, profileId: offer.profileId,
            sessionExpiresAt: "2099-01-01T00:00:00Z", reused: reused, resumeToken: "token-\(offers.count)"))
    }

    func state(_ session: String?, content: String = "playing") -> SiloControlMessage {
        .state(SiloControlPlaybackState(
            contentId: session == nil ? nil : content, sessionId: session, title: "Playing", subtitle: nil, isPlaying: true,
            isLoading: false, isBuffering: false, currentTime: 10, duration: 100, audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil, qualityOptions: [], activeQualityId: "auto",
            isQualitySwitching: false, playbackSpeed: 1, videoGravity: "fit", hdrEnabled: false, supportsVideoGravity: true,
            volume: 1, isMuted: false, hasNextEpisode: false, nextEpisodeTitle: nil, error: nil))
    }

    private func accept(_ connection: NWConnection) {
        connections += 1
        let session = SiloControlSession(connection: connection)
        sessions.append(session)
        Task {
            let inbound = await session.open()
            if helloAfter > .zero { try? await Task.sleep(for: helloAfter) }
            session.enqueue(.hello(SiloControlHello(
                role: .tv, deviceName: id, deviceId: id, serverId: target.serverId, serverName: nil,
                supportedVersions: SiloControlProtocol.supportedVersions, features: features)))
            do {
                for try await message in inbound {
                    received.append(message)
                    switch message {
                    case .hello: Task { await answer(self, session) }
                    case .ping: session.enqueue(.pong)
                    case .control(let command):
                        guard features.contains(SiloControlFeature.commandReceipt), let id = command.commandId else { break }
                        session.enqueue(.commandReceipt(SiloControlCommandReceipt(commandId: id, accepted: true)))
                    case .handoffOffer(let offer) where signIn == .isSignedIn || signIn != nil && offer.resumeToken != nil:
                        session.enqueue(ready(for: offer, reused: true))
                    case .handoffOffer(let offer) where signIn == .asks:
                        session.enqueue(.handoffChallenge(SiloControlHandoffChallenge(
                            requestId: offer.requestId, userCode: "4821-7730", matchCode: "MATCH", expiresAt: "2099-01-01T00:00:00Z")))
                    case .launch(let launch) where playsTitles: session.enqueue(state("launched", content: launch.playback.contentId))
                    case .handoffApproved:
                        if let offer = offers.last { session.enqueue(ready(for: offer, reused: false)) }
                    default: break
                    }
                }
            } catch {}
        }
    }
}
#endif
