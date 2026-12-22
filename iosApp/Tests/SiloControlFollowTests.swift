#if os(iOS)
import Network
import XCTest
@testable import Silo

/// The phone's Remote goes along when playback moves to another TV. Anything on
/// the network can claim to be that TV, and a Play gives a TV a sign-in.
@MainActor
final class SiloControlFollowTests: XCTestCase {
    private static let moved = "moved-session"
    private let serverId = "follow-test-\(UUID().uuidString.lowercased())"

    override func setUp() async throws {
        _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
        let prior = ServerRegistry.shared.activeServerId, serverId = serverId
        addTeardownBlock { @MainActor in
            UserDefaults.standard.removeObject(forKey: "silocontrol.lastTarget")
            if let prior, ServerRegistry.shared.entry(with: prior) != nil { _ = await ServerRegistry.shared.switchTo(serverId: prior) }
            _ = await ServerRegistry.shared.remove(serverId: serverId)
        }
        XCTAssertNotNil(ServerRegistry.shared.addOrUpdate(
            ServerEntry(id: serverId, url: "https://\(serverId).example", fetchedName: "Follow", lastUsedAt: Date())))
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
        try await waitUntil("told both") {
            old.received.contains { if case .close = $0 { true } else { false } }
                && other.received.contains(.presence(SiloControlPresence(passive: false)))
        }
        XCTAssertEqual(other.connections, 1, "the one that confirmed")
        try await expectPlay(from: client, reaches: other, not: old, "after the move")
        client.disconnect()
    }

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
        let play = Task {
            await client.launchOnEngagedTV(SiloControlPlaybackRequest(
                contentId: "title", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil,
                startFromBeginning: true, resumePosition: nil))
        }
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
}

/// A listener on the loopback interface that speaks a TV's side.
@MainActor
private final class FakeTV {
    typealias Answer = @MainActor (FakeTV, SiloControlSession) async -> Void

    let id: String
    let target: SiloControlTarget
    private(set) var received: [SiloControlMessage] = []
    private(set) var connections = 0
    private let listener: NWListener
    private let answer: Answer

    private init(id: String, serverId: String, listener: NWListener, port: NWEndpoint.Port, answer: @escaping Answer) {
        self.id = id
        self.listener = listener
        self.answer = answer
        target = SiloControlTarget(id: id, name: id, endpoint: .hostPort(host: "127.0.0.1", port: port), serverId: serverId,
                                   serverName: nil, protocolVersion: 2, isPlaying: true)
    }

    deinit { listener.cancel() }

    /// `answer` runs once the phone has said hello.
    static func start(_ id: String, serverId: String, answer: @escaping Answer) async throws -> FakeTV {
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
        let tv = FakeTV(id: id, serverId: serverId, listener: listener, port: port, answer: answer)
        Task { [weak tv] in for await connection in incoming { tv?.accept(connection) } }
        return tv
    }

    func state(_ session: String?) -> SiloControlMessage {
        .state(SiloControlPlaybackState(
            contentId: session == nil ? nil : "playing", sessionId: session, title: "Playing", subtitle: nil, isPlaying: true,
            isLoading: false, isBuffering: false, currentTime: 10, duration: 100, audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil, qualityOptions: [], activeQualityId: "auto",
            isQualitySwitching: false, playbackSpeed: 1, videoGravity: "fit", hdrEnabled: false, supportsVideoGravity: true,
            volume: 1, isMuted: false, hasNextEpisode: false, nextEpisodeTitle: nil, error: nil))
    }

    private func accept(_ connection: NWConnection) {
        connections += 1
        let session = SiloControlSession(connection: connection)
        Task {
            let inbound = await session.open()
            session.enqueue(.hello(SiloControlHello(
                role: .tv, deviceName: id, deviceId: id, serverId: target.serverId, serverName: nil,
                supportedVersions: SiloControlProtocol.supportedVersions,
                features: [SiloControlFeature.multiController, SiloControlFeature.presence])))
            do {
                for try await message in inbound {
                    received.append(message)
                    switch message {
                    case .hello: Task { await answer(self, session) }
                    case .ping: session.enqueue(.pong)
                    default: break
                    }
                }
            } catch {}
        }
    }
}
#endif
