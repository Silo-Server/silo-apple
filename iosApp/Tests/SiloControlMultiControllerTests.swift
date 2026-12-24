import XCTest
@testable import Silo

/// Several controllers on one TV: the receiver's pure rules and the wire
/// additions that carry them. Every addition is optional, so older peers
/// must keep decoding and never receive a payload they would misread.
final class SiloControlMultiControllerTests: XCTestCase {
    private typealias Policy = SiloControlReceiverPolicy

    // MARK: - Admission

    func testAdmitsBelowTheCap() {
        let existing = (0..<Policy.maxControllers - 1).map { summary(sequence: $0) }
        XCTAssertEqual(Policy.admission(existing: existing), .admit)
    }

    func testAtTheCapEvictsTheOldestConnectionThatNeverSaidHello() {
        var existing = (0..<Policy.maxControllers).map { summary(sequence: $0, passive: true) }
        let silentOld = summary(sequence: -2, hello: false)
        let silentNew = summary(sequence: 99, hello: false)
        existing[3] = silentNew
        existing[5] = silentOld
        XCTAssertEqual(Policy.admission(existing: existing), .admitEvicting(silentOld.id))
    }

    func testAtTheCapEvictsTheOldestPassiveControllerNext() {
        var existing = (0..<Policy.maxControllers).map { summary(sequence: $0) }
        let passiveNew = summary(sequence: 50, passive: true)
        let passiveOld = summary(sequence: 20, passive: true)
        existing[1] = passiveNew
        existing[6] = passiveOld
        XCTAssertEqual(Policy.admission(existing: existing), .admitEvicting(passiveOld.id))
    }

    /// A cross-server controller that isn't handing off can do nothing
    /// else, and nothing times it out, so it goes before passive ones.
    func testAtTheCapEvictsAnIdleCrossServerControllerBeforeAPassiveOne() {
        var existing = (0..<Policy.maxControllers).map { summary(sequence: $0, passive: true) }
        let idle = summary(sequence: 40, authorized: false)
        let handingOff = summary(sequence: 10, authorized: false, handingOff: true)
        existing[2] = idle
        existing[4] = handingOff
        XCTAssertEqual(Policy.admission(existing: existing), .admitEvicting(idle.id))
    }

    func testAtTheCapNeverEvictsAControllerMidHandoff() {
        var existing = (0..<Policy.maxControllers).map { summary(sequence: $0) }
        existing[0] = summary(sequence: 0, authorized: false, handingOff: true)
        existing[1] = summary(sequence: 1, passive: true, handingOff: true)
        XCTAssertEqual(Policy.admission(existing: existing), .refuse)
    }

    /// A stranger never pushes off someone actively using the remote.
    func testAtTheCapRefusesWhenEveryControllerIsActive() {
        let existing = (0..<Policy.maxControllers).map { summary(sequence: $0) }
        XCTAssertEqual(Policy.admission(existing: existing), .refuse)
    }

    // MARK: - Same-device replacement

    func testHelloReplacesOnlyTheSameDevicesOtherConnections() {
        let mine = UUID(), oldMine = UUID(), other = UUID(), preHello = UUID()
        let replaced = Policy.connectionsReplaced(
            byHelloFrom: "phone-a",
            on: mine,
            existing: [(mine, "phone-a"), (oldMine, "phone-a"), (other, "phone-b"), (preHello, nil)]
        )
        XCTAssertEqual(replaced, [oldMine])
    }

    func testAnEmptyDeviceIdReplacesNothing() {
        let mine = UUID(), blank = UUID()
        XCTAssertEqual(
            Policy.connectionsReplaced(byHelloFrom: "", on: mine, existing: [(mine, ""), (blank, "")]),
            []
        )
    }

    // MARK: - Launch readiness

    /// Controller A's readiness must not survive controller B's handoff, or
    /// A's next launch would play under B's profile.
    func testLaunchNeedsReadinessForTheIdentityNowActive() {
        let a = UUID(), b = UUID()
        XCTAssertTrue(Policy.canLaunch(readyGeneration: a, activeGeneration: a))
        XCTAssertFalse(Policy.canLaunch(readyGeneration: a, activeGeneration: b))
        XCTAssertFalse(Policy.canLaunch(readyGeneration: a, activeGeneration: nil))
        XCTAssertFalse(Policy.canLaunch(readyGeneration: nil, activeGeneration: b))
        XCTAssertFalse(Policy.canLaunch(readyGeneration: nil, activeGeneration: nil))
    }

    func testReplacementKeepsOnlyThePlayerThatOwnsTheActiveHandoff() {
        let current = UUID()
        func canReplace(
            _ player: UUID?,
            _ active: UUID?,
            disposed: Bool = false,
            party: Bool = false,
            ownIdentity: Bool = false
        ) -> Bool {
            Policy.canReplaceInPlayer(
                playerGeneration: player, activeGeneration: active,
                playerIsDisposed: disposed, playerIsWatchParty: party,
                launchUsesOwnIdentity: ownIdentity
            )
        }
        XCTAssertTrue(canReplace(current, current))
        XCTAssertTrue(canReplace(nil, nil, ownIdentity: true), "own-identity launch replaces TV's own player in place")
        XCTAssertFalse(canReplace(current, UUID()), "another profile requires a fresh player")
        XCTAssertFalse(canReplace(nil, current), "a local player does not own the phone's profile")
        XCTAssertFalse(canReplace(current, nil, ownIdentity: true), "a borrowed player must not be replaced by own identity")
        XCTAssertFalse(canReplace(current, nil))
        XCTAssertFalse(canReplace(nil, nil))
        XCTAssertFalse(canReplace(current, current, disposed: true))
        XCTAssertFalse(canReplace(nil, nil, disposed: true, ownIdentity: true))
        XCTAssertFalse(canReplace(current, current, party: true))
        XCTAssertFalse(canReplace(nil, nil, party: true, ownIdentity: true))
    }

    func testOwnIdentityFastPathAdmitsMatchingServerAndProfileWithoutTemporaryIdentity() {
        let srv = ServerRegistry.serverId(for: "https://media.example")
        let otherSrv = ServerRegistry.serverId(for: "https://other.example")
        XCTAssertTrue(Policy.canUseOwnIdentity(
            authorizedAtHello: true, holdsTemporaryIdentity: false, signedIn: true,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: srv, offerServerIdentity: "dep-1", offerProfileId: "p1"
        ))
        // Different URL of the same deployment still matches via verified identity.
        XCTAssertTrue(Policy.canUseOwnIdentity(
            authorizedAtHello: true, holdsTemporaryIdentity: false, signedIn: true,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: otherSrv, offerServerIdentity: "dep-1", offerProfileId: "p1"
        ))
        // Negative guards: borrowed identity active, different profile, unsigned, unauthorized.
        XCTAssertFalse(Policy.canUseOwnIdentity(
            authorizedAtHello: true, holdsTemporaryIdentity: true, signedIn: true,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: srv, offerServerIdentity: "dep-1", offerProfileId: "p1"
        ))
        XCTAssertFalse(Policy.canUseOwnIdentity(
            authorizedAtHello: true, holdsTemporaryIdentity: false, signedIn: true,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: srv, offerServerIdentity: "dep-1", offerProfileId: "p2"
        ))
        XCTAssertFalse(Policy.canUseOwnIdentity(
            authorizedAtHello: true, holdsTemporaryIdentity: false, signedIn: false,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: srv, offerServerIdentity: "dep-1", offerProfileId: "p1"
        ))
        XCTAssertFalse(Policy.canUseOwnIdentity(
            authorizedAtHello: false, holdsTemporaryIdentity: false, signedIn: true,
            ownServerId: srv, ownServerIdentity: "dep-1", ownProfileId: "p1",
            offerServerId: srv, offerServerIdentity: "dep-1", offerProfileId: "p1"
        ))
    }

    func testCanLaunchAdmitsOwnIdentityOnlyWhileServerAndProfileAreUnchangedAndNoTemporaryIdentityIsActive() {
        let gen = UUID()
        let srvA = ServerRegistry.serverId(for: "https://a.example")
        let srvAAlt = ServerRegistry.serverId(for: "https://a-lan.example")
        let srvB = ServerRegistry.serverId(for: "https://b.example")
        let approval = Policy.OwnIdentityApproval(
            serverId: srvA,
            serverIdentity: "dep-a",
            profileId: "p1"
        )
        XCTAssertTrue(Policy.canLaunch(
            readyGeneration: nil, activeGeneration: nil,
            ownIdentityApproval: approval,
            currentOwnServerId: srvA, currentOwnServerIdentity: "dep-a", currentOwnProfileId: "p1"
        ))
        // Same deployment reached via another URL still matches on verified server identity.
        XCTAssertTrue(Policy.canLaunch(
            readyGeneration: nil, activeGeneration: nil,
            ownIdentityApproval: approval,
            currentOwnServerId: srvAAlt, currentOwnServerIdentity: "dep-a", currentOwnProfileId: "p1"
        ))
        // Switching servers must invalidate own-identity readiness even when the profile ID collides.
        XCTAssertFalse(Policy.canLaunch(
            readyGeneration: nil, activeGeneration: nil,
            ownIdentityApproval: approval,
            currentOwnServerId: srvB, currentOwnServerIdentity: "dep-b", currentOwnProfileId: "p1"
        ))
        XCTAssertFalse(Policy.canLaunch(
            readyGeneration: nil, activeGeneration: nil,
            ownIdentityApproval: approval,
            currentOwnServerId: srvA, currentOwnServerIdentity: "dep-a", currentOwnProfileId: "p2"
        ))
        XCTAssertFalse(Policy.canLaunch(
            readyGeneration: nil, activeGeneration: gen,
            ownIdentityApproval: approval,
            currentOwnServerId: srvA, currentOwnServerIdentity: "dep-a", currentOwnProfileId: "p1"
        ))
        XCTAssertTrue(Policy.canLaunch(
            readyGeneration: gen, activeGeneration: gen,
            ownIdentityApproval: nil,
            currentOwnServerId: srvB, currentOwnServerIdentity: "dep-b", currentOwnProfileId: "p2"
        ))
    }

    @MainActor
    func testHandoffApprovalSignalWakesWaitImmediatelyAndConsumesEdgeOnce() async throws {
        let signal = SiloControlHandoffApprovalSignal()
        let start = ContinuousClock.now
        let waker = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(40))
            signal.signalApproved()
        }
        try await signal.wait(upTo: .seconds(5))
        let elapsed = ContinuousClock.now - start
        await waker.value
        XCTAssertLessThan(elapsed, .seconds(1), "handoff_approved must wake the poll wait immediately")

        // Signal already arriving before wait returns immediately once.
        signal.signalApproved()
        let immediateStart = ContinuousClock.now
        try await signal.wait(upTo: .seconds(5))
        XCTAssertLessThan(ContinuousClock.now - immediateStart, .milliseconds(250))

        // Edge was consumed, so a subsequent wait actually waits its timeout.
        let consumedStart = ContinuousClock.now
        try await signal.wait(upTo: .milliseconds(80))
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - consumedStart, .milliseconds(60))
    }

    /// A launch that lands while the previous title's cover is closing
    /// mounts its player twice. The first one leaving must not end the
    /// phone's identity under the second.
    func testAPlayerLeavingEndsThePhonesIdentityOnlyOnceNothingIsPresented() {
        let active = UUID()
        XCTAssertEqual(
            Policy.playerExit(playerGeneration: active, activeGeneration: active, presentationIsUp: false),
            .endIdentity(active)
        )
        XCTAssertEqual(
            Policy.playerExit(playerGeneration: active, activeGeneration: active, presentationIsUp: true),
            .handToNextPlayer(active)
        )
        // A player from an earlier handoff, or one the TV started itself,
        // has no say over the identity now active.
        XCTAssertEqual(
            Policy.playerExit(playerGeneration: UUID(), activeGeneration: active, presentationIsUp: false),
            .keepIdentity
        )
        XCTAssertEqual(
            Policy.playerExit(playerGeneration: nil, activeGeneration: active, presentationIsUp: true),
            .keepIdentity
        )
        XCTAssertEqual(
            Policy.playerExit(playerGeneration: active, activeGeneration: nil, presentationIsUp: false),
            .keepIdentity
        )
    }

    // MARK: - Identity reuse

    func testReuseOnTheConnectionThatCompletedTheHandoff() {
        let connection = UUID()
        XCTAssertTrue(Policy.mayReuseIdentity(
            offerMatchesIdentity: true, identityConnection: connection, connection: connection,
            issuedResumeToken: nil, offeredResumeToken: nil
        ))
    }

    func testReuseFromAnotherConnectionNeedsTheIssuedToken() {
        XCTAssertTrue(Policy.mayReuseIdentity(
            offerMatchesIdentity: true, identityConnection: UUID(), connection: UUID(),
            issuedResumeToken: "abc123", offeredResumeToken: "abc123"
        ))
        XCTAssertFalse(Policy.mayReuseIdentity(
            offerMatchesIdentity: true, identityConnection: UUID(), connection: UUID(),
            issuedResumeToken: "abc123", offeredResumeToken: "abc124"
        ))
        XCTAssertFalse(Policy.mayReuseIdentity(
            offerMatchesIdentity: true, identityConnection: nil, connection: UUID(),
            issuedResumeToken: "abc123", offeredResumeToken: nil
        ))
    }

    /// A peer that copies a phone's self-reported device ID, without its
    /// connection or token, gets a fresh approval instead of the profile.
    func testCopiedDeviceIdAloneNeverReuses() {
        XCTAssertFalse(Policy.mayReuseIdentity(
            offerMatchesIdentity: true, identityConnection: UUID(), connection: UUID(),
            issuedResumeToken: nil, offeredResumeToken: nil
        ))
    }

    func testAnOfferForAnotherIdentityNeverReuses() {
        let connection = UUID()
        XCTAssertFalse(Policy.mayReuseIdentity(
            offerMatchesIdentity: false, identityConnection: connection, connection: connection,
            issuedResumeToken: "abc", offeredResumeToken: "abc"
        ))
    }

    func testResumeTokensAreLongAndUnique() {
        let first = Policy.makeResumeToken(), second = Policy.makeResumeToken()
        XCTAssertEqual(first.count, 64)
        XCTAssertTrue(first.allSatisfy(\.isHexDigit))
        XCTAssertNotEqual(first, second)
    }

    // MARK: - Replace confirmation

    func testAsksBeforeReplacingAnotherProfilesTitle() {
        XCTAssertTrue(Policy.needsReplaceConfirmation(
            titleOnScreen: true, playingUnderOfferedProfile: false,
            replaceConfirmed: false, controllerCanConfirm: true
        ))
    }

    func testNoQuestionWhenNothingPlaysTheSameProfilePlaysOrTheUserAgreed() {
        XCTAssertFalse(Policy.needsReplaceConfirmation(
            titleOnScreen: false, playingUnderOfferedProfile: false,
            replaceConfirmed: false, controllerCanConfirm: true
        ))
        XCTAssertFalse(Policy.needsReplaceConfirmation(
            titleOnScreen: true, playingUnderOfferedProfile: true,
            replaceConfirmed: false, controllerCanConfirm: true
        ))
        XCTAssertFalse(Policy.needsReplaceConfirmation(
            titleOnScreen: true, playingUnderOfferedProfile: false,
            replaceConfirmed: true, controllerCanConfirm: true
        ))
    }

    /// Consent names the title the user saw. If someone started another
    /// one while they decided, the TV asks again.
    func testConfirmationCoversOnlyTheTitleTheUserAgreedToReplace() {
        XCTAssertTrue(Policy.confirmationCovers(
            onScreenContentId: "oak", replaceConfirmed: true, replacingContentId: "oak"
        ))
        XCTAssertFalse(Policy.confirmationCovers(
            onScreenContentId: "bobs-film", replaceConfirmed: true, replacingContentId: "oak"
        ))
        XCTAssertFalse(Policy.confirmationCovers(
            onScreenContentId: "oak", replaceConfirmed: false, replacingContentId: "oak"
        ))
    }

    /// Older phones can't show the question, so they keep newest-launch-wins
    /// rather than being unable to launch at all.
    func testControllersThatCantAskKeepTheOlderBehavior() {
        XCTAssertFalse(Policy.needsReplaceConfirmation(
            titleOnScreen: true, playingUnderOfferedProfile: false,
            replaceConfirmed: false, controllerCanConfirm: false
        ))
    }

    // MARK: - Command budget

    func testCommandBudgetAllowsABurstThenRefills() {
        var budget = Policy.CommandBudget()
        let start = Date(timeIntervalSince1970: 1_000)
        for i in 0..<Int(Policy.CommandBudget.burst) {
            XCTAssertTrue(budget.allow(at: start), "command \(i) of the burst")
        }
        XCTAssertFalse(budget.allow(at: start))
        // Half a second refills ten commands at twenty per second.
        let later = start.addingTimeInterval(0.5)
        for _ in 0..<10 { XCTAssertTrue(budget.allow(at: later)) }
        XCTAssertFalse(budget.allow(at: later))
    }

    // MARK: - Wire: hello

    func testHelloCarriesFeaturesPassiveAndClientKind() throws {
        let hello = SiloControlHello(
            role: .phone, deviceName: "Home Assistant", deviceId: "ha-1",
            serverId: "srv", serverName: nil, supportedVersions: [2],
            features: [SiloControlFeature.closeReason, "something_newer"],
            passive: true, clientKind: SiloControlClientKind.integration
        )
        let decoded = try roundTrip(.hello(hello))
        XCTAssertEqual(decoded, .hello(hello))
        XCTAssertTrue(hello.supports(SiloControlFeature.closeReason))
        XCTAssertFalse(hello.supports(SiloControlFeature.multiController))
    }

    /// The hello an older phone sends (Android has no `serverIdentity` either).
    func testOldHelloDecodesWithNoFeatures() throws {
        let json = """
        {"type":"hello","v":2,"hello":{"role":"phone","deviceName":"Pixel","deviceId":"p1",
        "serverId":"srv","serverName":"Home","supportedVersions":[2]}}
        """
        guard case .hello(let hello) = try decode(json) else { return XCTFail("expected hello") }
        XCTAssertNil(hello.features)
        XCTAssertNil(hello.passive)
        XCTAssertFalse(hello.supports(SiloControlFeature.closeReason))
    }

    // MARK: - Wire: close

    /// Older peers get exactly the frame they always got.
    func testBareCloseHasNoPayload() throws {
        let object = try jsonObject(.close(reason: nil))
        XCTAssertEqual(object["type"] as? String, "close")
        XCTAssertNil(object["close"])
    }

    func testCloseReasonRoundTrips() throws {
        let object = try jsonObject(.close(reason: SiloControlCloseReason.replaced))
        XCTAssertEqual((object["close"] as? [String: Any])?["reason"] as? String, "replaced")
        XCTAssertEqual(try roundTrip(.close(reason: "replaced")), .close(reason: "replaced"))
    }

    func testCloseFromAnOlderPeerDecodes() throws {
        XCTAssertEqual(try decode(#"{"type":"close","v":2}"#), .close(reason: nil))
    }

    /// A malformed optional payload must not tear the session down: the
    /// close itself is what matters.
    func testCloseWithAnUnexpectedPayloadStillDecodes() throws {
        XCTAssertEqual(try decode(#"{"type":"close","v":2,"close":{"why":1}}"#), .close(reason: nil))
    }

    // MARK: - Wire: presence

    func testPresenceRoundTrips() throws {
        let object = try jsonObject(.presence(SiloControlPresence(passive: false)))
        XCTAssertEqual(object["type"] as? String, "presence")
        XCTAssertEqual((object["presence"] as? [String: Any])?["passive"] as? Bool, false)
        XCTAssertEqual(try roundTrip(.presence(SiloControlPresence(passive: true))),
                       .presence(SiloControlPresence(passive: true)))
    }

    // MARK: - Wire: handoff

    func testReplaceConfirmationCancelCarriesWhatIsPlaying() throws {
        let cancel = SiloControlHandoffCancel(
            requestId: "r1",
            reason: SiloControlHandoffCancelReason.replaceConfirmationRequired,
            message: "Alex is watching Dune on this TV.",
            nowPlaying: SiloControlNowPlayingSummary(
                contentId: "c1", title: "Dune", subtitle: nil,
                profileName: "Alex", controllerName: "Nathan's iPhone"
            )
        )
        XCTAssertEqual(try roundTrip(.handoffCancel(cancel)), .handoffCancel(cancel))
    }

    func testOldHandoffFramesDecodeWithoutTheNewFields() throws {
        let ready = """
        {"type":"handoff_ready","v":2,"handoffReady":{"requestId":"r1","serverId":"s",
        "profileId":"p","sessionExpiresAt":"2026-10-19T00:00:00Z","reused":false}}
        """
        guard case .handoffReady(let decodedReady) = try decode(ready) else { return XCTFail("expected ready") }
        XCTAssertNil(decodedReady.resumeToken)

        let cancel = """
        {"type":"handoff_cancel","v":2,"handoffCancel":{"requestId":"r1","reason":"handoff_failed"}}
        """
        guard case .handoffCancel(let decodedCancel) = try decode(cancel) else { return XCTFail("expected cancel") }
        XCTAssertNil(decodedCancel.nowPlaying)
    }

    func testOfferCarriesResumeTokenAndConfirmation() throws {
        let offer = SiloControlHandoffOffer(
            requestId: "r2", serverId: "s", serverURL: "https://silo.example", serverName: nil,
            profileId: "p", profileName: "Alex",
            resumeToken: "tok", replaceConfirmed: true, replacingContentId: "oak"
        )
        XCTAssertEqual(try roundTrip(.handoffOffer(offer)), .handoffOffer(offer))
    }

    #if os(tvOS)
    // MARK: - Standby screen

    func testStandbyLabelCountsOtherWaitingControllers() {
        XCTAssertEqual(TVControlStandbyState(controllerName: "Sam's Pixel").controllerLabel, "Sam's Pixel")
        XCTAssertEqual(
            TVControlStandbyState(controllerName: "Sam's Pixel", otherControllerCount: 1).controllerLabel,
            "Sam's Pixel and 1 other device"
        )
        XCTAssertEqual(
            TVControlStandbyState(controllerName: nil, otherControllerCount: 2).controllerLabel,
            "iPhone and 2 other devices"
        )
    }
    #endif

    // MARK: - Helpers

    private func summary(
        sequence: Int, hello: Bool = true, passive: Bool = false,
        authorized: Bool = true, handingOff: Bool = false
    ) -> Policy.ControllerSummary {
        Policy.ControllerSummary(id: UUID(), sequence: sequence, didReceiveHello: hello, passive: passive,
                                 isAuthorized: authorized, isHandingOff: handingOff)
    }

    private func roundTrip(_ message: SiloControlMessage) throws -> SiloControlMessage {
        try JSONDecoder().decode(SiloControlMessage.self, from: JSONEncoder().encode(message))
    }

    private func decode(_ json: String) throws -> SiloControlMessage {
        try JSONDecoder().decode(SiloControlMessage.self, from: Data(json.utf8))
    }

    private func jsonObject(_ message: SiloControlMessage) throws -> [String: Any] {
        let data = try JSONEncoder().encode(message)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

extension SiloControlMultiControllerTests {
    func testContextActionsSurviveTimerUpdatesButCannotBeReplayed() throws {
        var roster = SiloControlActionRoster()
        func publish(_ session: String, _ seconds: Int) -> [SiloControlContextAction] {
            roster.publish([.init(name: "skip_intro", occurrence: "10-60", remainingSeconds: seconds)],
                           session: session, content: "same-title")
        }
        let id = try XCTUnwrap(publish("a", 9).first?.id)
        let tick = try XCTUnwrap(publish("a", 8).first)
        XCTAssertEqual(tick.id, id)
        XCTAssertEqual(tick.remainingSeconds, 8)
        XCTAssertEqual(roster.take(id), "skip_intro")
        XCTAssertNil(roster.take(id))
        XCTAssertTrue(publish("a", 7).isEmpty)
        let replacement = try XCTUnwrap(publish("b", 9).first?.id)
        XCTAssertNotEqual(id, replacement)
        _ = roster.publish([], session: "b", content: "same-title")
        XCTAssertNotEqual(publish("b", 8).first?.id, replacement)
        XCTAssertNil(roster.take(replacement))
    }

    func testLateStopCannotFollowTheNextPlayerAndReceiptReplaysFirstOutcome() {
        var stop = SiloControlCommand.stop
        XCTAssertTrue(stop.targets(session: "old"))
        stop.sessionId = "old"
        XCTAssertTrue(stop.targets(session: "old"))
        XCTAssertFalse(stop.targets(session: nil))
        XCTAssertFalse(stop.targets(session: "new"))
        var receipts = SiloControlReceiptLog()
        receipts.record(.init(commandId: "stop", accepted: true))
        receipts.record(.init(commandId: "stop", accepted: false))
        XCTAssertEqual(receipts["stop"]?.accepted, true)
        for n in 0..<64 { receipts.record(.init(commandId: String(n), accepted: true)) }
        XCTAssertNil(receipts["stop"])
        XCTAssertEqual(receipts["63"]?.accepted, true)
        receipts.resetIfChanged(session: "replacement")
        XCTAssertNil(receipts["63"])
    }

    func testDuplicateReplaysOnlyForTheSameSessionAndNeverHearsSomethingElse() {
        var receipts = SiloControlReceiptLog()
        var budget = Policy.CommandBudget()
        let now = Date()
        var pause = SiloControlCommand.pause
        pause.sessionId = "first"
        receipts.resetIfChanged(session: "first")
        let receipt = SiloControlCommandReceipt(commandId: "known", accepted: true)
        receipts.record(receipt)
        for _ in 0..<Int(Policy.CommandBudget.burst) { _ = budget.allow(at: now) }
        XCTAssertEqual(receipts.admit(pause, receiptId: "known", session: "first", budget: &budget, at: now), .replay(receipt))
        XCTAssertEqual(receipts.admit(pause, receiptId: "known", session: "first", budget: &budget, at: now), .ignored)
        let later = now.addingTimeInterval(5)
        XCTAssertEqual(receipts.admit(pause, receiptId: "known", session: "first", budget: &budget, at: later), .replay(receipt))
        XCTAssertNotEqual(receipts.admit(pause, receiptId: "known", session: "next", budget: &budget, at: later), .replay(receipt))
    }

    /// Whatever a phone sends, and however fast, the TV answers and stores
    /// little. Every command in here gets there within ten seconds.
    func testAFloodOfCommandsGetsFewAnswersAndLeavesLittleBehind() {
        enum Flood: CaseIterable { case newIds, oneId, longIds, noIds }
        let long = String(repeating: "x", count: 10_000)
        for flood in Flood.allCases {
            var receipts = SiloControlReceiptLog(), budget = Policy.CommandBudget()
            var answers = 0, performed = 0, refusals = 0
            let start = Date()
            for n in 0..<10_000 {
                let id: String? = switch flood {
                case .newIds: UUID().uuidString
                case .oneId: "same"
                case .longIds: long + String(n)
                case .noIds: nil
                }
                switch receipts.admit(.pause, receiptId: id, session: nil, budget: &budget,
                                      at: start.addingTimeInterval(Double(n) / 1_000)) {
                case .ignored: continue
                case .perform:
                    performed += 1
                    if let id { receipts.record(.init(commandId: id, accepted: true)) }
                case .rateLimited: refusals += 1
                default: break
                }
                answers += 1
            }
            let within = Int(Policy.CommandBudget.burst + 10 * Policy.CommandBudget.perSecond)
            XCTAssertLessThanOrEqual(answers, within + 10, "\(flood)")
            XCTAssertLessThanOrEqual(refusals, 10, "\(flood)")
            XCTAssertLessThanOrEqual(receipts.recent.count, 64, "\(flood)")
            XCTAssertTrue(receipts.recent.allSatisfy { $0.commandId.utf8.count <= 64 }, "\(flood)")
            switch flood {
            case .newIds, .noIds: XCTAssertGreaterThanOrEqual(performed, within - 1, "\(flood)")
            case .oneId: XCTAssertEqual(performed, 1)
            case .longIds: XCTAssertEqual(performed, 0)
            }
        }
    }

    func testTaggedCommandAndReceiptKeepLANWireSpelling() throws {
        let command = Data(#"{"v":2,"type":"control","control":{"name":"context_action","commandId":"tap","sessionId":"old","value":"offer"}}"#.utf8)
        guard case let .control(payload) = try JSONDecoder().decode(SiloControlMessage.self, from: command) else {
            return XCTFail("expected context action")
        }
        XCTAssertEqual(payload.sessionId, "old")
        XCTAssertEqual(payload.name, .contextAction)
        XCTAssertEqual(payload.value, "offer")
        let receipt = SiloControlCommandReceipt(commandId: try XCTUnwrap(payload.commandId), accepted: false, code: "command_failed")
        let data = try JSONEncoder().encode(SiloControlMessage.commandReceipt(receipt))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "command_receipt")
        XCTAssertEqual((json["commandReceipt"] as? [String: Any])?["commandId"] as? String, "tap")
    }

    func testPanelFollowsOnlyTheSelectedPlaybackAcrossRosterChanges() {
        func device(_ id: String, _ session: String?, content: String = "movie", file: String = "42",
                    group: String? = nil, leader: Bool = false) -> SiloRemoteDevice {
            SiloRemoteDevice(id: id, name: id, platform: "tvos", sessionId: session,
                             contentId: session == nil ? nil : content, fileId: session == nil ? nil : file,
                             position: nil, paused: nil, groupId: group, leader: leader)
        }
        func roster(_ devices: SiloRemoteDevice...) -> SiloRemoteSnapshot {
            SiloRemoteSnapshot(selfId: "phone", revision: 2, serverMs: 1, devices: devices,
                               groups: [], commands: [], operations: [])
        }
        let a = device("a", "old")
        let idle = device("a", nil)
        let other = device("b", "other", content: "documentary", file: "99")
        let stopped = roster(idle, other)
        let previous = roster(a, other).selection(for: a)
        XCTAssertNil(stopped.selectedDevice(previous, preferredSession: "old"))
        XCTAssertNil(stopped.selectedDevice(nil, preferredSession: "old"))
        XCTAssertEqual(stopped.selectedDevice(nil, preferredSession: nil)?.id, "b")
        XCTAssertEqual(roster(device("a", "next", content: "episode", file: "7"), other)
            .selectedDevice(previous, preferredSession: "old")?.id, "a")

        let ready = roster(a, device("b", nil), device("c", nil))
        let move = SiloRemoteOperation(action: "move", sourceId: "a", sessionId: "old", targetIds: ["b"])
        let moving = ready.selection(for: a, pending: move)
        let moved = device("b", "new")
        XCTAssertNil(roster(idle, device("b", nil)).selectedDevice(moving, preferredSession: nil))
        XCTAssertEqual(roster(idle, moved).selectedDevice(moving, preferredSession: nil)?.id, "b")
        XCTAssertEqual(roster(moved).selectedDevice(ready.selection(for: a), preferredSession: nil)?.id, "b")
        let stop = SiloRemoteOperation(action: "stop_all", sourceId: "a", sessionId: "old")
        XCTAssertNil(roster(moved).selectedDevice(ready.selection(for: a, pending: stop), preferredSession: nil))
        XCTAssertNil(roster(device("c", "new")).selectedDevice(moving, preferredSession: nil))
        XCTAssertNil(roster(device("b", "new", file: "43")).selectedDevice(moving, preferredSession: nil))
        // Another TV plays something else, or the same title for itself.
        for busy in [other, device("c", "second")] {
            let c = SiloRemoteDevice(id: "c", name: "c", platform: "tvos", sessionId: "c", contentId: busy.contentId,
                                     fileId: busy.fileId, position: nil, paused: nil, groupId: nil, leader: nil)
            XCTAssertEqual(roster(idle, moved, c).selectedDevice(moving, preferredSession: nil)?.id, "b")
            XCTAssertNil(roster(idle, device("b", nil), c).selectedDevice(moving, preferredSession: nil), "still on its way")
            XCTAssertNil(roster(idle, moved, c).selectedDevice(nil, preferredSession: nil), "the viewer chooses")
        }
        // An existing independent session is not a move, even on the exact same file.
        XCTAssertNil(roster(moved).selectedDevice(roster(a, moved).selection(for: a), preferredSession: nil))

        let group = roster(device("a", "old", group: "g"), device("b", "new", group: "g", leader: true))
        XCTAssertEqual(group.selectedDevice(previous, preferredSession: nil)?.id, "a")
        let member = group.selection(for: group.devices[0])
        XCTAssertEqual(roster(idle, moved).selectedDevice(member, preferredSession: nil)?.id, "b")
    }

    /// Saving a group replaces its members, and the roster has no device for one
    /// that is asleep. The server refuses a sleeping device no group names.
    func testSavingAGroupKeepsItsSleepingRooms() {
        func room(_ id: String) -> SiloRemoteDevice {
            SiloRemoteDevice(id: id, name: id, platform: "tvos", sessionId: nil, contentId: nil, fileId: nil,
                             position: nil, paused: nil, groupId: nil, leader: nil)
        }
        let opened = SiloRemoteSnapshot.Group(id: "g", name: "Evening", deviceIds: ["den", "asleep"])
        func saved(_ rooms: Set<String>, editing group: SiloRemoteSnapshot.Group?, now: [String]? = nil) -> [String] {
            SiloRemoteSnapshot(
                selfId: "phone", revision: 1, serverMs: 1, devices: [room("den"), room("loft")],
                groups: [.init(id: "g", name: "Evening", deviceIds: now ?? opened.deviceIds)], commands: [], operations: []
            ).members(rooms, editing: group)
        }
        XCTAssertEqual(saved(["den", "asleep"], editing: opened), ["den", "asleep"])
        XCTAssertEqual(saved(["loft", "asleep"], editing: opened), ["loft", "asleep"])
        XCTAssertEqual(saved(["den"], editing: opened), ["den"], "turned off before it fell asleep")
        XCTAssertEqual(saved(["den", "asleep"], editing: nil), ["den"], "a new group")
        XCTAssertEqual(saved(["den", "asleep"], editing: opened, now: ["den", "asleep", "added"]),
                       ["den", "asleep", "added"], "another device added one that sleeps")
    }

    /// The command does not say which group it is for.
    func testAStartJoinsTheScreensItWasWrittenFor() throws {
        func device(_ id: String, _ position: Double, paused: Bool = false, group: String? = nil, leader: Bool? = nil,
                    file: String = "42") -> SiloRemoteDevice {
            SiloRemoteDevice(id: id, name: id, platform: "tvos", sessionId: id, contentId: "movie", fileId: file,
                             position: position, paused: paused, groupId: group, leader: leader)
        }
        func joined(_ devices: SiloRemoteDevice..., source: String? = nil) throws -> String? {
            let command = try HTTPClient.makeJSONDecoder().decode(SiloRemoteCommand.self, from: Data("""
            {"id":"c","operation_id":"o","operation_action":"add","action":"start","content_id":"movie","file_id":"42",
             "position":100\(source.map { #","source_name":"\#($0)""# } ?? "")}
            """.utf8))
            return SiloRemoteSnapshot(selfId: "a", revision: 1, serverMs: 1, devices: devices, groups: [], commands: [], operations: [])
                .joined(by: command, at: 103)?.id
        }
        let group = [device("b", 103, group: "g", leader: true), device("c", 103, group: "g", leader: false)]
        // Where the command was, but paused and no part of it.
        XCTAssertEqual(try joined(device("d", 100, paused: true), group[0], group[1]), "b")
        XCTAssertEqual(try joined(device("d", 103), group[0], group[1], source: "c"), "b", "the name breaks a tie")
        XCTAssertEqual(try joined(device("d", 900), device("e", 104), source: "d"), "e", "and does nothing else")
        XCTAssertNil(try joined(device("d", 900), device("e", 200)))
        // The start took long to get here, and only one screen plays this file.
        XCTAssertEqual(try joined(device("d", 103, file: "43"), device("e", 160)), "e")
        // The source has left, and someone else happens to watch the same.
        XCTAssertNil(try joined(device("e", 103, paused: true)))
        XCTAssertNil(try joined(device("e", 703)))
    }

    func testMovePinsAttemptPositionAndTracksToOneFile() throws {
        let wire = """
        {"self_id":"phone","revision":2,"server_ms":123,"groups":[],"operations":[],
         "devices":[{"id":"phone","name":"This device","platform":"ios"},
                    {"id":"tv","name":"Living room","platform":"tvos","session_id":"active","file_id":"42"}],
         "commands":[{"id":"cmd","action":"start","operation_id":"op","content_id":"episode","file_id":"42",
                      "playback_attempt_id":"e0bbe0ae-4d00-4e40-9f20-3eee628a7ee6","position":0,"paused":true,
                      "audio_track_id":"file:42:audio:1","subtitles_off":true}]}
        """
        func decode(_ json: String) throws -> SiloRemoteSnapshot {
            try HTTPClient.makeJSONDecoder().decode(SiloRemoteSnapshot.self, from: Data(json.utf8))
        }
        let snapshot = try decode(wire)
        XCTAssertEqual(snapshot.sources.map(\.id), ["tv"])
        XCTAssertEqual(snapshot.local?.isIdle, true)
        let command = try XCTUnwrap(snapshot.commands.first)
        let selection = UUID()
        let launch = try XCTUnwrap(command.launch(selection: selection))
        XCTAssertEqual(launch.selection, selection)
        XCTAssertEqual(launch.attemptId, command.playbackAttemptId)
        XCTAssertTrue(launch.paused)
        XCTAssertEqual(launch.subtitleIndex, -1)
        XCTAssertEqual(command.position, 0)
        XCTAssertEqual(command.track(command.audioTrackId, kind: "audio"), 1)
        let wrong = try decode(wire.replacingOccurrences(of: "file:42:", with: "file:43:"))
        XCTAssertNil(wrong.commands.first?.launch(selection: selection))
    }
}
