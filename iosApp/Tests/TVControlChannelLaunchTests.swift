#if os(tvOS)
import Network
import SwiftUI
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
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                let result: Result<Void, Error>
                switch state {
                case .ready: result = .success(())
                case .failed(let error), .waiting(let error): result = .failure(error)
                case .cancelled: result = .failure(CancellationError())
                default: return
                }
                listener.stateUpdateHandler = nil
                ready.resume(with: result)
            }
            listener.start(queue: .main)
        }
        addTeardownBlock { @MainActor [receiver] in
            receiver.stop()
            receiver.channels.reset()
            receiver.channels = .shared
            receiver.router = nil
            listener.cancel()
            if let prior, registry.entry(with: prior) != nil { _ = await registry.switchTo(serverId: prior) }
            _ = await registry.remove(serverId: serverId)
        }
    }

    private func install(full: Set<String> = [], missing: Set<String> = [], silent: Set<String> = [],
                         find: @escaping @MainActor @Sendable (String) async -> Void = { _ in },
                         stop: @escaping @MainActor @Sendable (String) async -> Void = { _ in }) {
        let player = LiveTVFixtures.player(picture, clock: clock, full: full, silent: silent, stop: stop)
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
        var closes: [String?] { received.compactMap { if case .close(let reason) = $0 { .some(reason) } else { nil } } }
        var readies: [String] { received.compactMap { if case .handoffReady(let ready) = $0 { ready.requestId } else { nil } } }
        /// What lets it go on with a login it lent, on a new connection.
        var resumeToken: String? { received.reversed().lazy.compactMap { if case .handoffReady(let ready) = $0 { ready.resumeToken } else { nil } }.first }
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

    private func offer(_ phone: Phone, _ id: String, profile: String = "ada", resumeToken: String? = nil, replacing: String? = nil) {
        phone.session.enqueue(.handoffOffer(SiloControlHandoffOffer(
            requestId: id, serverId: serverId, serverURL: serverURL, serverName: nil, profileId: profile, profileName: nil,
            resumeToken: resumeToken, replaceConfirmed: replacing == nil ? nil : true, replacingContentId: replacing)))
    }

    /// Offers to lend `profile` to the TV, up to the phone's approval.
    private func ask(_ profile: String, _ id: String, from phone: Phone, replacing: String? = nil) async throws {
        offer(phone, id, profile: profile, replacing: replacing)
        try await waitUntil("asks for \(profile)") {
            phone.received.contains { if case .handoffChallenge(let ask) = $0 { ask.requestId == id } else { false } }
        }
    }

    /// Lends `profile` to the TV. The server approves it at once.
    private func lend(_ profile: String, _ id: String, from phone: Phone) async throws {
        try await ask(profile, id, from: phone)
        phone.session.enqueue(.handoffApproved(SiloControlHandoffApproved(requestId: id)))
        try await waitUntil("lent") { phone.readies.contains(id) }
    }

    private func launch(_ channel: String, from phone: Phone) async throws {
        offer(phone, "offer-\(channel)")
        try await waitUntil("ready for \(channel)") { phone.readies.contains("offer-\(channel)") }
        phone.session.enqueue(.launchChannel(SiloControlChannelLaunch(serverId: serverId, channelId: channel, requestId: "launch-\(channel)")))
    }

    private var identity: RemotePlaybackIdentityManager.ActiveIdentity? { RemotePlaybackIdentityManager.shared.activeIdentity }

    /// The server approves every handoff to `profile`.
    private func approveHandoffs(to profile: String) {
        HandoffServer.profile = profile
        URLProtocol.registerClass(HandoffServer.self)
        addTeardownBlock { URLProtocol.unregisterClass(HandoffServer.self) }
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
        install(full: ["full"], missing: ["gone"], silent: ["silent"])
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

        // The player itself would try this one for ten minutes.
        try await launch("silent", from: phone)
        try await waitUntil("tries") { self.stream.viewing?.channelID == "silent" }
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil("says so") { phone.errors == ["channel_unavailable", "stream_limit", "channel_unavailable"] }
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
        XCTAssertEqual(stream.viewing, first, "The second is no longer the channel")
        XCTAssertEqual(stream.channel?.id, "one")
        XCTAssertEqual(stream.controlState(store: receiver.channels)?.isLoading, true)
        clock.advance(by: LiveTVStreamController.settle)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(stream.isOpen, "Neither opens meanwhile")
        finding["gone"]?.resume()
        try await waitUntil("says so") { phone.errors == ["channel_unavailable"] }
        try await waitUntil("back at the first") { self.stream.viewing == first }
        XCTAssertEqual(phone.cancels.count, 0, "Nothing is said of the second")
    }

    /// Whatever was given up, a new launch of it opens it.
    func testAChannelThatWasGivenUpCanBeLaunchedAgain() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        for again in ["two", "one"] {
            try await launch("two", from: phone)
            try await waitUntil("the second opens") { self.stream.viewing?.channelID == "two" }
            try await launch("slow", from: phone)
            try await waitUntil("looks for the third") { finding != nil }
            offer(phone, "offer-again-\(again)")
            try await waitUntil("ready") { phone.readies.contains("offer-again-\(again)") }
            phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: again, requestId: "again-\(again)")))
            try await waitUntil("\(again) is asked for") { self.stream.viewing?.requestID == "again-\(again)" }
            finding?.resume()
            finding = nil
            clock.advance(by: LiveTVStreamController.settle)
            try await waitUntil("\(again) opens") { self.stream.isOpen && self.stream.channel?.id == again }
            picture.show()
            stream.coverAppeared()
            try await waitUntil("\(again) plays") { phone.started.contains("again-\(again)") }
        }
        XCTAssertEqual(phone.errors, [])
    }

    /// The phone leaves while its next channel is looked up, in place of one
    /// that was given up. The viewer has picked another one since.
    func testWhatTheViewerPicksMeanwhileStays() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        try await launch("two", from: phone)
        try await waitUntil("the second opens") { self.stream.viewing?.channelID == "two" }
        try await launch("slow", from: phone)
        try await waitUntil("looks for the third") { finding != nil }
        stream.tune(LiveTVFixtures.liveChannel("mine"), store: receiver.channels)
        let mine = try XCTUnwrap(stream.viewing)
        await phone.session.close()
        try await Task.sleep(for: .milliseconds(300))
        finding?.resume()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stream.viewing, mine)
    }

    /// The player of the channel before is still on its way out.
    func testACoverThatLeavesDoesNotCountForTheNextChannel() async throws {
        install()
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        stream.stop()
        try await launch("two", from: phone)
        try await waitUntil("opens") { self.stream.isOpen && self.stream.channel?.id == "two" }
        picture.show()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(phone.started.contains("launch-two"))
        stream.coverDismissed()
        stream.coverAppeared()
        try await waitUntil("plays") { phone.started.contains("launch-two") }
    }

    /// The film is presented at once and starts when the channel's stop is
    /// answered. Past two seconds it would start beside the channel's stream.
    func testAFilmWaitsForTheChannelsStop() async throws {
        var stopping: CheckedContinuation<Void, Never>?
        install(stop: { _ in await withCheckedContinuation { stopping = $0 } })
        let router = AppRouter()
        receiver.router = router
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
        try await waitUntil("asks the server to stop") { stopping != nil }
        XCTAssertEqual(router.presentedPlayer?.contentId, "film")
        stream.coverDismissed()
        for _ in 0..<5 {
            clock.advance(by: 1)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(stream.blocksLibraryPlayer)
        stopping?.resume()
        try await waitUntil("the film's turn") { !self.stream.blocksLibraryPlayer }
        router.presentedPlayer = nil
    }

    /// Another profile of the same phone would take the launch, and what plays
    /// with it.
    func testAnOfferForAnotherProfileWaitsUntilTheChannelIsUp() async throws {
        install()
        let phone = try await self.phone("phone")
        try await launch("one", from: phone)
        try await waitUntil("opens") { self.stream.isOpen }
        offer(phone, "offer-bruno", profile: "bruno")
        try await waitUntil("refused") { phone.cancels.map(\.reason) == ["launch_pending"] }
        picture.show()
        stream.coverAppeared()
        try await waitUntil("plays") { phone.started.contains("launch-one") }
    }

    /// A login lent for a launch that never opened a channel ends with it.
    func testABorrowedLoginEndsWithALaunchThatOpenedNothing() async throws {
        approveHandoffs(to: "bruno")
        for ending in ["the receiver stops", "the phone left and the channel is gone", "the viewer picks a channel"] {
            var finding: CheckedContinuation<Void, Never>?
            install(missing: ["gone"], find: { _ in await withCheckedContinuation { finding = $0 } })
            let phone = try await self.phone("phone")
            try await lend("bruno", "lend", from: phone)
            XCTAssertEqual(identity?.profileId, "bruno")
            phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "gone", requestId: "launch-gone")))
            try await waitUntil("looks") { finding != nil }
            if ending == "the receiver stops" {
                receiver.stop()
            } else if ending == "the viewer picks a channel" {
                stream.tune(LiveTVFixtures.liveChannel("mine"), store: receiver.channels)
                finding?.resume()
                finding = nil
                try await waitUntil("says so") { phone.cancels.map(\.requestId) == ["lend"] }
                XCTAssertNotNil(identity, "The viewer's channel plays under it")
                stream.stop()
            } else {
                await phone.session.close()
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertNotNil(identity, "It goes on without the phone")
                finding?.resume()
                finding = nil
            }
            try await waitUntil("given back: \(ending)") { identity == nil }
            XCTAssertNil(stream.channel)
            finding?.resume()
            await phone.session.close()
        }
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

    /// From `launch_channel` on it belongs to the TV, like a title: while it is
    /// looked up and while it opens. The phone goes on with it when it is back.
    func testALaunchGoesOnWithoutItsPhone() async throws {
        approveHandoffs(to: "bruno")
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let phone = try await self.phone("phone")
        try await lend("bruno", "lend", from: phone)
        let lent = try XCTUnwrap(identity)
        phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "slow", requestId: "launch-slow")))
        try await waitUntil("looks") { finding != nil }
        await phone.session.close()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(receiver.standbyState?.preparing, "The TV still says what it opens")
        finding?.resume()
        finding = nil
        try await waitUntil("opens") { self.stream.isOpen }

        let again = try await self.phone("phone"), other = try await self.phone("other")
        XCTAssertEqual(stream.channel?.id, "slow")
        offer(other, "offer-other", profile: "bruno")
        try await waitUntil("refused") { other.cancels.map(\.reason) == ["launch_pending"] }
        offer(again, "offer-two", profile: "bruno", resumeToken: phone.resumeToken)
        try await waitUntil("ready") { again.readies == ["offer-two"] }
        again.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "two", requestId: "launch-two")))
        try await waitUntil("replaced") { self.stream.viewing?.requestID == "launch-two" }
        await again.session.close()
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil("opens") { self.stream.isOpen && self.stream.channel?.id == "two" }
        picture.show()
        stream.coverAppeared()

        let last = try await self.phone("phone")
        try await waitUntil("learns what came of it") { last.started.contains("launch-two") }
        XCTAssertEqual(again.errors + again.cancels.map(\.reason) + last.errors, [])
        XCTAssertEqual(identity, lent)
        stream.stop()
        try await waitUntil("given back") { identity == nil }
    }

    /// Nobody is there to be told, and what played before is on again.
    func testALaunchWithoutItsPhoneGoesBackWhenItFails() async throws {
        install(silent: ["silent"])
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        let first = try XCTUnwrap(stream.viewing)
        try await launch("silent", from: phone)
        try await waitUntil("tries") { self.stream.viewing?.channelID == "silent" }
        await phone.session.close()
        let again = try await self.phone("phone")
        XCTAssertEqual(stream.channel?.id, "silent")
        clock.advance(by: LiveTVStreamController.settle)
        try await waitUntil("back at the first") { self.stream.viewing == first }
        XCTAssertEqual(again.errors, [])
        XCTAssertEqual(again.cancels.count, 0)
    }

    /// From "Ready for…", while the channel is looked up and while it opens.
    func testBackEndsALaunchAndKeepsThePhone() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let phone = try await self.phone("phone")
        XCTAssertFalse(receiver.isStarting, "Back is the shell's")
        for channel in ["slow", "one"] {
            let sofar = phone.cancels.count
            try await launch(channel, from: phone)
            try await waitUntil("on its way") { channel == "slow" ? finding != nil : self.stream.viewing?.channelID == channel }
            XCTAssertNotNil(receiver.standbyState?.preparing)
            XCTAssertTrue(receiver.isStarting)
            XCTAssertTrue(receiver.cancelStart())
            XCTAssertFalse(receiver.isStarting)
            try await waitUntil("says so") { phone.cancels.count == sofar + 1 }
            XCTAssertEqual(phone.cancels.last?.requestId, "offer-\(channel)")
            XCTAssertEqual(phone.cancels.last?.reason, SiloControlHandoffCancelReason.controllerCancelled)
            finding?.resume()
            finding = nil
            clock.advance(by: LiveTVStreamController.settle)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertNil(stream.channel, "Nothing starts later")
            let ready = try XCTUnwrap(receiver.standbyState)
            XCTAssertNil(ready.preparing)
            XCTAssertEqual(ready.controllerName, "phone")
        }
        XCTAssertEqual(phone.errors, [])
        try await play("two", from: phone)
    }

    private final class BackPress: UIPress {
        var now = UIPress.Phase.began
        override var type: UIPress.PressType { .menu }
        override var phase: UIPress.Phase { now }
    }

    /// The shell's player in a window, which takes the presses of the remote.
    private func showPlayer() throws -> UIWindow {
        try show(Color.black.modifier(LiveTVStreamPresentation(store: receiver.channels, waits: false)).environment(AppRouter()))
    }

    private func show(_ page: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let others = scene.windows
        for other in others { other.isUserInteractionEnabled = false }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
            for other in others { other.isUserInteractionEnabled = true }
        }
        return window
    }

    /// Cards of a page, with the standby screen over them as the shell has it.
    private struct StandbyPage: View {
        let receiver: TVControlReceiver
        /// The card that has the focus.
        let onFocus: (Int?) -> Void
        @FocusState private var card: Int?
        @State private var isCoverUp = false

        var body: some View {
            HStack(spacing: 100) {
                ForEach(0..<3) { Button("Card \($0)") {}.focused($card, equals: $0) }
            }
            .onAppear { card = 2 }
            .onChange(of: card) { onFocus(card) }
            .modifier(TVStandbyCover(isWanted: receiver.standbyState != nil, isUp: $isCoverUp) {
                if let state = receiver.standbyState { TVControlStandbyView(receiver: receiver, state: state) }
            })
        }
    }

    /// tvOS closed the screen's cover for Back, and it came up again.
    func testBackOnTheWaitingScreenDisconnectsThePhone() async throws {
        install()
        var card: Int?
        let window = try show(StandbyPage(receiver: receiver) { card = $0 })
        try await waitUntil("the page has the focus") { card == 2 }
        let phone = try await self.phone("phone")
        try await waitUntil("waits for the phone") { self.receiver.standbyState != nil && !self.receiver.isStarting }
        try await waitUntil("its screen is up") { window.rootViewController?.presentedViewController != nil }

        try await pressBack(in: window)

        try await waitUntil("the phone hears it") { phone.closes == [SiloControlCloseReason.tvDisconnected] }
        XCTAssertNil(receiver.standbyState)
        try await waitUntil("the page has the focus again") { card == 2 && window.rootViewController?.presentedViewController == nil }
    }

    /// The first press ends the launch, and the phone stays. The next is for the phone.
    func testBackDuringALaunchKeepsThePhone() async throws {
        var finding: CheckedContinuation<Void, Never>?
        install(find: { _ in await withCheckedContinuation { finding = $0 } })
        let window = try show(StandbyPage(receiver: receiver) { _ in })
        let phone = try await self.phone("phone")
        offer(phone, "offer")
        try await waitUntil("ready") { phone.readies == ["offer"] }
        phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "one", requestId: "launch-one")))
        try await waitUntil("says what it opens") { self.receiver.standbyState?.preparing != nil && finding != nil }
        try await waitUntil("its screen is up") { window.rootViewController?.presentedViewController != nil }
        let launching = try XCTUnwrap(receiver.standbyState)

        try await pressBack(in: window)
        try await waitUntil("waits again") { self.receiver.standbyState != nil && self.receiver.standbyState?.preparing == nil }
        XCTAssertFalse(receiver.isStarting)
        // A press that was meant for the launch, which was over in that moment.
        receiver.goBack(from: launching)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(phone.closes, [])
        XCTAssertNotNil(receiver.standbyState)

        try await pressBack(in: window)
        try await waitUntil("the phone hears it") { phone.closes == [SiloControlCloseReason.tvDisconnected] }
        finding?.resume()
    }

    /// Back on the remote, for what is up over the page in `window`.
    private func pressBack(in window: UIWindow) async throws {
        let player = try XCTUnwrap(window.rootViewController?.presentedViewController?.view)
        try await waitUntil("it has the focus") {
            var place: UIFocusEnvironment? = UIFocusSystem.focusSystem(for: window)?.focusedItem
            while let next = place, next !== player { place = next.parentFocusEnvironment }
            return place != nil
        }
        let press = BackPress(), event = UIPressesEvent()
        for recognizer in player.gestureRecognizers ?? [] where recognizer.allowedPressTypes.contains(UIPress.PressType.menu.rawValue as NSNumber) {
            press.now = .began
            recognizer.pressesBegan([press], with: event)
            press.now = .ended
            recognizer.pressesEnded([press], with: event)
        }
    }

    /// The press is for what the phone starts, and the next one for the player.
    func testBackInThePlayerEndsOnlyWhatThePhoneStarts() async throws {
        approveHandoffs(to: "bruno")
        var finding: CheckedContinuation<Void, Never>?
        install(find: { id in if id == "slow" { await withCheckedContinuation { finding = $0 } } })
        let window = try showPlayer()
        let phone = try await self.phone("phone")
        try await play("one", from: phone)
        let first = try XCTUnwrap(stream.viewing)
        for start in ["two", "slow", "a handoff"] {
            let sofar = phone.cancels.count
            switch start {
            case "a handoff":
                try await ask("bruno", "lend", from: phone, replacing: "one")
            case "slow":
                try await launch(start, from: phone)
                try await waitUntil("looks") { finding != nil }
            default:
                try await launch(start, from: phone)
                try await waitUntil("opens") { self.stream.viewing?.channelID == start }
            }
            try await pressBack(in: window)
            try await waitUntil("says so for \(start)") { phone.cancels.count == sofar + 1 }
            XCTAssertEqual(phone.cancels.last?.reason, SiloControlHandoffCancelReason.controllerCancelled)
            finding?.resume()
            finding = nil
            XCTAssertEqual(stream.viewing, first, start)
            XCTAssertNil(stream.notice, "The viewer knows")
            clock.advance(by: LiveTVStreamController.settle)
            try await waitUntil("plays on") { self.stream.isOpen }
            picture.show()
            try await waitUntil("is on") { self.stream.hasComeUp }
            XCTAssertEqual(stream.viewing, first, start)
        }
        XCTAssertEqual(phone.errors, [])
        try await pressBack(in: window)
        try await waitUntil("closes") { self.stream.channel == nil }
    }

    /// Whether the cover that has just come up in `window` still moves.
    private func hasRisingCover(_ window: UIWindow) async throws -> Bool {
        try await waitUntil("comes up") { window.rootViewController?.presentedViewController != nil }
        try await Task.sleep(for: .milliseconds(100))
        return try XCTUnwrap(window.rootViewController?.presentedViewController).isBeingPresented
    }

    /// tvOS drops every press of the remote while a cover rises.
    func testThePlayerOfALaunchDoesNotRise() async throws {
        install()
        let window = try showPlayer()
        let phone = try await self.phone("phone")
        try await launch("one", from: phone)
        let isRising = try await hasRisingCover(window)
        XCTAssertFalse(isRising)
        XCTAssertTrue(receiver.isStarting)
        try await pressBack(in: window)
        try await waitUntil("says so") { phone.cancels.map(\.requestId) == ["offer-one"] }
        XCTAssertNil(stream.channel)
    }

    /// Nor does that of a title, unless the viewer started it on the TV.
    func testThePlayerOfALaunchedTitleDoesNotRise() async throws {
        install()
        let router = AppRouter()
        receiver.router = router
        let phone = try await self.phone("phone")
        offer(phone, "offer")
        try await waitUntil("ready") { phone.readies == ["offer"] }
        for isPhoneLaunch in [true, false] {
            let window = try show(Color.black.modifier(TVLibraryPlayerPresentation(
                router: router, waits: false, isUp: .constant(false), player: { _ in Color.black })))
            if isPhoneLaunch {
                phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
                    contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
            } else {
                router.presentPlayer(contentId: "film")
            }
            let isRising = try await hasRisingCover(window)
            XCTAssertEqual(isRising, !isPhoneLaunch)
            router.presentedPlayer = nil
            try await waitUntil("closes") { window.rootViewController?.presentedViewController == nil }
        }
    }

    /// The channel before a title closes first. Meanwhile the TV says what it
    /// opens, and Back ends that.
    func testBackEndsATitleThatWaitsForTheChannelsStop() async throws {
        approveHandoffs(to: "bruno")
        var stopping: CheckedContinuation<Void, Never>?
        install(stop: { _ in await withCheckedContinuation { stopping = $0 } })
        let router = AppRouter()
        receiver.router = router
        let phone = try await self.phone("phone")
        try await lend("bruno", "lent", from: phone)
        phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "one", requestId: "launch-one")))
        try await waitUntil("opens") { self.stream.isOpen }
        picture.show()
        stream.coverAppeared()
        try await waitUntil("plays") { phone.started.contains("launch-one") }
        phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
        try await waitUntil("asks the server to stop") { stopping != nil }
        stream.coverDismissed()
        XCTAssertNotNil(receiver.standbyState?.preparing)
        XCTAssertTrue(receiver.cancelStart())
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNil(try XCTUnwrap(receiver.standbyState).preparing)
        XCTAssertFalse(receiver.isStarting)
        try await waitUntil("says so") { phone.cancels.map(\.reason) == [SiloControlHandoffCancelReason.controllerCancelled] }
        stopping?.resume()
        try await waitUntil("given back") { identity == nil }
        XCTAssertEqual(phone.errors, [])
    }

    /// A title that a phone launched is its own until the first picture.
    func testBackEndsATitleThatOpensInItsPlayer() async throws {
        install()
        let router = AppRouter(), player = PlayerViewModel()
        receiver.router = router
        let phone = try await self.phone("phone")
        offer(phone, "offer")
        try await waitUntil("ready") { phone.readies == ["offer"] }
        phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
        try await waitUntil("presented") { router.presentedPlayer != nil }
        player.isLoading = true
        receiver.registerPlayer(player, contentId: "film")
        XCTAssertNil(receiver.standbyState, "The player says what it opens")
        XCTAssertTrue(receiver.cancelStart())
        XCTAssertNil(router.presentedPlayer)
        try await waitUntil("says so") { phone.cancels.map(\.requestId) == ["offer"] }
        XCTAssertFalse(receiver.cancelStart())
    }

    /// Under the TV's own profile the phone hears at once that it can play, and
    /// may have to stop its own channel before it does.
    func testBackEndsALaunchThatIsStillToCome() async throws {
        install()
        let phone = try await self.phone("phone")
        offer(phone, "offer")
        try await waitUntil("ready") { phone.readies == ["offer"] }
        XCTAssertTrue(receiver.cancelStart())
        phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "one", requestId: "launch")))
        try await waitUntil("refused") { phone.errors == ["handoff_required"] }
        XCTAssertEqual(phone.cancels.map(\.requestId), ["offer"])
        XCTAssertNil(stream.channel)
        XCTAssertFalse(receiver.cancelStart(), "Back is the shell's again")

        // One that never comes does not keep Back, nor does a phone that left.
        receiver.ownLaunchLimit = .milliseconds(200)
        defer { receiver.ownLaunchLimit = .seconds(30) }
        offer(phone, "never")
        try await waitUntil("ready") { phone.readies.contains("never") }
        try await waitUntil("given up") { !self.receiver.isStarting }
        receiver.ownLaunchLimit = .seconds(30)
        offer(phone, "gone")
        try await waitUntil("ready") { phone.readies.contains("gone") }
        XCTAssertTrue(receiver.isStarting)
        await phone.session.close()
        try await waitUntil("left") { !self.receiver.isStarting }
    }

    /// For a title as for a channel, which the TV cannot tell apart yet: while
    /// the phone approves, while what plays is stopped, and once the login is lent.
    func testBackEndsAHandoffAndNothingOfItOpens() async throws {
        approveHandoffs(to: "bruno")
        var stopping: CheckedContinuation<Void, Never>?
        install(stop: { _ in await withCheckedContinuation { stopping = $0 } })
        let router = AppRouter()
        receiver.router = router
        let phone = try await self.phone("phone")
        func back(_ offer: String) async throws {
            XCTAssertTrue(receiver.isStarting)
            XCTAssertTrue(receiver.cancelStart())
            XCTAssertFalse(receiver.isStarting)
            XCTAssertNil(try XCTUnwrap(receiver.standbyState).preparing)
            try await waitUntil("says so") { phone.cancels.last?.requestId == offer }
            XCTAssertEqual(phone.cancels.last?.reason, SiloControlHandoffCancelReason.controllerCancelled)
        }

        try await ask("bruno", "approving", from: phone)
        XCTAssertNotNil(receiver.standbyState?.preparing)
        try await back("approving")
        phone.session.enqueue(.handoffApproved(SiloControlHandoffApproved(requestId: "approving")))

        try await play("one", from: phone)
        try await ask("bruno", "stopping", from: phone, replacing: "one")
        phone.session.enqueue(.handoffApproved(SiloControlHandoffApproved(requestId: "stopping")))
        try await waitUntil("stops what plays") { stopping != nil }
        stream.coverDismissed()
        try await back("stopping")
        stopping?.resume()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(identity)
        XCTAssertEqual(phone.readies, ["offer-one"])

        try await lend("bruno", "lent", from: phone)
        try await back("lent")
        phone.session.enqueue(.launch(SiloControlLaunchRequest(serverId: serverId, playback: SiloControlPlaybackRequest(
            contentId: "film", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: true, resumePosition: nil))))
        phone.session.enqueue(.launchChannel(.init(serverId: serverId, channelId: "two", requestId: "launch-two")))
        try await waitUntil("refuses both") { phone.errors == ["handoff_required", "handoff_required"] }
        try await waitUntil("given back") { identity == nil }
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNil(stream.channel)
        XCTAssertEqual(phone.cancels.map(\.requestId), ["approving", "stopping", "lent"])

        try await lend("bruno", "again", from: phone)
        XCTAssertTrue(receiver.cancelStart())
        try await waitUntil("given back") { identity == nil }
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

    /// Whichever way it is changed, this TV's own stored settings and its queue
    /// for the server are as they were.
    func testABorrowedLoginLeavesTheTVsOwnSettingsAndQueueAlone() async throws {
        let suite = "Borrowed.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = SettingsServer()
        let flusher = PlayerSettingsFlusher(transport: server, debounce: .seconds(30))
        let settings = PlayerSettings(defaults: defaults, flusher: flusher, scopeIdentifier: { "tv" })
        settings.setSubtitleSyncMs(250)
        settings.setQualityResolution("720p")
        settings.setMaxBitrateKbps(4000)
        let stored = defaults.persistentDomain(forName: suite).map(NSDictionary.init), owed = flusher.unsettledKeys
        XCTAssertFalse(owed.isEmpty)

        settings.setBorrowed(true)
        await settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        await settings.setUnifiedSubtitleDeviceOverrideEnabled(false)
        settings.setSubtitleSyncMs(900)
        settings.setQualityResolution("1080p")
        settings.setMaxBitrateKbps(nil)
        await settings.resetPlaybackDeviceOverrides()
        await settings.useProfileSetting(.audioLanguage)
        await settings.resetSubtitleStyle()
        await settings.retryHeldDeviceSettingChanges()
        await settings.discardHeldDeviceSettingChanges()
        await settings.refreshFromServer()
        XCTAssertEqual(settings.subtitleSyncMs, 900, "It holds for the channel")
        XCTAssertEqual(defaults.persistentDomain(forName: suite).map(NSDictionary.init), stored)
        XCTAssertEqual(flusher.unsettledKeys, owed)
        XCTAssertEqual(server.writes, 0)

        settings.setBorrowed(false)
        XCTAssertEqual(settings.subtitleSyncMs, 250)
        XCTAssertEqual(settings.preferredQualityResolution, "720p")
        XCTAssertEqual(settings.maxBitrateKbps, 4000)
    }

    /// Nothing is looked up for a login that is gone by then.
    func testALookupIsNotSentUnderAnotherLogin() async {
        var asked: [String] = []
        install(find: { asked.append($0) })
        let gone = await receiver.channels.channelToPlay("one") { false }
        XCTAssertNil(gone)
        XCTAssertEqual(asked, [])
        let found = await receiver.channels.channelToPlay("one") { true }
        XCTAssertEqual(found?.id, "one")
    }
}

/// Stores nothing, and counts what it is asked to store.
private final class SettingsServer: PlayerSettingsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var writes: Int { lock.withLock { count } }

    func effectiveValues(keys: [SettingKey]) async throws -> EffectiveSettingValuesResponse {
        EffectiveSettingValuesResponse(settings: [], revision: 32)
    }
    func putValue(key: SettingKey, scope: PlayerSettingWriteScope, value: SettingJSONValue, profileId: String?) async throws {
        lock.withLock { count += 1 }
    }
    func deleteValue(key: SettingKey, scope: PlayerSettingWriteScope, profileId: String?) async throws {
        lock.withLock { count += 1 }
    }
}

/// The server's side of lending a profile to a TV, approved at the first poll.
private final class HandoffServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var profile = ""

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.hasPrefix("/api/v2/auth/device") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let later = "2099-01-02T03:19:05.678Z"
        var status = 200
        let body: String
        switch request.url?.lastPathComponent {
        case "capability":
            body = #"{"revision":"r","state":"available","remote_playback_handoff":true,"protocol_versions":[2]}"#
        case "start":
            status = 201
            body = APIv2FixtureTestSupport.text(named: "start_device_login_ok", bundleClass: HandoffServer.self, setting: [
                "client_purpose": "remote_playback", "temporary": true, "expires_at": later])
        default:
            body = APIv2FixtureTestSupport.text(named: "poll_device_login_ok", bundleClass: HandoffServer.self, setting: [
                "profile_id": Self.profile, "profile_token": "proof", "temporary": true, "session_expires_at": later])
        }
        let answer = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                     headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
