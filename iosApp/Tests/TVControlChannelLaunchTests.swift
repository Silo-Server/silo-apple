#if os(tvOS)
import Network
import XCTest
@testable import Silo

/// Phones launch channels on this TV, over connections like theirs, and get the
/// frames that end a launch.
@MainActor
final class TVControlChannelLaunchTests: XCTestCase {
    private let clock = LiveTVManualScheduler()
    private let picture = LiveTVPictureStub()
    private let receiver = TVControlReceiver.shared
    private let serverURL = "http://127.0.0.1:9"
    private var serverId: String { ServerRegistry.serverId(for: ServerRegistry.normalize(url: serverURL)) }
    private var stream: LiveTVStreamPlayer { receiver.channels.stream }
    private var listener: NWListener!
    private var router: AppRouter!

    override func setUp() async throws {
        let registry = ServerRegistry.shared, prior = registry.activeServerId, serverId = serverId
        XCTAssertNotNil(registry.addOrUpdate(ServerEntry(id: serverId, url: serverURL, fetchedName: "Test", lastUsedAt: Date())))
        let switched = await registry.switchTo(serverId: serverId)
        XCTAssertTrue(switched)
        _ = await TokenStore.shared.saveTokens(accessToken: "access", refreshToken: "refresh")
        await TokenStore.shared.setProfileId("ada")
        listener = try NWListener(using: {
            let parameters = SiloControlSession.tlsParameters()
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            return parameters
        }())
        listener.newConnectionHandler = { connection in Task { @MainActor in await TVControlReceiver.shared.accept(connection) } }
        let listener = listener!
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                ready.resume()
            }
            listener.start(queue: .main)
        }
        addTeardownBlock { @MainActor [receiver] in
            receiver.stop()
            receiver.channels.reset()
            receiver.channels = .shared
            listener.cancel()
            if let prior, registry.entry(with: prior) != nil { _ = await registry.switchTo(serverId: prior) }
            _ = await registry.remove(serverId: serverId)
        }
    }

    private func install(full: Set<String> = [], missing: Set<String> = [],
                         find: @escaping @MainActor @Sendable (String) async -> Void = { _ in }) {
        let player = LiveTVFixtures.player(picture, clock: clock, full: full)
        receiver.channels = LiveTVFixtures.quietStore(clock: clock, missing: missing, stream: player, find: find)
        receiver.followChannel()
    }

    /// One phone. It says hello, and is ready under the TV's own profile.
    @MainActor
    private final class Phone {
        let session: SiloControlSession
        private(set) var received: [SiloControlMessage] = []
        init(port: NWEndpoint.Port) { session = SiloControlSession(endpoint: .hostPort(host: "127.0.0.1", port: port)) }

        func open(_ name: String, serverId: String) async throws {
            let inbound = await session.open()
            Task { [weak self] in
                do { for try await message in inbound { self?.received.append(message) } } catch {}
            }
            try await session.send(.hello(SiloControlHello(
                role: .phone, deviceName: name, deviceId: name, serverId: serverId, serverName: nil,
                supportedVersions: SiloControlProtocol.supportedVersions, features: SiloControlFeature.phoneFeatures + [SiloControlFeature.liveTV])))
        }

        var errors: [String] { received.compactMap { if case .error(let error) = $0 { error.code } else { nil } } }
        var cancels: [SiloControlHandoffCancel] { received.compactMap { if case .handoffCancel(let cancel) = $0 { cancel } else { nil } } }
        var readies: [String] { received.compactMap { if case .handoffReady(let ready) = $0 { ready.requestId } else { nil } } }
        /// The launches that a state has reported as playing.
        var started: [String] {
            received.compactMap {
                guard case .state(let state) = $0, !state.isLoading, state.error == nil else { return nil }
                return state.channel?.requestId
            }
        }
    }

    private func phone(_ name: String) async throws -> Phone {
        let phone = Phone(port: try XCTUnwrap(listener.port))
        try await phone.open(name, serverId: serverId)
        try await waitUntil("\(name) is in") { phone.received.contains { if case .state = $0 { true } else { false } } }
        return phone
    }

    private func offer(_ phone: Phone, _ id: String) {
        phone.session.enqueue(.handoffOffer(SiloControlHandoffOffer(
            requestId: id, serverId: serverId, serverURL: serverURL, serverName: nil, profileId: "ada", profileName: nil)))
    }

    private func launch(_ channel: String, from phone: Phone) async throws {
        offer(phone, "offer-\(channel)")
        try await waitUntil("ready for \(channel)") { phone.readies.contains("offer-\(channel)") }
        phone.session.enqueue(.launchChannel(SiloControlChannelLaunch(serverId: serverId, channelId: channel, requestId: "launch-\(channel)")))
    }

    private func waitUntil(_ what: String, _ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), "Timed out: \(what)", file: file, line: line)
    }

    /// `channel` opens and shows its picture on the screen.
    private func play(_ channel: String, from phone: Phone) async throws {
        try await launch(channel, from: phone)
        try await waitUntil("\(channel) opens") { self.stream.channel?.id == channel && self.stream.isOpen }
        picture.show()
        stream.coverAppeared()
        try await waitUntil("\(channel) plays") { phone.started.contains("launch-\(channel)") }
    }

    func testALaunchSucceedsOnceItsPictureIsOnTheScreen() async throws {
        install()
        let phone = try await self.phone("phone")
        try await launch("one", from: phone)
        try await waitUntil("opens") { self.stream.isOpen }
        picture.show()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(phone.started, [], "A dialog still covers it")
        stream.coverAppeared()
        try await waitUntil("plays") { phone.started.contains("launch-one") }
        XCTAssertEqual(phone.errors, [])
    }

    func testARefusedLaunchSaysWhyAndGoesBack() async throws {
        install(full: ["full"], missing: ["gone"])
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        let first = try XCTUnwrap(stream.viewing)

        try await launch("gone", from: phone)
        try await waitUntil("says so") { phone.errors == ["channel_unavailable"] }
        XCTAssertEqual(stream.viewing, first, "What plays is left alone")

        try await launch("full", from: phone)
        try await waitUntil("tries") { self.stream.viewing?.channelID == "full" }
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil("says so") { phone.errors == ["channel_unavailable", "stream_limit"] }
        try await waitUntil("goes back") { self.stream.viewing == first }
        XCTAssertEqual(phone.cancels.count, 0)
    }

    /// Channel up, twice. The first is given up at once, not only when the
    /// second is found.
    func testANewerChannelOfTheSamePhoneRetiresTheOneThatOpens() async throws {
        var finding: [String: CheckedContinuation<Void, Never>] = [:]
        install(missing: ["gone"], find: { id in if id == "gone" { await withCheckedContinuation { finding[id] = $0 } } })
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        let first = try XCTUnwrap(stream.viewing)
        try await launch("two", from: phone)
        try await waitUntil("the second opens") { self.stream.viewing?.channelID == "two" }
        try await launch("gone", from: phone)
        try await waitUntil("looks for the third") { finding["gone"] != nil }
        clock.advance(by: LiveTVStreamController.settle)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(stream.isOpen, "The second never comes up")
        finding["gone"]?.resume()
        try await waitUntil("says so") { phone.errors == ["channel_unavailable"] }
        try await waitUntil("back at the first") { self.stream.viewing == first }
        XCTAssertEqual(phone.cancels.count, 0, "Nothing is said of the second")
    }

    func testNobodyElseDisplacesAChannelThatOpens() async throws {
        install()
        let phone = try await self.phone("phone"), other = try await self.phone("other")
        try await launch("one", from: phone)
        try await waitUntil("opens") { self.stream.isOpen }
        offer(other, "offer-other")
        try await waitUntil("refused") { other.cancels.map(\.reason) == ["launch_pending"] }
        phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
        try await waitUntil("refused") { phone.errors == ["launch_pending"] }
        XCTAssertEqual(stream.channel?.id, "one")
        picture.show()
        stream.coverAppeared()
        try await waitUntil("plays") { phone.started.contains("launch-one") }
    }

    /// Both while it is looked up, and while it opens.
    func testALaunchEndsWithItsPhoneAndWhatPlayedGoesOn() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        let first = try XCTUnwrap(stream.viewing)
        try await launch("slow", from: phone)
        try await waitUntil("looks") { finding != nil }
        await phone.session.close()
        try await Task.sleep(for: .milliseconds(300))
        finding?.resume()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stream.viewing, first)

        let again = try await self.phone("phone")
        try await launch("two", from: again)
        try await waitUntil("opens") { self.stream.viewing?.channelID == "two" }
        await again.session.close()
        try await waitUntil("back at the first") { self.stream.viewing == first }
    }

    /// Without a borrowed login nothing else would tell the two apart.
    func testALaunchEndsWhenTheTVChangesItsOwnProfile() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { _ in await withCheckedContinuation { finding = $0 } })
        let phone = try await self.phone("phone")
        try await launch("one", from: phone)
        try await waitUntil("looks") { finding != nil }
        await TokenStore.shared.setProfileId("bruno")
        finding?.resume()
        try await waitUntil("says so") { phone.errors == ["channel_unavailable"] }
        XCTAssertNil(stream.channel)
    }

    /// What a phone's profile sets on its channel is not this TV's.
    func testNothingIsSavedOnABorrowedLogin() throws {
        let suite = "Borrowed.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlayerSettings(defaults: defaults, scopeIdentifier: { nil })
        settings.setVideoGravity(.fit)
        settings.setBorrowed(true)
        settings.setVideoGravity(.fill)
        settings.setSubtitleSyncMs(500)
        XCTAssertEqual(settings.videoGravity, .fill)
        XCTAssertEqual(PlayerSettings(defaults: defaults, scopeIdentifier: { nil }).videoGravity, .fit)
        settings.setBorrowed(false)
        XCTAssertEqual(settings.videoGravity, .fit)
        XCTAssertEqual(settings.subtitleSyncMs, 0)
    }
}
#endif
