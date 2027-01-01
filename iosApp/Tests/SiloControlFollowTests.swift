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
    /// Why it refuses to approve, in the tests about codes.
    private var refusal = ""

    override func setUp() async throws {
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        let prior = ServerRegistry.shared.activeServerId, serverId = serverId
        addTeardownBlock { @MainActor in
            UserDefaults.standard.removeObject(forKey: "silocontrol.lastTarget")
            if let prior, ServerRegistry.shared.entry(with: prior) != nil { _ = await ServerRegistry.shared.switchTo(serverId: prior) }
            _ = await ServerRegistry.shared.remove(serverId: serverId)
        }
        // Answers the lookup and the decision.
        refusal = name.contains("CodeStep") ? "recent_second_factor_required" : "second_factor_unavailable"
        let asks = name.contains("Code")
        server = try LoopbackHTTPListener(status: 200, body: Data("""
        {"status":"approved","user_code":"4821-7730","match_code":"MATCH","device_name":"TV","device_platform":"tvos",
         "ip_address_hint":"","client_purpose":"remote_playback","temporary":true}
        """.utf8), headers: ["Content-Type": "application/json"], except: asks ? ["/approve-handoff": (403, Data("""
        {"type":"problems/\(refusal)","title":"t","status":403,"detail":"d","second_factor":{"methods":["totp"]}}
        """.utf8))] : [:], silentFor: name.contains("SlowServer") ? "/auth/device/deny" : nil)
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

    /// The connection breaks while the code is asked: the step closes, and the
    /// phone says so instead of preparing for ever.
    func testALaunchLostDuringItsCodeStepIsOver() async throws {
        let client = SiloControlClient()
        var step: SecondFactorStep?
        client.secondFactor = SecondFactorGuard { step = $0; return await $0.result() }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .asks) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        let launching = Task { await client.launchOnEngagedTV(self.request) }
        try await waitUntil("the code step") { step != nil }
        await tv.drop()
        try await waitUntil("the step closes") { step?.isOpen == false }
        XCTAssertNil(client.pendingLaunch)
        await launching.value
        try await waitUntil("says so once connected again") {
            client.hasActiveSession && !client.isReconnecting && client.errorMessage == AppLanguage.string(.castRemoteErrorLostTv)
        }
        XCTAssertNil(client.pendingLaunch)
        XCTAssertFalse(tv.received.contains(where: \.isApprovalOrLaunch))
        client.disconnect()
    }

    /// The person closes the code step, and the server is slow to take back
    /// the TV's request: Play works again at once.
    func testPlayWorksRightAfterAClosedCodeStepOnASlowServer() async throws {
        let client = SiloControlClient()
        client.secondFactor = SecondFactorGuard { step in
            step.leave()
            return await step.result()
        }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .asks) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        for plays in 1...2 {
            let launching = Task { await client.launchOnEngagedTV(self.request) }
            let began = ContinuousClock.now
            try await waitUntil("the request is taken back") { signIns.filter { $0.contains("/deny") }.count == plays }
            try await waitUntil("the launch is over") { client.pendingLaunch == nil && client.errorMessage != nil }
            XCTAssertLessThan(began.duration(to: .now), .seconds(8), "it waited for the server")
            await launching.value
            XCTAssertEqual(client.errorMessage, AppLanguage.string(.signInTwoStepFreshCanceled))
            XCTAssertTrue(client.hasActiveSession)
            XCTAssertEqual(tv.offers.count, plays)
        }
        client.disconnect()
    }

    /// The server can't check codes for this account: that ends the launch,
    /// not the connection.
    func testARefusedCodeKeepsTheTV() async throws {
        let client = SiloControlClient()
        client.secondFactor = SecondFactorGuard { _ in .left }
        let tv = try await FakeTV.start("tv", serverId: serverId, signIn: .asks) { tv, session in session.enqueue(tv.state(nil)) }
        _ = await client.connect(to: tv.target)
        await client.launchOnEngagedTV(request)
        XCTAssertEqual(client.errorMessage, AppLanguage.string(.errorSecondFactorUnavailable))
        XCTAssertTrue(client.hasActiveSession)
        XCTAssertNil(client.pendingLaunch)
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

    var offers: [SiloControlHandoffOffer] {
        received.compactMap { if case .handoffOffer(let offer) = $0 { offer } else { nil } }
    }

    private init(id: String, serverId: String, listener: NWListener, port: NWEndpoint.Port, signIn: SignIn?,
                 answer: @escaping Answer) {
        self.id = id
        self.listener = listener
        self.signIn = signIn
        self.answer = answer
        target = SiloControlTarget(id: id, name: id, endpoint: .hostPort(host: "127.0.0.1", port: port), serverId: serverId,
                                   serverName: nil, protocolVersion: 2, isPlaying: true)
    }

    deinit { listener.cancel() }

    /// `answer` runs once the phone has said hello.
    static func start(_ id: String, serverId: String, signIn: SignIn? = nil, answer: @escaping Answer) async throws -> FakeTV {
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
        let tv = FakeTV(id: id, serverId: serverId, listener: listener, port: port, signIn: signIn, answer: answer)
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
            session.enqueue(.hello(SiloControlHello(
                role: .tv, deviceName: id, deviceId: id, serverId: target.serverId, serverName: nil,
                supportedVersions: SiloControlProtocol.supportedVersions,
                features: [SiloControlFeature.multiController, SiloControlFeature.presence, SiloControlFeature.handoffApproved,
                           SiloControlFeature.resumeToken])))
            do {
                for try await message in inbound {
                    received.append(message)
                    switch message {
                    case .hello: Task { await answer(self, session) }
                    case .ping: session.enqueue(.pong)
                    case .handoffOffer(let offer) where signIn == .isSignedIn || signIn != nil && offer.resumeToken != nil:
                        session.enqueue(ready(for: offer, reused: true))
                    case .handoffOffer(let offer) where signIn == .asks:
                        session.enqueue(.handoffChallenge(SiloControlHandoffChallenge(
                            requestId: offer.requestId, userCode: "4821-7730", matchCode: "MATCH", expiresAt: "2099-01-01T00:00:00Z")))
                    case .launch(let launch): session.enqueue(state("launched", content: launch.playback.contentId))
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
