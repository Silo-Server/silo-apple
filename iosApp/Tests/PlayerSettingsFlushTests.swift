import XCTest
@testable import Silo

/// Behaviour tests for the player's settings sync: the debounce window, the
/// bounded retry of a key's latest value and the hold after it (owner decision
/// D4), and the typed defaults that replaced the legacy empty-string guard.
///
/// Everything runs against a fake transport — no network, no singleton — so the
/// failure modes that matter (a write dropped on a 500, a retry that never
/// stops, a default-ON toggle flipping off on refresh) are reproducible
/// rather than dependent on a server being reachable.
///
/// Main-actor isolated because `PlayerSettings` is: its setters and its refresh
/// run where the UI calls them. The flusher itself is not, which is the point —
/// its queue is lock-guarded so a setter never has to hop actors to enqueue.
@MainActor
final class PlayerSettingsFlushTests: XCTestCase {

    // MARK: - Debounce

    func testRapidEditsToOneKeyCollapseToASingleWrite() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(40))

        // A slider drag: one value per frame, only the last one matters.
        for speed in [1.25, 1.5, 1.75, 2.0] {
            flusher.enqueue(.playerPlaybackSpeed, value: .double(speed))
        }
        await flusher.flushNow()

        let writes = transport.writes()
        XCTAssertEqual(writes.count, 1, "the debounce window must coalesce a drag into one write")
        XCTAssertEqual(writes.first?.value, .double(2.0), "the value the user stopped on must win")
    }

    func testDebounceDelaysTheWriteUntilTheWindowElapses() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(150))

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        // Well inside the window: the timer is armed and nothing has been sent.
        XCTAssertTrue(flusher.hasArmedDebounce)
        XCTAssertTrue(transport.writes().isEmpty, "a write must not leave before the debounce elapses")

        try await waitUntil("the debounced write lands") { transport.writes().count == 1 }
        XCTAssertEqual(transport.writes().first?.key, .playerHdrEnabled)
    }

    func testEditsToDifferentKeysInOneWindowAllSend() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(40))

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        flusher.enqueue(.playbackAutoSkipIntro, value: .bool(true))
        flusher.enqueue(.playerVideoGravity, value: .string("fill"))
        await flusher.flushNow()

        XCTAssertEqual(Set(transport.writes().map(\.key)),
                       [.playerHdrEnabled, .playbackAutoSkipIntro, .playerVideoGravity],
                       "coalescing is per key, not across the whole queue")
    }

    func testAQueuedKeyOutsideThePreferredPlayerOrderStillDrains() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))

        // The queue is generic over SettingKey. The fixed player list controls
        // preferred ordering, but must not become an accidental allowlist.
        flusher.enqueue(.playbackSubtitleLanguage, value: .string("ja"))
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.key), [.playbackSubtitleLanguage])
        XCTAssertFalse(flusher.hasPendingWrites)
    }

    func testFlushNowBypassesTheDebounceWindow() async throws {
        let transport = FakeSettingsTransport()
        // A window far longer than this test would wait for.
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))

        flusher.enqueue(.playerSeekCacheEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().count, 1, "an explicit flush must not wait out the window")
    }

    /// The debounced write must not run inside a task it has cancelled.
    ///
    /// The debounce timer drains through a path that doesn't cancel its own
    /// task; a cancelled task makes `URLSession` fail the write with
    /// `NSURLErrorCancelled`, so the write would only land on a backoff retry.
    /// The fake fails a cancelled send the same way.
    func testTheDebouncedWriteDoesNotRunUnderACancelledTask() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(40),
            // A retry window long enough that a first-attempt failure could not
            // be papered over by a retry landing inside the wait below.
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .seconds(10), maximum: .seconds(10))
        )

        // Only the timer fires this: no explicit flushNow anywhere.
        flusher.enqueue(.playerHdrEnabled, value: .bool(false))

        try await waitUntil("the debounced write lands") { transport.writes().count == 1 }
        XCTAssertEqual(transport.cancelledAttemptCount(), 0,
                       "the debounce timer cancelled the task its own writes run in")
        XCTAssertFalse(flusher.hasPendingWrites,
                       "the first attempt must succeed, not be rescued by a backoff retry")
    }

    /// The same guarantee for a clear, which takes the other branch of `send`.
    func testTheDebouncedDeleteDoesNotRunUnderACancelledTask() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(40),
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .seconds(10), maximum: .seconds(10))
        )

        flusher.enqueueDelete(.playbackSubtitleAppearance)

        try await waitUntil("the debounced delete lands") { transport.deletes().count == 1 }
        XCTAssertEqual(transport.cancelledAttemptCount(), 0)
        XCTAssertFalse(flusher.hasPendingWrites)
    }

    /// A newer edit inside the window replaces the timer, and only one flush
    /// runs — the fix must not turn a re-armed window into two drains.
    func testReArmingTheWindowStillCollapsesToOneWrite() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(100))

        flusher.enqueue(.playerAudioSyncMs, value: .int(100))
        // Let the first timer start sleeping, well inside its window.
        try await Task.sleep(for: .milliseconds(10))
        flusher.enqueue(.playerAudioSyncMs, value: .int(200))

        try await waitUntil("the debounced drain finishes") {
            transport.writes().count == 1 && !flusher.hasPendingWrites
        }
        XCTAssertFalse(flusher.hasArmedDebounce, "no timer is left to fire a second drain")
        XCTAssertFalse(flusher.hasArmedRetry)
        XCTAssertEqual(transport.writes().map(\.value), [.int(200)])
        XCTAssertEqual(transport.cancelledAttemptCount(), 0)
    }

    func testAnExplicitFlushDoesNotCancelARetryThatAlreadyStartedDraining() async throws {
        let transport = FakeSettingsTransport()
        transport.writeDelay = .milliseconds(80)
        transport.failNextWrites(1, with: .server(status: 503, code: nil, message: nil))
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            retryPolicy: .init(
                maximumAutomaticRetries: 2,
                base: .milliseconds(30),
                maximum: .milliseconds(30)
            )
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertTrue(flusher.hasPendingWrites, "precondition: the first attempt failed")

        transport.onAttemptStart = {
            Task { await flusher.flushNow() }
        }

        try await waitUntil("the retry lands without cancellation") {
            !flusher.hasPendingWrites && transport.writes().count == 2
        }
        XCTAssertEqual(
            transport.cancelledAttemptCount(),
            0,
            "flushNow must not cancel the retry task after that task has entered drain()"
        )
    }

    // MARK: - Durability

    /// An edit still inside the debounce window when the process dies must
    /// survive it. The window is 750 ms of in-memory-only queue, and neither
    /// lifecycle notification closes the hole: macOS terminates on Cmd-Q
    /// without waiting on the flush `willResignActive` starts, and a suspended
    /// iOS app killed from the switcher is never told at all.
    func testAnEditInsideTheWindowSurvivesProcessDeath() async throws {
        let journal = InMemoryWriteJournal()
        let dying = PlayerSettingsFlusher(
            transport: FakeSettingsTransport(),
            debounce: .seconds(30),
            journal: journal
        )
        dying.enqueue(.playerPlaybackSpeed, value: .double(1.5))

        // Relaunch: a fresh flusher over the same journal, nothing shared in
        // memory.
        let transport = FakeSettingsTransport()
        let relaunched = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(10),
            journal: journal
        )
        XCTAssertTrue(relaunched.hasPendingWrites, "the queue must outlive the process")
        await relaunched.flushNow()

        let writes = transport.writes()
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.value, .double(1.5))
    }

    /// A write killed between the request leaving and its response arriving is
    /// in neither `pending` nor the drain's snapshot, so the journal has to
    /// describe it too.
    func testAWriteInterruptedMidRequestIsStillOwed() async throws {
        let journal = InMemoryWriteJournal()
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        var journalledMidFlight: [SettingKey: PendingSettingWrite] = [:]
        transport.onWrite = { _ in
            journalledMidFlight = journal.load()
        }
        flusher.enqueue(.playerVideoGravity, value: .string("fill"))
        await flusher.flushNow()

        XCTAssertEqual(journalledMidFlight[.playerVideoGravity]?.operation, .set(.string("fill")),
                       "an in-flight op must stay on disk until it is acknowledged")
        XCTAssertTrue(journal.load().isEmpty, "a settled op must be cleared from the journal")
    }

    /// A restored op is superseded by a newer edit to the same key rather than
    /// resurrecting the value the user has already replaced.
    func testARestoredOpIsSupersededByANewerEditToTheSameKey() async throws {
        let journal = InMemoryWriteJournal()
        journal.stored = [
            .playerAudioSyncMs: PendingSettingWrite(operation: .set(.int(-500))),
        ]
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )
        XCTAssertEqual(flusher.unsettledScopedValues().mapValues(\.value), [.playerAudioSyncMs: .int(-500)],
                       "precondition: the previous run's op was restored")

        flusher.enqueue(.playerAudioSyncMs, value: .int(250))
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.value), [.int(250)],
                       "the newer edit must replace the restored one, not queue behind it")
    }

    /// The journal is partitioned by (server, profile, device), and the app-wide
    /// flusher is constructed long before any of those are known — so `init`'s
    /// restore can come up empty for a queue that is nonetheless owed. The
    /// refresh that runs after sign-in has to look again.
    func testARestoreAfterTheScopeBecomesKnownPicksUpTheQueue() async throws {
        let journal = InMemoryWriteJournal()
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )
        XCTAssertFalse(flusher.hasPendingWrites, "precondition: nothing was readable at construction")

        // The scope resolved, and the journal now answers with what it holds.
        journal.stored = [
            .playerHdrEnabled: PendingSettingWrite(operation: .set(.bool(false))),
        ]
        flusher.restorePendingWrites()
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.value), [.bool(false)])
    }

    /// The queue is addressed to one (server, profile, device) triple. Replaying
    /// it under a different one would write the previous profile's choice onto
    /// the current profile.
    func testAQueuePersistedUnderAnotherScopeIsNotReplayed() async throws {
        let suiteName = "settings-journal-scope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scope = LockedScopeValue("server-a|profile-1|device")
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            scopeProvider: { scope.value }
        )

        journal.save([.playerHdrEnabled: PendingSettingWrite(operation: .set(.bool(false)))])
        XCTAssertFalse(journal.load().isEmpty, "precondition: it is readable in its own scope")

        scope.value = "server-a|profile-2|device"
        XCTAssertTrue(journal.load().isEmpty, "another profile's queue must not be adopted")
    }

    func testAnInMemoryFailureDoesNotCrossAProfileSwitch() async throws {
        let suiteName = "settings-journal-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let scope = LockedScopeValue("server-a|profile-1|device")
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .profileRequired)
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertTrue(flusher.hasPendingWrites, "precondition: profile 1 still owes the write")

        scope.value = "server-a|profile-2|device"
        flusher.restorePendingWrites()
        transport.succeedFromNowOn()
        await flusher.flushNow()
        XCTAssertEqual(
            transport.writes().count,
            1,
            "profile 1's in-memory operation must not be sent with profile 2's headers"
        )

        scope.value = "server-a|profile-1|device"
        flusher.restorePendingWrites()
        await flusher.flushNow()
        XCTAssertEqual(transport.writes().count, 2, "the original scope must still be able to replay its journal")
    }

    func testAProfileSwitchDuringDrainPreservesTheNewScopesSameKeyWrite() async throws {
        let suiteName = "settings-journal-inflight-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let firstScope = "server-a|profile-1|device"
        let secondScope = "server-a|profile-2|device"
        let scope = LockedScopeValue(firstScope)
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        transport.onAttemptStart = {
            guard scope.value == firstScope else { return }
            scope.value = secondScope
            journal.save([
                .playerHdrEnabled: PendingSettingWrite(
                    operation: .set(.bool(true)),
                    scopeIdentifier: secondScope
                ),
            ])
            flusher.restorePendingWrites()
        }

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertEqual(
            transport.writes().map(\.value),
            [.bool(false), .bool(true)],
            "an old scope's in-flight key must not erase the new scope's journal entry for that key"
        )
        XCTAssertTrue(journal.load().isEmpty, "the new scope's write should be retired after it lands")
    }

    func testASettledDeleteIsRetiredFromItsOriginalScopeAfterAProfileSwitch() async throws {
        let suiteName = "settings-journal-delete-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let firstScope = "server-a|profile-1|device"
        let secondScope = "server-a|profile-2|device"
        let scope = LockedScopeValue(firstScope)
        let profile = LockedScopeValue("profile-1")
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            profileProvider: { profile.value },
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        await transport.writeGate.block()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueueDelete(.playerHdrEnabled)
        let flush = Task { await flusher.flushNow() }
        await transport.writeGate.waitUntilEntered()

        // The DELETE passed the flusher's scope check and is now inside the
        // transport. Switch profiles and keep a same-key write in profile 2;
        // retiring profile 1 must neither erase nor replace it.
        scope.value = secondScope
        profile.value = "profile-2"
        journal.save([
            .playerHdrEnabled: PendingSettingWrite(
                operation: .set(.bool(true)),
                scopeIdentifier: secondScope,
                profileId: "profile-2"
            ),
        ])
        flusher.restorePendingWrites()

        await transport.writeGate.release()
        await flush.value

        XCTAssertEqual(transport.deletes(), [.playerHdrEnabled])
        XCTAssertEqual(transport.writes().map(\.value), [.bool(true)])
        XCTAssertEqual(transport.writes().map(\.profileId), ["profile-2"])

        scope.value = firstScope
        profile.value = "profile-1"
        XCTAssertTrue(
            journal.load().isEmpty,
            "the acknowledged DELETE must be removed from profile 1's partition"
        )
        flusher.restorePendingWrites()
        await flusher.flushNow()
        XCTAssertEqual(
            transport.deletes(),
            [.playerHdrEnabled],
            "returning to profile 1 must not replay the settled DELETE"
        )
    }

    func testAScopeMismatchBeforeSendLeavesTheOperationInItsOriginalJournal() async throws {
        let suiteName = "settings-journal-unsent-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let firstScope = "server-a|profile-1|device"
        let scope = LockedScopeValue(firstScope)
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueueDelete(.playerHdrEnabled)
        scope.value = "server-a|profile-2|device"
        await flusher.flushNow()
        XCTAssertTrue(transport.deletes().isEmpty, "the mismatched operation must not be sent")

        scope.value = firstScope
        XCTAssertEqual(journal.load()[.playerHdrEnabled]?.operation, .delete)
        flusher.restorePendingWrites()
        await flusher.flushNow()
        XCTAssertEqual(
            transport.deletes(),
            [.playerHdrEnabled],
            "an unattempted operation must remain available in its captured partition"
        )
    }

    func testAWriteKeepsTheProfileCapturedBeforeItsTransportSuspends() async throws {
        let suiteName = "settings-journal-profile-binding-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let firstScope = "server-a|profile-1|device"
        let secondScope = "server-a|profile-2|device"
        let scope = LockedScopeValue(firstScope)
        let profile = LockedScopeValue("profile-1")
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            profileProvider: { profile.value },
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        transport.currentProfileId = { profile.value }
        transport.onAttemptStart = {
            // The flusher's pre-send scope check has already passed. Model the
            // profile picker changing the session while the API call is
            // suspended before it resolves X-Profile-Id.
            scope.value = secondScope
            profile.value = "profile-2"
        }
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertEqual(
            transport.writes().first?.profileId,
            "profile-1",
            "a queued operation must not resolve its profile from a newer session after suspension"
        )
    }

    // MARK: - Desired-state writes

    func testReEnqueueingTheIdenticalValueSendsOneWrite() async throws {
        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))

        // A UI that re-emits its current value (a Binding round-trip, a
        // re-render) asks for the same desired state, not a second write.
        flusher.enqueue(.playerAudioSyncMs, value: .int(100))
        flusher.enqueue(.playerAudioSyncMs, value: .int(100))
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.value), [.int(100)])
    }

    /// Journals written by builds that sent mutation ids must still restore
    /// after the upgrade; the id is simply ignored.
    func testAJournalEntryFromAnEarlierBuildStillRestores() async throws {
        let suiteName = "settings-journal-legacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scope = "server-a|profile-1|device"
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            profileProvider: { "profile-1" },
            scopeProvider: { scope }
        )
        defaults.set(Data("""
        {"player.hdr_enabled":{"operation":{"set":{"_0":false}},"mutationId":"8C1F9A2E-0000-4000-8000-000000000001",
         "scopeIdentifier":"\(scope)","profileId":"profile-1"}}
        """.utf8), forKey: "player.pendingDeviceSettingWrites.\(scope)")

        let transport = FakeSettingsTransport()
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30), journal: journal)
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.value), [.bool(false)])
        XCTAssertEqual(transport.writes().map(\.profileId), ["profile-1"])
        XCTAssertTrue(journal.load().isEmpty)
    }

    // MARK: - Retry

    func testATransientFailureStaysQueuedAndRetriesTheSameValue() async throws {
        let transport = FakeSettingsTransport()
        // One 500, then success.
        transport.failNextWrites(1, with: .server(status: 503, code: "unavailable", message: nil))
        // Let the failure return, but hold its automatic retry until the
        // pending-state assertion runs, even if the main actor resumes late.
        await transport.writeGate.block(afterUnblockedEntries: 1)
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .milliseconds(30), maximum: .milliseconds(60))
        )

        flusher.enqueue(.playerDolbyVisionEnabled, value: .bool(false))
        await flusher.flushNow()

        // The op survived its failure rather than being dropped.
        XCTAssertTrue(flusher.hasPendingWrites, "a 5xx must not discard the user's setting")

        try await waitUntil("the automatic retry reaches the transport") {
            await transport.writeGate.hasBlockedEntry
        }
        await transport.writeGate.release()
        try await waitUntil("the automatic retry lands") { transport.writes().count == 2 }
        let writes = transport.writes()
        XCTAssertEqual(writes[1].value, .bool(false))
        // The transport records the write before the flusher settles it, so
        // wait for the queue rather than asserting the instant it lands.
        try await waitUntil("a successful retry clears the queue") { !flusher.hasPendingWrites }
    }

    func testAContractRejectionDropsTheWriteInsteadOfRetryingForever() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(10, with: .invalidValue(message: "not in enum"))
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(20),
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .milliseconds(20), maximum: .milliseconds(40))
        )

        flusher.enqueue(.playerVideoGravity, value: .string("nonsense"))
        await flusher.flushNow()

        XCTAssertFalse(flusher.hasPendingWrites,
                       "a value the contract refuses would fail identically forever")
        XCTAssertFalse(flusher.hasArmedRetry, "no timer may keep hammering it")
        XCTAssertEqual(transport.writes().count, 1)
    }

    func testAMissingProfileHoldsTheWriteWithoutSpinning() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(10, with: .profileRequired)
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(20),
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .milliseconds(20), maximum: .milliseconds(40))
        )

        flusher.enqueue(.playbackAutoPlayNext, value: .bool(false))
        await flusher.flushNow()

        // Held: only picking a profile fixes this, and dropping it would lose a
        // choice the user already made.
        XCTAssertTrue(flusher.hasPendingWrites)
        XCTAssertFalse(flusher.hasArmedRetry, "a precondition failure must not arm a backoff timer")
        XCTAssertEqual(transport.writes().count, 1)
    }

    func testExhaustingAutomaticRetriesHoldsTheKey() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(100, with: .transport(description: "offline"))
        let journal = InMemoryWriteJournal()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(10),
            retryPolicy: .init(maximumAutomaticRetries: 2, base: .milliseconds(20), maximum: .milliseconds(20)),
            journal: journal
        )

        flusher.enqueue(.playerSubtitleSyncMs, value: .int(-250))
        await flusher.flushNow()
        try await waitUntil("both automatic retries run") { transport.writes().count == 3 }
        // The fake records an attempt before the drain settles its held state.
        try await waitUntil("the key is held", timeout: .seconds(10)) { flusher.heldKeys == [.playerSubtitleSyncMs] }

        // Budget spent: the change is kept, on disk too, and nothing sends it
        // on its own — not even an explicit flush.
        XCTAssertFalse(flusher.hasArmedRetry)
        await flusher.flushNow()
        XCTAssertEqual(transport.writes().count, 3, "a held change must not be replayed on its own")
        XCTAssertTrue(flusher.hasPendingWrites, "an exhausted budget must not drop the write")
        XCTAssertEqual(journal.load()[.playerSubtitleSyncMs]?.isHeld, true)
        XCTAssertEqual(flusher.unsettledScopedValues().mapValues(\.value), [.playerSubtitleSyncMs: .int(-250)])

        // "Try Again" sends it with a fresh budget.
        transport.succeedFromNowOn()
        await flusher.retryHeldChanges()
        XCTAssertEqual(transport.writes().map(\.value).last, .int(-250))
        XCTAssertEqual(transport.writes().count, 4)
        XCTAssertFalse(flusher.hasPendingWrites)
        XCTAssertTrue(flusher.heldKeys.isEmpty)
    }

    func testDiscardingAHeldChangeForgetsItHereAndOnDisk() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(100, with: .server(status: 503, code: nil, message: nil))
        let journal = InMemoryWriteJournal()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            retryPolicy: .init(maximumAutomaticRetries: 0),
            journal: journal
        )
        let reported = LockedKeys()
        flusher.observeHeldKeys { reported.set($0) }

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertEqual(flusher.heldKeys, [.playerHdrEnabled])
        XCTAssertEqual(reported.value, [.playerHdrEnabled])

        flusher.discardHeldChanges()

        XCTAssertFalse(flusher.hasPendingWrites)
        XCTAssertTrue(journal.load().isEmpty)
        XCTAssertEqual(reported.value, [])
        transport.succeedFromNowOn()
        await flusher.flushNow()
        XCTAssertEqual(transport.writes().count, 1, "a discarded change is never sent")
    }

    func testANewEditReplacesAHeldChangeAndOtherKeysKeepFlowing() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .transport(description: "offline"))
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            retryPolicy: .init(maximumAutomaticRetries: 0)
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertEqual(flusher.heldKeys, [.playerHdrEnabled])

        // Another key is not held back by the held one.
        flusher.enqueue(.playbackAutoSkipCredits, value: .bool(true))
        await flusher.flushNow()
        XCTAssertEqual(transport.writes().map(\.key), [.playerHdrEnabled, .playbackAutoSkipCredits])
        XCTAssertEqual(flusher.heldKeys, [.playerHdrEnabled])

        // Setting the held key again is the user asking for a new try.
        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()
        XCTAssertEqual(transport.writes().map(\.key).last, .playerHdrEnabled)
        XCTAssertTrue(flusher.heldKeys.isEmpty)
        XCTAssertFalse(flusher.hasPendingWrites)
    }

    func testARefusedWriteIsReportedOnceAndDropped() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .server(status: 403, code: "forbidden", message: nil))
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))
        let rejected = LockedKeys()
        flusher.observeRejections { rejected.append($0) }

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertFalse(flusher.hasPendingWrites)
        XCTAssertEqual(rejected.value, [.playerHdrEnabled])
        XCTAssertTrue(flusher.heldKeys.isEmpty)
    }

    func testAnOwnerChangeWaitsForTheNextTriggerWithoutATimer() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .ownerChanged)
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .milliseconds(20),
            retryPolicy: .init(maximumAutomaticRetries: 3, base: .milliseconds(20), maximum: .milliseconds(40))
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertFalse(flusher.hasArmedRetry, "an owner change must not arm a backoff timer")
        XCTAssertEqual(transport.writes().count, 1)
        XCTAssertTrue(flusher.hasPendingWrites, "the change still belongs to this partition")
        XCTAssertTrue(flusher.heldKeys.isEmpty)
    }

    func testANewerValueDuringADrainIsNotOverwrittenByTheFailedOne() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .server(status: 500, code: nil, message: nil))
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            retryPolicy: .init(maximumAutomaticRetries: 2, base: .milliseconds(20), maximum: .milliseconds(20))
        )

        // First value fails; a second is enqueued and succeeds in the same
        // drain, because the drain loops until the queue comes back empty.
        flusher.enqueue(.playerAudioSyncMs, value: .int(100))
        transport.onWrite = { [weak flusher] write in
            guard write.value == .int(100) else { return }
            flusher?.enqueue(.playerAudioSyncMs, value: .int(300))
        }
        await flusher.flushNow()

        XCTAssertEqual(transport.writes().map(\.value), [.int(100), .int(300)])
        XCTAssertFalse(
            flusher.hasPendingWrites,
            "the settled newer op must evict the older failed one, not be replaced by it"
        )
    }

    func testConcurrentFlushesCoalesceInsteadOfDoubleSending() async throws {
        let transport = FakeSettingsTransport()
        transport.writeDelay = .milliseconds(40)
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .seconds(30))

        flusher.enqueue(.playbackAutoSkipCredits, value: .bool(true))
        async let first: Void = flusher.flushNow()
        async let second: Void = flusher.flushNow()
        _ = await (first, second)

        XCTAssertEqual(transport.writes().count, 1, "a second flush must wait, not re-send")
    }

    func testAWriteAlreadyBeingDrainedStillCountsAsOutstanding() async throws {
        let transport = FakeSettingsTransport()
        await transport.writeGate.block()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30)
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        let flush = Task { await flusher.flushNow() }
        await transport.writeGate.waitUntilEntered()

        XCTAssertTrue(
            flusher.hasPendingWrites,
            "lifecycle handling must keep the process alive after pending moves to inFlight"
        )

        await transport.writeGate.release()
        await flush.value
        XCTAssertFalse(flusher.hasPendingWrites)
    }

    // MARK: - Deletes

    func testClearingAScopeWithNothingStoredIsTreatedAsAlreadyDone() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextDeletes(1, with: .noValueAtScope)
        let flusher = PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(20))

        flusher.enqueueDelete(.playbackSubtitleAppearance)
        await flusher.flushNow()

        XCTAssertFalse(flusher.hasPendingWrites,
                       "a 404 on delete means the reset already happened")
    }

    func testAnOldServerSettlesADeleteInsteadOfReplayingItAfterUpgrade() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextDeletes(1, with: .serverUpgradeRequired)
        let journal = InMemoryWriteJournal()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueueDelete(.playerHdrEnabled)
        await flusher.flushNow()

        XCTAssertFalse(flusher.hasPendingWrites)
        XCTAssertTrue(journal.load().isEmpty)
        transport.succeedFromNowOn()
        await flusher.flushNow()
        XCTAssertEqual(transport.deletes(), [.playerHdrEnabled])
    }

    func testAnOldServerKeepsASetQueuedForALaterUpgrade() async throws {
        let transport = FakeSettingsTransport()
        transport.failNextWrites(1, with: .serverUpgradeRequired)
        let journal = InMemoryWriteJournal()
        let flusher = PlayerSettingsFlusher(
            transport: transport,
            debounce: .seconds(30),
            journal: journal
        )

        flusher.enqueue(.playerHdrEnabled, value: .bool(false))
        await flusher.flushNow()

        XCTAssertTrue(flusher.hasPendingWrites)
        XCTAssertEqual(journal.load()[.playerHdrEnabled]?.operation, .set(.bool(false)))
    }

    // MARK: - PlayerSettings integration

    func testRefreshKeepsShowingAHeldChangeUntilItIsDiscarded() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        let settings = harness.settings
        harness.transport.failNextWrites(100, with: .transport(description: "offline"))
        harness.transport.effective = [
            .init(key: SettingKey.playerHdrEnabled.rawValue, value: .bool(true), source: .contractDefault),
        ]

        settings.setHDREnabled(false)
        await settings.flushPendingDeviceSettings()
        try await waitUntil("the change is held") { settings.heldDeviceSettingKeys == [.playerHdrEnabled] }

        await settings.refreshFromServer()
        XCTAssertFalse(settings.hdrEnabled, "the server's older answer must not paint over a held change")

        await settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(settings.hdrEnabled, "discarding repaints the server's value")
        try await waitUntil("the hold clears") { settings.heldDeviceSettingKeys.isEmpty }
        XCTAssertEqual(harness.transport.writes().count, 1, "discarding sends nothing")
    }

    /// Offline, the only copy of a held value is the discarded one. The hold
    /// stays until the server can say what to go back to.
    func testDiscardingAHeldChangeOfflineKeepsItHeldUntilTheServerAnswers() async throws {
        let harness = try PlayerSettingsHarness(retryPolicy: .init(maximumAutomaticRetries: 0))
        let settings = harness.settings
        harness.transport.failNextWrites(100, with: .transport(description: "offline"))
        harness.transport.effective = [
            .init(key: SettingKey.playerHdrEnabled.rawValue, value: .bool(true), source: .contractDefault),
        ]

        settings.setHDREnabled(false)
        await settings.flushPendingDeviceSettings()
        try await waitUntil("the change is held") { settings.heldDeviceSettingKeys == [.playerHdrEnabled] }

        harness.transport.effectiveError = .transport(description: "offline")
        let discardedOffline = await settings.discardHeldDeviceSettingChanges()
        XCTAssertFalse(discardedOffline)
        XCTAssertFalse(settings.hdrEnabled)
        await settings.flushPendingDeviceSettings()
        XCTAssertEqual(settings.heldDeviceSettingKeys, [.playerHdrEnabled], "the change is still held, not silently dropped")

        harness.transport.effectiveError = nil
        let discardedOnline = await settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discardedOnline)
        XCTAssertTrue(settings.hdrEnabled, "discarding repaints the server's value")
        try await waitUntil("the hold clears") { settings.heldDeviceSettingKeys.isEmpty }
        XCTAssertEqual(harness.transport.writes().count, 1, "discarding sends nothing")
    }

    func testLegacyCompoundQualityMigrationPreservesBothAxes() throws {
        let harness = try PlayerSettingsHarness()
        harness.defaults.set("720p-medium", forKey: "preferredQuality")
        harness.defaults.removeObject(forKey: "playback.maxBitrateKbps")

        let snapshot = harness.settings.legacySnapshot()

        XCTAssertEqual(snapshot[.playbackPreferredQuality], .string("720p"))
        XCTAssertEqual(snapshot[.playbackMaxBitrateKbps], .int(3_000))
    }

    func testLegacyOriginalAudioLanguageMigratesAsTheContractSentinel() throws {
        let harness = try PlayerSettingsHarness()
        harness.defaults.set("original", forKey: "preferredAudioLanguage")

        let snapshot = harness.settings.legacySnapshot()

        XCTAssertEqual(snapshot[.playbackAudioLanguage], .string("x-silo-original"))
    }

    func testLegacy328pAliasesMigrateTo480pWithTheir700KbpsCap() throws {
        for legacyId in ["328p", "420p"] {
            let harness = try PlayerSettingsHarness()
            harness.defaults.set(legacyId, forKey: "preferredQuality")
            harness.defaults.removeObject(forKey: "playback.maxBitrateKbps")

            let snapshot = harness.settings.legacySnapshot()

            XCTAssertEqual(
                snapshot[.playbackPreferredQuality],
                .string("480p"),
                legacyId
            )
            XCTAssertEqual(
                snapshot[.playbackMaxBitrateKbps],
                .int(700),
                legacyId
            )
        }
    }

    func testMigrationDoesNotWriteAnEquivalentNumericDefault() async throws {
        let harness = try PlayerSettingsHarness()
        let effective = EffectiveSettingValue(
            key: SettingKey.playerPlaybackSpeed.rawValue,
            value: .int(1),
            source: .contractDefault
        )

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "numeric-equivalence-test",
            legacySnapshot: [.playerPlaybackSpeed: .double(1.0)],
            effectiveByKey: [.playerPlaybackSpeed: effective]
        )

        XCTAssertFalse(imported)
        XCTAssertTrue(harness.transport.writes().isEmpty)
    }

    func testMigrationImmediatelyRestoresEveryImportedValueLocally() async throws {
        let harness = try PlayerSettingsHarness()
        let effectiveByKey: [SettingKey: EffectiveSettingValue] = [
            .playbackPreferredQuality: .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("auto"),
                source: .contractDefault
            ),
            .playbackMaxBitrateKbps: .init(
                key: SettingKey.playbackMaxBitrateKbps.rawValue,
                value: .null,
                source: .contractDefault
            ),
            .playbackIntroSkipMode: .init(
                key: SettingKey.playbackIntroSkipMode.rawValue,
                value: .string("ask"),
                source: .contractDefault
            ),
        ]

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "local-import-overlay-test",
            legacySnapshot: [
                .playbackPreferredQuality: .string("720p"),
                .playbackMaxBitrateKbps: .int(3_000),
                .playbackIntroSkipMode: .string("always"),
            ],
            effectiveByKey: effectiveByKey
        )

        XCTAssertTrue(imported)
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 3_000)
        XCTAssertEqual(harness.settings.preferredQuality, "720p-medium")
        XCTAssertEqual(harness.settings.introSkipMode, .always)
    }

    func testMigrationPreservesAudioLanguageSuggestions() async throws {
        let harness = try PlayerSettingsHarness()
        let suggestions = ["en", "ja", "pt-BR"]
        let effective = EffectiveSettingValue(
            key: SettingKey.playbackAudioLanguage.rawValue,
            value: .null,
            source: .contractDefault,
            suggestedValues: suggestions
        )

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "audio-suggestions-import-test",
            legacySnapshot: [.playbackAudioLanguage: .string("fr")],
            effectiveByKey: [.playbackAudioLanguage: effective]
        )

        XCTAssertTrue(imported)
        XCTAssertEqual(harness.settings.audioLanguage, "fr")
        XCTAssertEqual(harness.settings.audioLanguageSuggestions, suggestions)
    }

    func testMigrationKeepsAPolicyConstrainedEffectiveValueLocally() async throws {
        let harness = try PlayerSettingsHarness()
        let constrained = EffectiveSettingValue(
            key: SettingKey.playbackPreferredQuality.rawValue,
            value: .string("720p"),
            source: .contractDefault,
            storedValue: .string("2160p"),
            constrained: true,
            constraintKind: .ceiling
        )

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "constrained-import-overlay-test",
            legacySnapshot: [.playbackPreferredQuality: .string("2160p")],
            effectiveByKey: [.playbackPreferredQuality: constrained]
        )

        XCTAssertTrue(imported)
        XCTAssertEqual(
            harness.transport.writesByKey()[.playbackPreferredQuality]?.value,
            .string("2160p")
        )
        XCTAssertEqual(
            harness.settings.preferredQualityResolution,
            "720p",
            "migration must not bypass the policy-limited effective value locally"
        )
    }

    func testLegacySnapshotCoversEverySyncedDeviceSetting() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        // The snapshot carries this device's own appearance, which only an
        // edit made while the device keeps its own appearance stores.
        await settings.setUnifiedSubtitleDeviceOverrideEnabled(true)
        // Store every synced key the way this device would have.
        settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "1080p-high")))
        settings.setAudioLanguage("ja")
        settings.setIntroSkipMode(.never)
        settings.setAutoSkipCredits(true)
        settings.setAutoPlayNextEpisode(false)
        settings.setNextUpPromptSeconds(45)
        settings.setHDREnabled(false)
        settings.setDolbyVisionEnabled(false)
        settings.setSeekCacheEnabled(false)
        settings.setPlaybackSpeed(1.5)
        settings.setSubtitleSyncMs(-350)
        settings.setVideoGravity(.fill)
        settings.setPlayerOrientationMode(.rotateFreely)
        settings.stageSubtitleAppearance(.default)

        let snapshot = settings.legacySnapshot()

        XCTAssertEqual(Set(snapshot.keys), Set(SettingKey.playerDeviceSettings))
        XCTAssertEqual(snapshot[.playerDolbyVisionEnabled], .bool(false))
        XCTAssertEqual(snapshot[.playerSeekCacheEnabled], .bool(false))
        XCTAssertNotNil(
            snapshot[.playbackSubtitleAppearance],
            "Apple's shipped subtitle appearance must be present in the migration input"
        )
    }

    // MARK: - Legacy import only carries stored values

    /// A profile that chose 720p and English, and contract defaults for the
    /// rest, as the server resolves them for a device with no overrides.
    private func profileEffectiveValues() -> [EffectiveSettingValue] {
        let profileValues: [SettingKey: SettingJSONValue] = [
            .playbackPreferredQuality: .string("720p"),
            .playbackAudioLanguage: .string("en"),
        ]
        let contractDefaults: [SettingKey: SettingJSONValue] = [
            .playbackMaxBitrateKbps: .null,
            .playbackIntroSkipMode: .string("ask"),
            .playbackAutoSkipCredits: .bool(false),
            .playbackAutoPlayNext: .bool(true),
            .playbackNextUpPromptSeconds: .int(30),
            .playbackSubtitleAppearance: .null,
            .playerHdrEnabled: .bool(true),
            .playerDolbyVisionEnabled: .bool(true),
            .playerSeekCacheEnabled: .bool(true),
            .playerPlaybackSpeed: .double(1.0),
            .playerSubtitleSyncMs: .int(0),
            .playerVideoGravity: .string("fit"),
            .playerOrientationMode: .string("landscape_locked"),
        ]
        return SettingKey.playerDeviceSettings.map { key in
            if let value = profileValues[key] {
                return .init(key: key.rawValue, value: value, source: .scope(.profile), scope: .profile)
            }
            return .init(key: key.rawValue, value: contractDefaults[key] ?? .null, source: .contractDefault)
        }
    }

    private func byKey(_ values: [EffectiveSettingValue]) -> [SettingKey: EffectiveSettingValue] {
        var map: [SettingKey: EffectiveSettingValue] = [:]
        for value in values {
            if let key = value.settingKey { map[key] = value }
        }
        return map
    }

    func testAFreshInstallImportsNoDeviceSettings() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = profileEffectiveValues()

        // Production captures the snapshot at the top of the refresh.
        let snapshot = harness.settings.legacySnapshot()
        XCTAssertTrue(snapshot.isEmpty, "a fresh install has no legacy values: \(snapshot)")
        await harness.settings.refreshFromServer()

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "fresh-install-test",
            legacySnapshot: snapshot,
            effectiveByKey: byKey(harness.transport.effective)
        )

        XCTAssertFalse(imported)
        XCTAssertTrue(harness.transport.writes().isEmpty, "\(harness.transport.writes())")
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertEqual(harness.settings.audioLanguage, "en")
    }

    /// Loading the cache assigns each missing key its default. A first refresh
    /// that cannot reach the server must not leave those defaults behind for
    /// the next refresh to mistake for legacy values.
    func testAFailedFirstRefreshLeavesNothingForTheImport() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effectiveError = .transport(description: "offline")
        await harness.settings.refreshFromServer()

        XCTAssertTrue(harness.settings.legacySnapshot().isEmpty, "\(harness.settings.legacySnapshot())")
    }

    func testOnlyTheLegacyKeysThatWereStoredAreImported() async throws {
        let harness = try PlayerSettingsHarness()
        let settings = harness.settings
        // A pre-contract build's unscoped audio key, and one value set through
        // the player. Quality and everything else were never stored.
        harness.defaults.set("fr", forKey: "preferredAudioLanguage")
        settings.setHDREnabled(false)
        await settings.flushPendingDeviceSettings()
        harness.transport.reset()

        let snapshot = settings.legacySnapshot()
        XCTAssertEqual(Set(snapshot.keys), [.playbackAudioLanguage, .playerHdrEnabled])

        let imported = await settings.importLegacySettingsIfNeeded(
            scopeID: "partial-legacy-test",
            legacySnapshot: snapshot,
            effectiveByKey: byKey(profileEffectiveValues())
        )

        XCTAssertTrue(imported)
        let writes = harness.transport.writesByKey()
        XCTAssertEqual(Set(writes.keys), [.playbackAudioLanguage, .playerHdrEnabled])
        XCTAssertEqual(writes[.playbackAudioLanguage]?.value, .string("fr"))
        XCTAssertEqual(writes[.playerHdrEnabled]?.value, .bool(false))
        XCTAssertEqual(settings.preferredQualityResolution, "720p", "the profile's quality stays in effect")
    }

    func testAStoredLegacyQualityStillImports() async throws {
        let harness = try PlayerSettingsHarness()
        harness.defaults.set("1080p-high", forKey: "preferredQuality")

        let snapshot = harness.settings.legacySnapshot()
        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "stored-legacy-quality-test",
            legacySnapshot: snapshot,
            effectiveByKey: byKey(profileEffectiveValues())
        )

        XCTAssertTrue(imported)
        let writes = harness.transport.writesByKey()
        XCTAssertEqual(Set(writes.keys), [.playbackPreferredQuality, .playbackMaxBitrateKbps])
        XCTAssertEqual(writes[.playbackPreferredQuality]?.value, .string("1080p"))
        XCTAssertEqual(writes[.playbackMaxBitrateKbps]?.value, .int(20_000))
        XCTAssertEqual(harness.settings.preferredQualityResolution, "1080p")
    }

    func testLegacyAppleSubtitleDefaultIsMigratedWithoutACustomOverride() async throws {
        let harness = try PlayerSettingsHarness()
        // What a pre-contract build kept for a device that never customized
        // its subtitles: Apple's shipped appearance, under the unscoped key.
        harness.defaults.set(SubtitleAppearance.default.jsonString, forKey: "player.subtitleAppearance")
        // Production imports only after a read has reported the server's
        // revision, which the subtitle-appearance write waits for.
        await harness.settings.refreshFromServer()
        let snapshot = harness.settings.legacySnapshot()
        var effectiveByKey = Dictionary(uniqueKeysWithValues: snapshot.map { key, value in
            (
                key,
                EffectiveSettingValue(
                    key: key.rawValue,
                    value: value,
                    source: .contractDefault
                )
            )
        })
        effectiveByKey[.playbackSubtitleAppearance] = .init(
            key: SettingKey.playbackSubtitleAppearance.rawValue,
            value: .null,
            source: .contractDefault
        )

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "subtitle-default-test",
            legacySnapshot: snapshot,
            effectiveByKey: effectiveByKey
        )

        XCTAssertTrue(imported)
        XCTAssertEqual(
            harness.transport.writesByKey()[.playbackSubtitleAppearance]?.value,
            snapshot[.playbackSubtitleAppearance]
        )
    }

    func testSettersEncodeEachKeyAsItsContractType() async throws {
        let harness = try PlayerSettingsHarness()
        // A real session refreshes before any settings screen is reachable.
        // Without it the subtitle-appearance write waits for the server's
        // manifest revision instead of being sent.
        await harness.settings.refreshFromServer()

        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "1080p-high")))
        harness.settings.setAudioLanguage("ja")
        harness.settings.setIntroSkipMode(.never)
        harness.settings.setAutoSkipCredits(true)
        harness.settings.setAutoPlayNextEpisode(false)
        harness.settings.setNextUpPromptSeconds(45)
        harness.settings.setHDREnabled(false)
        harness.settings.setDolbyVisionEnabled(false)
        harness.settings.setSeekCacheEnabled(false)
        harness.settings.setPlaybackSpeed(1.5)
        harness.settings.setSubtitleSyncMs(-350)
        harness.settings.setVideoGravity(.fill)
        harness.settings.setPlayerOrientationMode(.rotateFreely)
        var appearance = SubtitleAppearance.default
        appearance.fontSize = .xlarge
        appearance.backgroundOpacity = 40
        await harness.settings.setSubtitleAppearance(appearance)

        let byKey = harness.transport.writesByKey()
        XCTAssertEqual(Set(byKey.keys), Set(SettingKey.playerDeviceSettings))
        // Not strings: the legacy registry took "true"/"45"/"1.5" because it
        // validated nothing. The contract types these, and a string here fails
        // the schema.
        XCTAssertEqual(byKey[.playbackPreferredQuality]?.value, .string("1080p"))
        XCTAssertEqual(byKey[.playbackMaxBitrateKbps]?.value, .int(10_000))
        XCTAssertEqual(byKey[.playbackAudioLanguage]?.value, .string("ja"))
        XCTAssertEqual(byKey[.playbackIntroSkipMode]?.value, .string("never"))
        XCTAssertEqual(byKey[.playbackAutoSkipCredits]?.value, .bool(true))
        XCTAssertEqual(byKey[.playbackAutoPlayNext]?.value, .bool(false))
        XCTAssertEqual(byKey[.playbackNextUpPromptSeconds]?.value, .int(45))
        XCTAssertEqual(
            byKey[.playbackSubtitleAppearance]?.value,
            try SettingJSONValue.encoding(appearance)
        )
        XCTAssertEqual(byKey[.playerHdrEnabled]?.value, .bool(false))
        XCTAssertEqual(byKey[.playerDolbyVisionEnabled]?.value, .bool(false))
        XCTAssertEqual(byKey[.playerSeekCacheEnabled]?.value, .bool(false))
        XCTAssertEqual(byKey[.playerPlaybackSpeed]?.value, .double(1.5))
        XCTAssertEqual(byKey[.playerSubtitleSyncMs]?.value, .int(-350))
        XCTAssertEqual(byKey[.playerVideoGravity]?.value, .string("fill"))
        XCTAssertEqual(byKey[.playerOrientationMode]?.value, .string("rotateFreely"))
    }

    /// `textOpacity` joined `playback.subtitle_appearance`'s schema at
    /// ``SettingKey/subtitleTextOpacityRevision``, but the key has been served
    /// since revision 1. An older server's schema rejects the whole object for
    /// the one unknown member, so the member comes out of what is sent — and
    /// only out of what is sent.
    func testTextOpacityIsLeftOutOfWritesToAnOlderServer() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.revision = SettingKey.subtitleTextOpacityRevision - 1
        await harness.settings.refreshFromServer()
        XCTAssertFalse(harness.settings.offersSubtitleTextOpacity)

        var appearance = SubtitleAppearance.default
        appearance.fontSize = .xlarge
        appearance.textOpacity = 42
        await harness.settings.setSubtitleAppearance(appearance)

        let write = harness.transport.writesByKey()[.playbackSubtitleAppearance]
        guard case .object(let fields) = write?.value else {
            return XCTFail("expected an object write for subtitle appearance")
        }
        XCTAssertNil(fields["textOpacity"], "an older server must not receive textOpacity")
        XCTAssertEqual(fields["fontSize"], .string("xlarge"))
        XCTAssertEqual(harness.settings.subtitleAppearance.textOpacity, 42)
    }

    /// Until a read for this scope reports the revision, a subtitle edit must
    /// neither reach a server of unknown revision with textOpacity nor be
    /// stripped for a server that stores it: it waits, keeps its value on
    /// screen, and is sent whole once the refresh learns the server is current.
    func testASubtitleEditWaitsForTheServerRevisionAndKeepsTextOpacity() async throws {
        let harness = try PlayerSettingsHarness()

        // The first refresh for this scope has not learned its revision yet.
        harness.transport.effectiveError = .transport(description: "offline")
        await harness.settings.refreshFromServer()
        XCTAssertNil(harness.settings.knownManifestRevision)
        XCTAssertTrue(harness.settings.offersSubtitleTextOpacity, "an unknown server is not hidden from")
        harness.transport.reset()

        var appearance = SubtitleAppearance.default
        appearance.textOpacity = 55
        await harness.settings.setSubtitleAppearance(appearance)
        XCTAssertNil(
            harness.transport.writesByKey()[.playbackSubtitleAppearance],
            "a write must not guess the revision of a server it has not read"
        )

        // The server still holds the profile's appearance from before the edit.
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: try SettingJSONValue.encoding(SubtitleAppearance.default),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        harness.transport.effectiveError = nil
        await harness.settings.refreshFromServer()

        let write = harness.transport.writesByKey()[.playbackSubtitleAppearance]
        guard case .object(let fields) = write?.value else {
            return XCTFail("the waiting write must be sent once the revision is known")
        }
        XCTAssertEqual(fields["textOpacity"], .int(55))
        XCTAssertEqual(harness.settings.subtitleAppearance.textOpacity, 55, "the refresh must not revert the edit")
    }

    /// A refresh that fails for the scope whose revision is already known keeps
    /// that revision: going offline once must not hold every later subtitle
    /// appearance write until the next successful read.
    /// A refresh whose scope changes while it awaits a read adopts nothing:
    /// the answers belong to the scope the reads were sent for, and applying
    /// them would cache them under the new one.
    func testARefreshWhoseScopeChangesMidReadAdoptsNothing() async throws {
        let suiteName = "settings-refresh-scope-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scope = LockedScopeValue("scope-a")
        let transport = FakeSettingsTransport()
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10)),
            scopeIdentifier: { scope.value }
        )
        let initialHDR = settings.hdrEnabled
        transport.effective = [
            .init(key: SettingKey.playerHdrEnabled.rawValue, value: .bool(!initialHDR), source: .scope(.profile)),
        ]

        // The player batch, the revision-gated batch, buffering, brightness and the live buffer.
        let cellular = PlayerSettings.offersCellularQuality ? SettingKey.playerCellularQualitySettings : []
        let switchingBatches = [
            SettingKey.playerReadSettings,
            cellular + SettingKey.playerNextUpSettings,
            SettingKey.playerBufferingQualitySettings,
            SettingKey.playerSubtitleBrightnessSettings,
            SettingKey.playerLiveBufferSettings,
        ]
        for batch in switchingBatches {
            scope.value = "scope-a"
            transport.onEffectiveValues = { keys in
                if keys == batch { scope.value = "scope-b" }
            }
            let result = await settings.refreshFromServer()
            XCTAssertEqual(result, .unavailable)
            XCTAssertEqual(settings.hdrEnabled, initialHDR, "scope-a's answer is not painted over scope-b")
        }

        transport.onEffectiveValues = nil
        scope.value = "scope-a"
        let result = await settings.refreshFromServer()
        XCTAssertEqual(result, .refreshed)
        XCTAssertEqual(settings.hdrEnabled, !initialHDR)
    }

    /// Discarding held changes when the scope changes while a read awaits
    /// does nothing: no hold is dropped and no answer is painted, since both
    /// belong to the scope the read was sent for.
    func testADiscardWhoseScopeChangesMidReadDoesNothing() async throws {
        let suiteName = "settings-discard-scope-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scope = LockedScopeValue("scope-a")
        let transport = FakeSettingsTransport()
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(
                transport: transport,
                debounce: .milliseconds(10),
                retryPolicy: .init(maximumAutomaticRetries: 0)
            ),
            scopeIdentifier: { scope.value }
        )
        transport.effective = [
            .init(key: SettingKey.playerHdrEnabled.rawValue, value: .bool(true), source: .contractDefault),
        ]
        transport.failNextWrites(100, with: .transport(description: "offline"))
        settings.setHDREnabled(false)
        await settings.flushPendingDeviceSettings()
        try await waitUntil("the change is held") { settings.heldDeviceSettingKeys == [.playerHdrEnabled] }

        // The player batch, the revision-gated batch, buffering, brightness and the live buffer.
        let cellular = PlayerSettings.offersCellularQuality ? SettingKey.playerCellularQualitySettings : []
        let switchingBatches = [
            SettingKey.playerReadSettings,
            cellular + SettingKey.playerNextUpSettings,
            SettingKey.playerBufferingQualitySettings,
            SettingKey.playerSubtitleBrightnessSettings,
            SettingKey.playerLiveBufferSettings,
        ]
        for batch in switchingBatches {
            scope.value = "scope-a"
            transport.onEffectiveValues = { keys in
                if keys == batch { scope.value = "scope-b" }
            }
            let discarded = await settings.discardHeldDeviceSettingChanges()
            XCTAssertFalse(discarded)
            XCTAssertFalse(settings.hdrEnabled, "scope-a's answer is not painted over scope-b")
            XCTAssertEqual(settings.heldDeviceSettingKeys, [.playerHdrEnabled], "no hold is dropped")
        }

        transport.onEffectiveValues = nil
        scope.value = "scope-a"
        let discarded = await settings.discardHeldDeviceSettingChanges()
        XCTAssertTrue(discarded)
        XCTAssertTrue(settings.hdrEnabled)
    }

    func testAFailedRefreshOfTheSameScopeKeepsTheKnownRevision() async throws {
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.knownManifestRevision, harness.transport.revision)

        harness.transport.effectiveError = .transport(description: "offline")
        await harness.settings.refreshFromServer()
        XCTAssertEqual(harness.settings.knownManifestRevision, harness.transport.revision)
        harness.transport.reset()

        var appearance = SubtitleAppearance.default
        appearance.textOpacity = 60
        await harness.settings.setSubtitleAppearance(appearance)

        guard case .object(let fields) = harness.transport.writesByKey()[.playbackSubtitleAppearance]?.value else {
            return XCTFail("a known revision must not hold the write")
        }
        XCTAssertEqual(fields["textOpacity"], .int(60))
    }

    /// The same wait, then an older server: the waiting write is sent without
    /// the member that server would reject.
    func testAWaitingSubtitleEditIsSentWithoutTextOpacityToAnOlderServer() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effectiveError = .transport(description: "offline")
        await harness.settings.refreshFromServer()

        var appearance = SubtitleAppearance.default
        appearance.fontSize = .small
        appearance.textOpacity = 77
        await harness.settings.setSubtitleAppearance(appearance)
        XCTAssertNil(harness.transport.writesByKey()[.playbackSubtitleAppearance])

        harness.transport.effectiveError = nil
        harness.transport.revision = SettingKey.subtitleTextOpacityRevision - 1
        await harness.settings.refreshFromServer()

        guard case .object(let fields) = harness.transport.writesByKey()[.playbackSubtitleAppearance]?.value else {
            return XCTFail("the waiting write must be sent once the revision is known")
        }
        XCTAssertNil(fields["textOpacity"])
        XCTAssertEqual(fields["fontSize"], .string("small"))
    }

    /// The one-time legacy import goes through the same gate. On an older
    /// server an unchanged appearance is not a difference just because this
    /// build's encoding carries textOpacity, and a changed one is sent
    /// without it.
    func testLegacySubtitleImportRespectsAnOlderServersRevision() async throws {
        let harness = try PlayerSettingsHarness()
        let olderRevision = SettingKey.subtitleTextOpacityRevision - 1
        harness.transport.revision = olderRevision
        harness.defaults.set(SubtitleAppearance.default.jsonString, forKey: "player.subtitleAppearance")
        await harness.settings.refreshFromServer()
        harness.transport.reset()

        let snapshot = harness.settings.legacySnapshot()
        let legacyAppearance = try XCTUnwrap(snapshot[.playbackSubtitleAppearance])
        let serverAppearance = SettingKey.playbackSubtitleAppearance.wireValue(
            legacyAppearance,
            forServerRevision: olderRevision
        )
        XCTAssertNotEqual(serverAppearance, legacyAppearance)
        func effective(_ appearance: SettingJSONValue) -> [SettingKey: EffectiveSettingValue] {
            [
                .playbackSubtitleAppearance: EffectiveSettingValue(
                    key: SettingKey.playbackSubtitleAppearance.rawValue,
                    value: appearance,
                    source: .contractDefault
                ),
            ]
        }

        let importedUnchanged = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "older-server-unchanged",
            legacySnapshot: [.playbackSubtitleAppearance: legacyAppearance],
            effectiveByKey: effective(serverAppearance)
        )
        XCTAssertFalse(importedUnchanged)
        XCTAssertTrue(harness.transport.writes().isEmpty)

        var changed = SubtitleAppearance.default
        changed.fontSize = .xxlarge
        let importedChanged = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "older-server-changed",
            legacySnapshot: [.playbackSubtitleAppearance: try SettingJSONValue.encoding(changed)],
            effectiveByKey: effective(serverAppearance)
        )
        XCTAssertTrue(importedChanged)
        guard case .object(let fields) = harness.transport.writesByKey()[.playbackSubtitleAppearance]?.value else {
            return XCTFail("expected the legacy appearance to be imported")
        }
        XCTAssertNil(fields["textOpacity"], "the migration must not send an older server textOpacity")
        XCTAssertEqual(fields["fontSize"], .string("xxlarge"))
    }

    func testAdoptingAProfileWriteUpdatesTheLocalValueWithoutQueueingADeviceOverride() async throws {
        let harness = try PlayerSettingsHarness()

        // The onboarding tour already wrote these at profile scope. Sending
        // them again would create a `profile_device` row that shadows it.
        harness.settings.adoptProfileQuality(resolution: "720p", bitrateKbps: 3_000)
        harness.settings.adoptProfileIntroSkipMode(.always)
        harness.settings.adoptProfileAutoSkipCredits(true)

        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 3_000)
        XCTAssertEqual(harness.settings.introSkipMode, .always)
        XCTAssertTrue(harness.settings.autoSkipCredits)

        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(
            harness.transport.writes().isEmpty,
            "adopting a profile value must not queue a device-scope write"
        )
    }

    func testStagingASubtitleAppearanceAppliesItAtOnceAndSendsItOnFlush() async throws {
        let harness = try PlayerSettingsHarness()
        // A subtitle appearance write waits until the server's revision is known.
        await harness.settings.refreshFromServer()
        harness.transport.reset()
        harness.settings.setSubtitleMatchesSystemAppearance(true)
        var appearance = SubtitleAppearance.default
        appearance.position = .top

        harness.settings.stageSubtitleAppearance(appearance)

        // Silo Control's position command is synchronous: the edit and
        // handing control back from the system captions both apply before
        // anything suspends. It is a profile edit, not a device override.
        XCTAssertEqual(harness.settings.subtitleAppearance.position, .top)
        XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertFalse(harness.settings.subtitleMatchesSystemAppearance)
        XCTAssertEqual(harness.settings.effectiveSubtitleAppearance.position, .top)

        await harness.settings.flushPendingDeviceSettings()
        let write = harness.transport.writesByKey()[.playbackSubtitleAppearance]
        XCTAssertEqual(write?.value, try SettingJSONValue.encoding(appearance.sanitized()))
        XCTAssertEqual(write?.scope, .profile)
    }

    /// The Playback screen's HDR switch, through the binding the screen uses:
    /// the local value flips at once — the capability snapshot reads it at
    /// the next playback start — and exactly one write of the device-only key
    /// goes to the server. Dolby Vision reads Off while HDR is off, because
    /// it is not offered then, and comes back with HDR.
    func testTheHDRSwitchStoresADeviceOverrideOfTheHDRKey() async throws {
        let harness = try PlayerSettingsHarness()
        let viewModel = SettingsViewModel(playerSettings: harness.settings)
        XCTAssertTrue(viewModel.hdrEnabled, "precondition: the contract default is on")
        XCTAssertTrue(viewModel.dolbyVisionEnabled)

        viewModel.hdrEnabled = false
        XCTAssertFalse(harness.settings.hdrEnabled)
        XCTAssertFalse(viewModel.dolbyVisionEnabled, "Dolby Vision is not offered while HDR is off")
        await harness.settings.flushPendingDeviceSettings()

        XCTAssertEqual(harness.transport.writes().map(\.key), [.playerHdrEnabled])
        XCTAssertEqual(harness.transport.writes().first?.value, .bool(false))
        XCTAssertTrue(harness.transport.deletes().isEmpty)

        viewModel.hdrEnabled = true
        XCTAssertTrue(viewModel.dolbyVisionEnabled, "the stored Dolby Vision choice is kept")
    }

    func testNoAudioLanguagePreferenceClearsTheDeviceValueInsteadOfStoringNull() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setAudioLanguage("ja")
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(harness.transport.writesByKey()[.playbackAudioLanguage]?.value, .string("ja"))
        XCTAssertTrue(harness.settings.hasDeviceOverride(.audioLanguage))

        harness.transport.reset()
        harness.settings.setAudioLanguage("")
        await harness.settings.flushPendingDeviceSettings()

        // A stored JSON null would pin "no preference" on this device and
        // hide the profile's language; the device's own row is removed.
        XCTAssertTrue(harness.transport.writes().isEmpty, "no preference must not be written as a value")
        XCTAssertEqual(harness.transport.deletes(), [.playbackAudioLanguage])
        XCTAssertFalse(harness.settings.hasDeviceOverride(.audioLanguage))
    }

    func testUsingTheProfileSettingClearsTheDeviceValueAndAdoptsTheProfiles() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setIntroSkipMode(.never)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.settings.hasDeviceOverride(.introSkipMode))
        harness.transport.reset()
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackIntroSkipMode.rawValue,
                value: .string("always"),
                source: .scope(.profile),
                scope: .profile
            ),
        ]

        await harness.settings.useProfileSetting(.introSkipMode)

        XCTAssertEqual(harness.transport.deletes(), [.playbackIntroSkipMode])
        XCTAssertTrue(harness.transport.writes().isEmpty)
        XCTAssertFalse(harness.settings.hasDeviceOverride(.introSkipMode))
        XCTAssertEqual(harness.settings.introSkipMode, .always, "the profile's value applies again")
    }

    /// The two quality pickers are separate settings, as on the web: going
    /// back to the profile's bitrate cap keeps this device's resolution.
    func testUsingTheProfileSettingForOneQualityPickerClearsOnlyItsKey() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "720p")))
        await harness.settings.flushPendingDeviceSettings()
        harness.transport.reset()
        // What the server holds once the cap's device row is gone: this
        // device's resolution and the profile's (default) cap.
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("720p"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            .init(key: SettingKey.playbackMaxBitrateKbps.rawValue, value: .null, source: .contractDefault),
        ]

        await harness.settings.useProfileSetting(.maxBitrate)

        XCTAssertEqual(harness.transport.deletes(), [.playbackMaxBitrateKbps])
        XCTAssertFalse(harness.settings.hasDeviceOverride(.maxBitrate))
        XCTAssertTrue(harness.settings.hasDeviceOverride(.resolution))
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertNil(harness.settings.maxBitrateKbps)

        harness.transport.reset()
        harness.transport.effective = []
        await harness.settings.useProfileSetting(.resolution)
        XCTAssertEqual(harness.transport.deletes(), [.playbackPreferredQuality])
        XCTAssertFalse(harness.settings.hasDeviceOverride(.resolution))
    }

    /// Offline, the clear waits in the (server, profile, device) partition it
    /// was made in, like any other edit, and lands with the next flush there.
    func testUsingTheProfileSettingOfflineQueuesTheClearInItsScope() async throws {
        let suiteName = "settings-use-profile-offline-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scopeID = "server-a|profile-1|device"
        let scope = LockedScopeValue(scopeID)
        let profile = LockedScopeValue("profile-1")
        let journal = UserDefaultsSettingsWriteJournal(
            defaults: defaults,
            profileProvider: { profile.value },
            scopeProvider: { scope.value }
        )
        let transport = FakeSettingsTransport()
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(
                transport: transport,
                debounce: .milliseconds(10),
                journal: journal
            )
        )
        settings.setAutoSkipCredits(true)
        await settings.flushPendingDeviceSettings()
        transport.reset()
        transport.failNextDeletes(100, with: .transport(description: "offline"))
        transport.effectiveError = .transport(description: "offline")

        await settings.useProfileSetting(.autoSkipCredits)

        XCTAssertFalse(settings.hasDeviceOverride(.autoSkipCredits), "the row follows the profile at once")
        let queued = try XCTUnwrap(journal.load()[.playbackAutoSkipCredits])
        XCTAssertEqual(queued.operation, .delete)
        XCTAssertEqual(queued.scopeIdentifier, scopeID)
        XCTAssertEqual(queued.profileId, "profile-1")

        // Back online but on another profile: the clear belongs to profile 1
        // and must not be sent as profile 2's.
        transport.reset()
        transport.succeedFromNowOn()
        scope.value = "server-a|profile-2|device"
        profile.value = "profile-2"
        await settings.flushPendingDeviceSettings()
        XCTAssertTrue(transport.deletes().isEmpty, "no DELETE may go out under the other profile")
        XCTAssertTrue(journal.load().isEmpty, "profile 2's queue does not inherit the clear")

        scope.value = scopeID
        profile.value = "profile-1"
        transport.failNextDeletes(100, with: .transport(description: "offline"))

        // The server still holds the device value until the clear lands; a
        // refresh that reads it must not count it as this device's own again.
        transport.effectiveError = nil
        transport.effective = [
            .init(
                key: SettingKey.playbackAutoSkipCredits.rawValue,
                value: .bool(true),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]
        await settings.refreshFromServer()
        XCTAssertFalse(settings.hasDeviceOverride(.autoSkipCredits))

        transport.succeedFromNowOn()
        transport.effective = [
            .init(
                key: SettingKey.playbackAutoSkipCredits.rawValue,
                value: .bool(false),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await settings.refreshFromServer()
        XCTAssertTrue(transport.deletes().contains(.playbackAutoSkipCredits))
        XCTAssertNil(journal.load()[.playbackAutoSkipCredits], "the landed clear leaves the queue")
        XCTAssertFalse(settings.autoSkipCredits)
        XCTAssertFalse(settings.hasDeviceOverride(.autoSkipCredits))
    }

    /// Going back to the profile's value before the one-time import has run
    /// retires only the keys cleared; the rest of the scope still imports.
    func testUsingTheProfileSettingRetiresOnlyThoseKeysFromThePendingImport() async throws {
        let harness = try PlayerSettingsHarness()
        let scopeID = "server-a|profile-1|device"
        harness.settings.retireMigration(
            of: ProfileBackedPlaybackSetting.resolution.keys + ProfileBackedPlaybackSetting.maxBitrate.keys,
            for: scopeID
        )

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: scopeID,
            legacySnapshot: [
                .playbackPreferredQuality: .string("720p"),
                .playbackMaxBitrateKbps: .int(2_000),
                .playerHdrEnabled: .bool(false),
            ],
            effectiveByKey: [
                .playbackPreferredQuality: .init(
                    key: SettingKey.playbackPreferredQuality.rawValue,
                    value: .string("1080p"),
                    source: .scope(.profile),
                    scope: .profile
                ),
                .playbackMaxBitrateKbps: .init(
                    key: SettingKey.playbackMaxBitrateKbps.rawValue,
                    value: .null,
                    source: .contractDefault
                ),
                .playerHdrEnabled: .init(
                    key: SettingKey.playerHdrEnabled.rawValue,
                    value: .bool(true),
                    source: .contractDefault
                ),
            ]
        )

        XCTAssertTrue(imported)
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playerHdrEnabled])
    }

    func testALegacyNoAudioLanguagePreferenceIsNotImportedAsADeviceValue() async throws {
        let harness = try PlayerSettingsHarness()

        let imported = await harness.settings.importLegacySettingsIfNeeded(
            scopeID: "server-a|profile-1|device",
            legacySnapshot: [.playbackAudioLanguage: .null],
            effectiveByKey: [
                .playbackAudioLanguage: .init(
                    key: SettingKey.playbackAudioLanguage.rawValue,
                    value: .string("ja"),
                    source: .scope(.profile),
                    scope: .profile
                ),
            ]
        )

        XCTAssertFalse(imported)
        XCTAssertTrue(harness.transport.writes().isEmpty, "the profile's language must stay in charge")
        XCTAssertFalse(harness.settings.hasDeviceOverride(.audioLanguage))
    }

    func testAResolvedRowsScopeSaysWhetherTheDeviceHasItsOwnValue() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackAudioLanguage.rawValue,
                value: .string("ja"),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
            .init(
                key: SettingKey.playbackAutoPlayNext.rawValue,
                value: .bool(false),
                source: .scope(.profile),
                scope: .profile
            ),
        ]

        await harness.settings.refreshFromServer()

        XCTAssertTrue(harness.settings.hasDeviceOverride(.audioLanguage))
        XCTAssertFalse(harness.settings.hasDeviceOverride(.autoPlayNext))
        XCTAssertEqual(harness.settings.deviceChangedSettingCount, 1)
    }

    /// A build from before the override record synced this scope without
    /// saying which values are the device's own. Until the next refresh,
    /// every synced row counts as the device's own, so Use Profile Setting
    /// stays available rather than looking already chosen.
    func testAnUpgradedScopeWithoutAnOverrideRecordCountsEverySyncedKeyAsTheDevices() throws {
        let suiteName = "settings-upgraded-scope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        let scopeID = "server-a|profile-1|device"

        XCTAssertEqual(PlayerSettings.cachedOverriddenKeys(defaults, scopeID: scopeID), [], "a scope never synced holds nothing")

        defaults.set(true, forKey: "player.serverDeviceSettingsMigration.\(scopeID)")
        XCTAssertEqual(
            PlayerSettings.cachedOverriddenKeys(defaults, scopeID: scopeID),
            Set(SettingKey.playerDeviceSettings)
        )

        defaults.set(
            [SettingKey.playbackAudioLanguage.rawValue],
            forKey: "player.serverDeviceSettings.\(scopeID).player.deviceOverriddenKeys"
        )
        XCTAssertEqual(
            PlayerSettings.cachedOverriddenKeys(defaults, scopeID: scopeID),
            [.playbackAudioLanguage],
            "a recorded answer wins"
        )
    }

    func testAFreshCacheStartsWithNoDeviceValues() throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertFalse(harness.settings.hasDeviceOverride(.audioLanguage))
        XCTAssertEqual(harness.settings.deviceChangedSettingCount, 0)
    }

    func testDeinterlacingKeepsTheViewersChoiceAcrossLaunches() throws {
        let harness = try PlayerSettingsHarness()
        let initial = harness.settings.deinterlaceFieldRate
        let choice: DeinterlaceFieldRatePreference = initial == .film ? .fullMotion : .film
        harness.settings.setDeinterlaceFieldRate(choice)
        let restored = PlayerSettings(defaults: harness.defaults)
        XCTAssertEqual(restored.deinterlaceFieldRate, choice)
        XCTAssertEqual(restored.deviceChangedSettingCount, 1)
        restored.setDeinterlaceFieldRate(initial)
        XCTAssertEqual(restored.deviceChangedSettingCount, 0)
    }

    func testSubtitleAppearanceIsSentAsAnObjectWithItsCamelCaseKeys() async throws {
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()

        var appearance = SubtitleAppearance.default
        appearance.fontSize = .xlarge
        appearance.backgroundOpacity = 40
        await harness.settings.setSubtitleAppearance(appearance)

        let value = try XCTUnwrap(harness.transport.writesByKey()[.playbackSubtitleAppearance]?.value)
        let object = try XCTUnwrap(value.objectValue, "the contract types this key as an object")
        // Not a stringified JSON document the way the legacy registry stored
        // it, and the value's own keys stay camelCase per the contract schema.
        XCTAssertEqual(object["fontSize"], .string("xlarge"))
        XCTAssertEqual(object["backgroundOpacity"], .int(40))
        XCTAssertNil(object["font_size"])
    }

    // MARK: - Typed defaults on refresh

    func testAbsentKeysFallBackToTheContractsTypedDefaults() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setHDREnabled(false)
        harness.settings.setAutoPlayNextEpisode(false)
        await harness.settings.flushPendingDeviceSettings()

        // A server whose contract predates these keys sends no row for them.
        harness.transport.effective = [
            .init(key: SettingKey.playerVideoGravity.rawValue, value: .string("fill"), source: .contractDefault)
        ]
        await harness.settings.refreshFromServer()

        // The generated contract declares both of these true by default, and
        // "the server did not answer" must resolve to that rather than to the
        // zero value of the type.
        XCTAssertTrue(harness.settings.hdrEnabled)
        XCTAssertTrue(harness.settings.autoPlayNextEpisode)
        XCTAssertEqual(harness.settings.videoGravity, .fill)
    }

    func testAServerAuthoredFalseIsHonouredRatherThanTreatedAsUnset() async throws {
        let harness = try PlayerSettingsHarness()
        XCTAssertTrue(harness.settings.hdrEnabled, "precondition: the contract default is on")

        harness.transport.effective = [
            .init(
                key: SettingKey.playerHdrEnabled.rawValue,
                value: .bool(false),
                source: .scope(.profileDevice),
                scope: .profileDevice
            )
        ]
        await harness.settings.refreshFromServer()

        // This is what the deleted empty-string guard would have swallowed. The
        // legacy endpoint could not distinguish "unset" from "false" — it sent
        // "" for both — so the guard had to treat anything unparseable as
        // absent. The canonical endpoint types the value, so a stored false is
        // unambiguous and must win over the default.
        XCTAssertFalse(harness.settings.hdrEnabled)
    }

    func testDefaultSourcedValuesAreAdoptedLikeAnyOtherResolution() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setAutoSkipCredits(true)
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertTrue(harness.settings.autoSkipCredits)

        // Nobody has stored this key anywhere, so the server resolves it to the
        // contract default and says so.
        harness.transport.effective = [
            .init(key: SettingKey.playbackAutoSkipCredits.rawValue, value: .bool(false), source: .contractDefault)
        ]
        await harness.settings.refreshFromServer()

        XCTAssertFalse(harness.settings.autoSkipCredits,
                       "a resolved default is an answer, not a missing one")
    }

    func testRefreshFromServerIfStaleReusesFreshScopeAndRefreshesWhenScopeChanges() async throws {
        let suiteName = "player-settings-stale-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let transport = FakeSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackAutoSkipCredits.rawValue, value: .bool(true), source: .scope(.profileDevice), scope: .profileDevice)
        ]
        var activeScope = "scope-a"
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10)),
            scopeIdentifier: { activeScope }
        )

        let first = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(first, .refreshed)
        let callsAfterFirst = transport.effectiveCalls().count
        XCTAssertGreaterThan(callsAfterFirst, 0)

        let second = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(second, .refreshed)
        XCTAssertEqual(transport.effectiveCalls().count, callsAfterFirst, "fresh scope must not hit the server again")

        activeScope = "scope-b"
        let third = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(third, .refreshed)
        XCTAssertGreaterThan(transport.effectiveCalls().count, callsAfterFirst, "scope change must refresh from server")
    }

    /// A refresh that left a read unanswered, or that put another scope's
    /// cache on screen, leaves nothing for the next Play to reuse.
    func testRefreshFromServerIfStaleRereadsAfterAnIncompleteOrForeignRefresh() async throws {
        let suiteName = "player-settings-stale-incomplete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let transport = FakeSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackAutoSkipCredits.rawValue, value: .bool(true), source: .scope(.profileDevice), scope: .profileDevice)
        ]
        let scope = LockedScopeValue("scope-a")
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10)),
            scopeIdentifier: { scope.value }
        )

        // The buffering batch fails, so this refresh is not a fresh answer.
        transport.onEffectiveValues = { keys in
            if keys == SettingKey.playerBufferingQualitySettings {
                transport.effectiveError = .transport(description: "offline")
            }
        }
        let incomplete = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(incomplete, .refreshed)
        transport.onEffectiveValues = nil
        transport.effectiveError = nil
        var calls = transport.effectiveCalls().count
        let afterIncomplete = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(afterIncomplete, .refreshed)
        XCTAssertGreaterThan(transport.effectiveCalls().count, calls, "an unanswered read must be asked again")

        calls = transport.effectiveCalls().count
        _ = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(transport.effectiveCalls().count, calls, "a complete refresh is reused")

        // Scope B's failed refresh puts B's cache on screen; A must be read
        // again rather than trusting A's stamp.
        scope.value = "scope-b"
        transport.effectiveError = .transport(description: "offline")
        let failedB = await settings.refreshFromServer()
        XCTAssertEqual(failedB, .unavailable)
        transport.effectiveError = nil
        scope.value = "scope-a"
        calls = transport.effectiveCalls().count
        _ = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertGreaterThan(transport.effectiveCalls().count, calls, "A's values are no longer the live ones")
    }

    /// A Play that starts while the same scope's refresh is still reading
    /// waits for that refresh instead of sending its own.
    func testRefreshFromServerIfStaleWaitsForARefreshAlreadyRunning() async throws {
        let suiteName = "player-settings-stale-overlap-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let transport = FakeSettingsTransport()
        transport.effective = [
            .init(key: SettingKey.playbackAutoSkipCredits.rawValue, value: .bool(true), source: .scope(.profileDevice), scope: .profileDevice)
        ]
        let gate = SettingsWriteGate()
        transport.effectiveGate = gate
        await gate.block()
        let settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(transport: transport, debounce: .milliseconds(10)),
            scopeIdentifier: { "scope-a" }
        )

        let running = Task { await settings.refreshFromServer() }
        await gate.waitUntilEntered()
        let play = Task { await settings.refreshFromServerIfStale(maxAge: 300) }
        await Task.yield()
        await gate.release()

        let runningResult = await running.value
        let playResult = await play.value
        XCTAssertEqual(runningResult, .refreshed)
        XCTAssertEqual(playResult, .refreshed)
        XCTAssertEqual(transport.effectiveCalls().filter { $0 == SettingKey.playerReadSettings }.count, 1,
                       "the running refresh answers the Play")

        let calls = transport.effectiveCalls().count
        _ = await settings.refreshFromServerIfStale(maxAge: 300)
        XCTAssertEqual(transport.effectiveCalls().count, calls, "the shared refresh stamped the scope fresh")
    }

    func testRefreshResolvesTheQualityTierFromBothAxes() async throws {
        let harness = try PlayerSettingsHarness()

        harness.transport.effective = [
            .init(
                key: SettingKey.playbackPreferredQuality.rawValue,
                value: .string("720p"),
                source: .scope(.profile),
                scope: .profile
            ),
            .init(
                key: SettingKey.playbackMaxBitrateKbps.rawValue,
                value: .int(3000),
                source: .scope(.profile),
                scope: .profile
            ),
        ]
        await harness.settings.refreshFromServer()

        // The pair is adopted verbatim — not quantized onto this client's
        // ladder — so a web-authored choice is not silently rewritten the next
        // time this client touches a quality control.
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 3000)
        // The derived in-player tier still resolves for playback.
        XCTAssertEqual(harness.settings.preferredQuality, "720p-medium")
    }

    func testRefreshUsesOneBatchedCallForEveryKey() async throws {
        let harness = try PlayerSettingsHarness()

        await harness.settings.refreshFromServer()

        // One batch for the player's keys, one for the keys gated on the
        // manifest revision (Show Next Up Off, plus the cellular pair on
        // iPhone and iPad) and separate buffering, brightness and live buffer reads. A server that
        // predates a newer key would refuse the whole first batch over it.
        let calls = harness.transport.effectiveCalls()
        let cellular = PlayerSettings.offersCellularQuality ? SettingKey.playerCellularQualitySettings : []
        let expectedFollowUps = [
            cellular + SettingKey.playerNextUpSettings,
            SettingKey.playerBufferingQualitySettings,
            SettingKey.playerSubtitleBrightnessSettings,
            SettingKey.playerLiveBufferSettings,
        ]
        XCTAssertEqual(calls.count, 1 + expectedFollowUps.count, "a refresh must be batched, not one call per key")
        XCTAssertEqual(Set(calls[0]), Set(SettingKey.playerReadSettings))
        XCTAssertEqual(Set(calls.dropFirst().map(Set.init)), Set(expectedFollowUps.map(Set.init)))
    }

    /// Apple has no player setting for recaps: the player follows the
    /// profile's value and never writes it back over that choice.
    func testRefreshFollowsAutoSkipRecapWithoutWritingIt() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackAutoSkipRecap.rawValue,
                value: .bool(true),
                source: .scope(.profile),
                scope: .profile
            ),
        ]

        await harness.settings.refreshFromServer()

        XCTAssertTrue(harness.transport.effectiveCalls()[0].contains(.playbackAutoSkipRecap))
        XCTAssertTrue(harness.settings.autoSkipRecap)
        XCTAssertNil(harness.transport.writesByKey()[.playbackAutoSkipRecap])
    }

    /// The web can give this device its own recap value. It counts as a
    /// change "Use Profile Settings" makes, and the reset clears it, so the
    /// device follows the profile again as that reset promises.
    func testUseProfileSettingsClearsADeviceRecapValue() async throws {
        let harness = try PlayerSettingsHarness()
        harness.transport.effective = [
            EffectiveSettingValue(
                key: SettingKey.playbackAutoSkipRecap.rawValue,
                value: .bool(true),
                source: .scope(.profileDevice),
                scope: .profileDevice
            ),
        ]

        await harness.settings.refreshFromServer()

        XCTAssertTrue(harness.settings.autoSkipRecap)
        XCTAssertEqual(harness.settings.deviceChangedSettingCount, 1)
        XCTAssertFalse(
            harness.settings.deviceChangesIncludeDeviceOnlySettings,
            "the recap goes back to the profile's value, not to a default"
        )

        harness.transport.effective = []
        await harness.settings.resetPlaybackDeviceOverrides()

        XCTAssertTrue(harness.transport.deletes().contains(.playbackAutoSkipRecap))
        XCTAssertFalse(harness.settings.autoSkipRecap)
        XCTAssertEqual(harness.settings.deviceChangedSettingCount, 0)
    }

    func testRefreshAdoptsEverySyncedPlayerSetting() async throws {
        let harness = try PlayerSettingsHarness()
        var appearance = SubtitleAppearance.default
        appearance.fontSize = .xxlarge
        appearance.fontColor = "#facc15"
        appearance.backgroundOpacity = 35
        appearance.position = .top

        let values: [SettingKey: SettingJSONValue] = [
            .playbackPreferredQuality: .string("1080p"),
            .playbackMaxBitrateKbps: .int(6_500),
            .playbackAudioLanguage: .string("fr-CA"),
            .playbackIntroSkipMode: .string("never"),
            .playbackAutoSkipCredits: .bool(true),
            .playbackAutoPlayNext: .bool(false),
            .playbackNextUpPromptSeconds: .int(75),
            .playbackSubtitleAppearance: try SettingJSONValue.encoding(appearance),
            .playerHdrEnabled: .bool(false),
            .playerDolbyVisionEnabled: .bool(false),
            .playerSeekCacheEnabled: .bool(false),
            .playerPlaybackSpeed: .double(1.75),
            .playerSubtitleSyncMs: .int(-250),
            .playerVideoGravity: .string("stretch"),
            .playerOrientationMode: .string("rotateFreely"),
        ]
        XCTAssertEqual(Set(values.keys), Set(SettingKey.playerDeviceSettings))
        harness.transport.effective = SettingKey.playerDeviceSettings.compactMap { key in
            guard let value = values[key] else { return nil }
            return EffectiveSettingValue(
                key: key.rawValue,
                value: value,
                source: .scope(.profileDevice),
                scope: .profileDevice
            )
        }

        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.preferredQualityResolution, "1080p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 6_500)
        XCTAssertEqual(harness.settings.audioLanguage, "fr-CA")
        XCTAssertEqual(harness.settings.introSkipMode, .never)
        XCTAssertTrue(harness.settings.autoSkipCredits)
        XCTAssertFalse(harness.settings.autoPlayNextEpisode)
        XCTAssertEqual(harness.settings.nextUpPromptSeconds, 75)
        XCTAssertEqual(harness.settings.subtitleAppearance, appearance.sanitized())
        XCTAssertTrue(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertFalse(harness.settings.hdrEnabled)
        XCTAssertFalse(harness.settings.dolbyVisionEnabled)
        XCTAssertFalse(harness.settings.seekCacheEnabled)
        XCTAssertEqual(harness.settings.playbackSpeed, 1.75)
        XCTAssertEqual(harness.settings.subtitleSyncMs, -250)
        XCTAssertEqual(harness.settings.videoGravity, .stretch)
        XCTAssertEqual(harness.settings.playerOrientationMode, .rotateFreely)
    }

    func testASubtitleAppearanceResolvedAtTheProfileIsNotADeviceOverride() async throws {
        let harness = try PlayerSettingsHarness()

        harness.transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["fontSize": "xxlarge"],
                source: .scope(.profile),
                scope: .profile
            )
        ]
        await harness.settings.refreshFromServer()

        // Inherited, not adopted as this device's own override: the scope the
        // value resolved at is what distinguishes them.
        XCTAssertFalse(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertEqual(harness.settings.effectiveSubtitleAppearance.fontSize, .xxlarge)

        harness.transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["fontSize": "small"],
                source: .scope(.profileDevice),
                scope: .profileDevice
            )
        ]
        await harness.settings.refreshFromServer()

        XCTAssertTrue(harness.settings.subtitleUsesDeviceAppearanceOverride)
        XCTAssertEqual(harness.settings.subtitleAppearance.fontSize, .small)
    }

    func testAPartialStoredAppearanceKeepsTheDefaultsForOmittedProperties() async throws {
        let harness = try PlayerSettingsHarness()

        // The schema calls a stored appearance a sparse override, so a document
        // naming one property must not blank the other eight.
        harness.transport.effective = [
            .init(
                key: SettingKey.playbackSubtitleAppearance.rawValue,
                value: ["position": "top"],
                source: .scope(.profileDevice),
                scope: .profileDevice
            )
        ]
        await harness.settings.refreshFromServer()

        XCTAssertEqual(harness.settings.subtitleAppearance.position, .top)
        XCTAssertEqual(harness.settings.subtitleAppearance.fontColor, SubtitleAppearance.default.fontColor)
        XCTAssertEqual(harness.settings.subtitleAppearance.fontSize, SubtitleAppearance.default.fontSize)
    }

    func testResetClearsOnlyPlaybackKeysAtTheDeviceScope() async throws {
        let harness = try PlayerSettingsHarness()

        await harness.settings.resetPlaybackDeviceOverrides()

        // Playback reset is strictly scoped to Playback keys:
        // subtitles, brightness, subtitle sync, playback speed, video gravity,
        // orientation, and HDR/DV/SeekCache hardware settings stay untouched.
        XCTAssertEqual(Set(harness.transport.deletes()), Set(SettingKey.playbackResetKeys))
    }

    func testOldServerResetLeavesANewerQualitySelectionAlone() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setIntroSkipMode(.always)
        let gate = SettingsWriteGate()
        await gate.block()
        harness.transport.effectiveGate = gate
        harness.transport.effectiveError = .serverUpgradeRequired
        harness.transport.failNextDeletes(SettingKey.playbackResetKeys.count, with: .serverUpgradeRequired)
        let reset = Task { await harness.settings.resetPlaybackDeviceOverrides() }
        await gate.waitUntilEntered()
        harness.transport.failNextWrites(1, with: .serverUpgradeRequired)
        harness.settings.setQualityResolution("720p")
        let expected = harness.settings.preferredQualityResolution
        XCTAssertNotEqual(expected, "auto")
        await gate.release()
        await reset.value
        XCTAssertEqual(harness.settings.preferredQualityResolution, expected)
        XCTAssertTrue(harness.settings.deviceOverriddenKeys.contains(.playbackPreferredQuality))
        XCTAssertEqual(harness.settings.introSkipMode, .ask)
    }

    func testAnOldServerResetAppliesPlaybackContractDefaultsAndPreservesSubtitlesAndHardware() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "720p")))
        harness.settings.setIntroSkipMode(.always)
        harness.settings.setHDREnabled(false)
        var appearance = SubtitleAppearance.default
        appearance.fontSize = .xlarge
        await harness.settings.setSubtitleAppearance(appearance)
        harness.transport.reset()
        harness.transport.failNextDeletes(
            SettingKey.playbackResetKeys.count,
            with: .serverUpgradeRequired
        )
        harness.transport.effectiveError = .serverUpgradeRequired

        await harness.settings.resetPlaybackDeviceOverrides()

        XCTAssertEqual(harness.settings.preferredQualityResolution, "auto")
        XCTAssertNil(harness.settings.maxBitrateKbps)
        XCTAssertEqual(harness.settings.introSkipMode, .ask)
        XCTAssertFalse(harness.settings.hdrEnabled, "hardware settings stay untouched by Playback reset")
        XCTAssertEqual(harness.settings.subtitleAppearance.fontSize, .xlarge, "subtitles stay untouched by Playback reset")

        let attemptedDeletes = harness.transport.deletes().count
        harness.transport.succeedFromNowOn()
        await harness.settings.flushPendingDeviceSettings()
        XCTAssertEqual(
            harness.transport.deletes().count,
            attemptedDeletes,
            "old-server reset deletes must not replay after the server is upgraded"
        )
    }

    func testAnUnavailableRefreshKeepsCachedValues() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "720p")))
        harness.settings.setIntroSkipMode(.always)
        harness.transport.effectiveError = .transport(description: "offline")

        let result = await harness.settings.refreshFromServer()

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(harness.settings.preferredQualityResolution, "720p")
        XCTAssertEqual(harness.settings.maxBitrateKbps, 2_000)
        XCTAssertEqual(harness.settings.introSkipMode, .always)
    }

    // MARK: - Intro skip mode

    func testTheModeIsReadFromTheEnumNotTheDeprecatedBoolean() async throws {
        let harness = try PlayerSettingsHarness()
        // The server still resolves the boolean as the lossy mirror of the
        // enum; `never` reads back as false there and must not become `ask`.
        harness.transport.effective = [
            .init(key: SettingKey.playbackIntroSkipMode.rawValue, value: .string("never"), source: .contractDefault),
            .init(key: SettingKey.playbackAutoSkipIntro.rawValue, value: .bool(false), source: .contractDefault),
        ]

        let result = await harness.settings.refreshFromServer()

        XCTAssertEqual(result, .refreshed)
        XCTAssertEqual(harness.settings.introSkipMode, .never)
        let calls = harness.transport.effectiveCalls()
        XCTAssertTrue(calls[0].contains(.playbackIntroSkipMode))
        XCTAssertFalse(calls.contains { $0.contains(.playbackAutoSkipIntro) })
    }

    func testSettingTheModeNeverWritesTheDeprecatedBoolean() async throws {
        let harness = try PlayerSettingsHarness()

        harness.settings.setIntroSkipMode(.never)
        await harness.settings.flushPendingDeviceSettings()

        // The server mirrors the pair, and false -> ask would undo the never.
        XCTAssertEqual(harness.transport.writes().map(\.key), [.playbackIntroSkipMode])
        XCTAssertEqual(harness.transport.writes().first?.value, .string("never"))
        XCTAssertFalse(harness.settings.autoSkipIntro)
    }

    func testTheLegacySnapshotCarriesTheCachedModeAsTheEnum() async throws {
        let harness = try PlayerSettingsHarness()
        harness.settings.setIntroSkipMode(.always)

        let snapshot = harness.settings.legacySnapshot()

        XCTAssertEqual(snapshot[.playbackIntroSkipMode], .string("always"))
        XCTAssertNil(snapshot[.playbackAutoSkipIntro], "the boolean is the server's mirror, never migrated")
    }

    // MARK: - Playback speed alignment

    func testPlaybackSpeedIsSnappedToTheContractsStepGrid() async throws {
        let harness = try PlayerSettingsHarness()

        // The contract declares step 0.05 from a 0.25 minimum, and the server
        // rejects anything off that grid — including a value that arrived at
        // 1.7500000000000002 through ordinary double arithmetic.
        harness.settings.setPlaybackSpeed(1.33)
        await harness.settings.flushPendingDeviceSettings()

        let value = try XCTUnwrap(harness.transport.writesByKey()[.playerPlaybackSpeed]?.value)
        let speed = try XCTUnwrap(value.doubleValue)
        let steps = (speed - 0.25) / 0.05
        XCTAssertEqual(steps, steps.rounded(), accuracy: 1e-9,
                       "\(speed) is not on the contract's 0.05 grid")
        XCTAssertEqual(speed, 1.35, accuracy: 1e-9)
    }

    func testPlaybackSpeedIsClampedToTheContractsRange() async throws {
        let harness = try PlayerSettingsHarness()

        harness.settings.setPlaybackSpeed(9.0)
        XCTAssertEqual(harness.settings.playbackSpeed, 3.0)
        harness.settings.setPlaybackSpeed(0.01)
        XCTAssertEqual(harness.settings.playbackSpeed, 0.25)
    }

    // MARK: - Quality axes

    func testEveryQualityTierRoundTripsThroughTheTwoAxes() throws {
        // Splitting and rejoining must be the identity for every id this
        // client's picker can produce, or a user's tier would silently drift a
        // rung on the first refresh after they set it.
        for option in ApplePlaybackQuality.settingsOptions {
            let axes = AppleQualityAxes.split(option.id)
            XCTAssertEqual(
                AppleQualityAxes.join(resolution: axes.resolution, bitrateKbps: axes.bitrateKbps),
                option.id,
                "\(option.id) did not survive the round trip"
            )
        }
    }

    func testSplitProducesOnlyContractEnumMembers() throws {
        // The whole reason for the split: the server validates this key against
        // its enum, so anything else is a permanent invalid_value.
        for option in ApplePlaybackQuality.settingsOptions {
            let resolution = AppleQualityAxes.split(option.id).resolution
            XCTAssertTrue(
                AppleQualityAxes.resolutionMembers.contains(resolution),
                "\(option.id) split to \(resolution), which the contract's enum does not allow"
            )
        }
    }

    func testTheTightestTierKeepsItsCapRatherThanWidening() throws {
        // 328p predates the contract's ladder and has no member of its own. It
        // maps up to 480p but keeps its 700 kbps cap, because dropping the cap
        // would uncap the connection of the user who asked for the least.
        let axes = AppleQualityAxes.split("328p")
        XCTAssertEqual(axes.resolution, "480p")
        XCTAssertEqual(axes.bitrateKbps, 700)
    }

    /// The stored resolution is what the join answers with, on every client.
    ///
    /// This is the cross-client contract: the V3 start request carries only a
    /// bare resolution, so a join that traded a resolution tier away to stay
    /// under the cap would send `720p` from a pair the web and Android send
    /// `1080p` from. Apple's ladder having no 1080p rung below 8 Mbps is a fact
    /// about its rung table, not about the user's choice.
    func testASharedPresetResolvesToItsOwnResolutionNotALowerOne() throws {
        for (resolution, bitrateKbps) in [("1080p", 10_000), ("1080p", 6_000), ("1080p", 3_000),
                                          ("720p", 4_000), ("720p", 2_000), ("480p", 1_500)] {
            let id = AppleQualityAxes.join(resolution: resolution, bitrateKbps: bitrateKbps)
            XCTAssertEqual(
                AppleQualityAxes.split(id).resolution, resolution,
                "\(resolution) at \(bitrateKbps) kbps joined to \(id), a different resolution"
            )
        }
    }

    /// The web's two 1080p presets map to 1080p rungs, as on the other clients.
    func testTheWebs1080pPresetsStay1080p() throws {
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: 6_000), "1080p-8")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: 3_000), "1080p-8")
    }

    /// The bitrate axis still chooses *which* rung of the stored resolution.
    func testTheCapChoosesTheRungWithinTheStoredResolution() throws {
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: 12_000), "1080p-medium")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: 20_000), "1080p-high")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "720p", bitrateKbps: 3_000), "720p-medium")
    }

    func testACapBelowEveryRungKeepsTheResolutionAndTakesTheSmallestRung() throws {
        // The resolution is what the request carries, so it is kept; the cap is
        // enforced at request time instead of by shrinking the picture.
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: 300), "1080p-8")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "480p", bitrateKbps: 300), "328p")
    }

    func testAStoredOriginalQualityRanksLikeAuto() throws {
        let sevenTwenty = Self.version(fileId: 1, resolution: "720p", bitrateKbps: 4_000)
        let fourK = Self.version(fileId: 2, resolution: "2160p", bitrateKbps: 30_000)
        let versions = [sevenTwenty, fourK]

        // The stored quality goes through normalizeStoredId, which reads
        // "original" as Auto, the nil preference.
        XCTAssertEqual(ApplePlaybackQuality.normalizeStoredId("original"), ApplePlaybackQuality.autoId)
        for lastFileId in [nil, sevenTwenty.fileId] {
            XCTAssertEqual(
                DetailVersionSelection.displayVersion(
                    versions: versions, selectedFileId: nil, lastFileId: lastFileId, lastFileInProgress: false, preferredQualityId: "original"
                )?.fileId,
                DetailVersionSelection.displayVersion(
                    versions: versions, selectedFileId: nil, lastFileId: lastFileId, lastFileInProgress: false, preferredQualityId: "auto"
                )?.fileId
            )
        }
    }

    func testAnUncappedResolutionPicksThatResolutionsBestTier() throws {
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1080p", bitrateKbps: nil), "1080p-high")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "720p", bitrateKbps: nil), "720p-high")
    }

    func testTheContracts4KResolutionRemainsDistinctFromAuto() throws {
        let option = try XCTUnwrap(
            ApplePlaybackQuality.settingsOptions.first(where: { $0.id == "2160p" })
        )
        XCTAssertEqual(option.labelWithBitrate, "4K")
        XCTAssertNil(option.subtitle)
        XCTAssertEqual(ApplePlaybackQuality.normalizeStoredId("2160p"), "2160p")
        XCTAssertEqual(ApplePlaybackQuality.normalizeStoredId("4K"), "2160p")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "2160p", bitrateKbps: nil), "2160p")
        XCTAssertEqual(
            AppleQualityAxes.split("2160p"),
            .init(resolution: "2160p", bitrateKbps: nil)
        )
    }

    func testAFixedInPlayerRungReplacesTheSavedCapAndAutoKeepsIt() throws {
        XCTAssertEqual(
            AppleQualityAxes.resolvedBitrateCap(
                qualityOverride: nil,
                fallbackBitrateKbps: 6_000
            ),
            6_000,
            "a foreign stored cap must survive exactly when there is no session override"
        )
        XCTAssertEqual(
            AppleQualityAxes.resolvedBitrateCap(
                qualityOverride: "auto",
                fallbackBitrateKbps: 3_000
            ),
            3_000,
            "Auto picked in the player keeps the saved cap"
        )
        XCTAssertNil(
            AppleQualityAxes.resolvedBitrateCap(
                qualityOverride: "auto",
                fallbackBitrateKbps: nil
            ),
            "Auto with a saved \"No limit\" sends no cap"
        )
        XCTAssertEqual(
            AppleQualityAxes.resolvedBitrateCap(
                qualityOverride: "1080p-high",
                fallbackBitrateKbps: 3_000
            ),
            20_000,
            "a higher in-player rung must replace, not retain, the lower persisted cap"
        )
    }

    func testUnknownResolutionsStillResolveToAuto() throws {
        XCTAssertEqual(AppleQualityAxes.join(resolution: nil, bitrateKbps: 4000), "auto")
        // A member added by a newer server that this build has never seen.
        XCTAssertEqual(AppleQualityAxes.join(resolution: "1440p", bitrateKbps: nil), "auto")
    }

    func testAStoredOriginalQualityMapsToAuto() throws {
        XCTAssertEqual(ApplePlaybackQuality.normalizeStoredId("original"), "auto")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "original", bitrateKbps: nil), "auto")
        XCTAssertEqual(AppleQualityAxes.join(resolution: "original", bitrateKbps: 6_000), "auto")
        XCTAssertEqual(AppleQualityAxes.split("original"), .auto)
        XCTAssertFalse(ApplePlaybackQuality.settingsOptions.contains { $0.id == "original" })
    }

    func testRecoveryLoadRequestsKeepTheSessionQualityOverride() throws {
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie-1",
            preferredFileId: 10,
            preferredAudioTrackIndex: 2,
            preferredSubtitleTrackIndex: 3,
            preferredSidecarSubtitleTrackId: 4,
            startFromBeginning: true,
            offlineDownloadId: "download-1",
            preferredQualityOverride: "720p-high"
        )

        let recovery = original.copyForRecovery(
            preferredFileId: 11,
            preferredAudioTrackIndex: 5,
            preferredSubtitleTrackIndex: 6,
            preferredSidecarSubtitleTrackId: 7,
            offlineDownloadId: nil
        )

        XCTAssertEqual(recovery.contentId, "movie-1")
        XCTAssertEqual(recovery.preferredFileId, 11)
        XCTAssertEqual(recovery.preferredAudioTrackIndex, 5)
        XCTAssertEqual(recovery.preferredSubtitleTrackIndex, 6)
        XCTAssertEqual(recovery.preferredSidecarSubtitleTrackId, 7)
        XCTAssertFalse(recovery.startFromBeginning)
        XCTAssertNil(recovery.offlineDownloadId)
        XCTAssertEqual(recovery.preferredQualityOverride, "720p-high")
    }

    // MARK: - Helpers

    /// A source file with only the two fields the quality policy reads.
    private static func version(fileId: Int, resolution: String, bitrateKbps: Int) -> FileVersion {
        FileVersion(
            fileId: fileId,
            fileName: nil,
            resolution: resolution,
            codecVideo: "h264",
            codecAudio: "aac",
            hdr: false,
            container: "mp4",
            fileSize: nil,
            duration: nil,
            bitrate: bitrateKbps,
            videoTracks: nil,
            audioTracks: nil,
            subtitleTracks: nil,
            chapters: nil
        )
    }
}

// MARK: - Fakes

/// A ``PlayerSettingsTransport`` that records what it was asked to do and can
/// be told to fail in the ways the real API fails.
final class FakeSettingsTransport: PlayerSettingsTransport, @unchecked Sendable {
    struct Write: Equatable {
        let key: SettingKey
        let value: SettingJSONValue
        let profileId: String?
        var scope: PlayerSettingWriteScope = .profileDevice
    }

    struct Delete: Equatable {
        let key: SettingKey
        let scope: PlayerSettingWriteScope
    }

    /// What the next `effectiveValues` call answers with, filtered like the
    /// server to the keys the call asked for.
    var effective: [EffectiveSettingValue] = []
    var effectiveError: SettingsAPIError?
    /// Invoked as each `effectiveValues` call enters, before it answers: the
    /// seam a test uses to change scope or fail one batch mid-refresh.
    var onEffectiveValues: (([SettingKey]) -> Void)?
    /// The manifest revision `effectiveValues` reports. Defaults to this
    /// build's head so most tests simulate a fully current server; a test of
    /// revision-gated behavior overrides it to an older value.
    var revision: Int = SettingKey.revision
    /// Keys this server defines whatever its revision, as a pre-release
    /// server that carries a key at an earlier revision does.
    var alsoDefines: Set<SettingKey> = []
    /// Artificial latency, so a test can overlap two flushes.
    var writeDelay: Duration?
    /// Models the production transport resolving the active profile after an
    /// asynchronous suspension rather than receiving the queued profile.
    var currentProfileId: (@Sendable () -> String?)?
    /// Invoked as an attempt enters the transport, before artificial latency.
    var onAttemptStart: (() -> Void)?
    /// Invoked as each write is attempted, before its outcome is decided —
    /// the seam a test uses to enqueue a newer value mid-drain.
    var onWrite: ((Write) -> Void)?
    /// Invoked as each delete is attempted, before its outcome is decided.
    var onDelete: ((Delete) -> Void)?
    let writeGate = SettingsWriteGate()
    /// When set, each `effectiveValues` call waits here first, so a test can
    /// hold a refresh mid-read.
    var effectiveGate: SettingsWriteGate?
    /// Suspend delivery after taking the snapshot, so an edit can finish first.
    var nextUpResponseGate: SettingsWriteGate?

    private let lock = NSRecursiveLock()
    private var recordedWrites: [Write] = []
    private var recordedDeletes: [Delete] = []
    private var recordedEffectiveCalls: [[SettingKey]] = []
    private var writeFailures = 0
    private var writeError: SettingsAPIError = .transport(description: "stub")
    private var deleteFailures = 0
    private var deleteError: SettingsAPIError = .transport(description: "stub")
    private var cancelledAttempts = 0

    func failNextWrites(_ count: Int, with error: SettingsAPIError) {
        lock.lock()
        writeFailures = count
        writeError = error
        lock.unlock()
    }

    func failNextDeletes(_ count: Int, with error: SettingsAPIError) {
        lock.lock()
        deleteFailures = count
        deleteError = error
        lock.unlock()
    }

    func succeedFromNowOn() {
        lock.lock()
        writeFailures = 0
        deleteFailures = 0
        lock.unlock()
    }

    func reset() {
        lock.lock()
        recordedWrites.removeAll()
        recordedDeletes.removeAll()
        recordedEffectiveCalls.removeAll()
        lock.unlock()
    }

    func writes() -> [Write] {
        lock.lock()
        defer { lock.unlock() }
        return recordedWrites
    }

    /// The last write per key, which is what a caller asserting "what did this
    /// setter send" wants.
    func writesByKey() -> [SettingKey: Write] {
        var byKey: [SettingKey: Write] = [:]
        for write in writes() {
            byKey[write.key] = write
        }
        return byKey
    }

    func deletes() -> [SettingKey] {
        scopedDeletes().map(\.key)
    }

    func scopedDeletes() -> [Delete] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDeletes
    }

    func effectiveCalls() -> [[SettingKey]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEffectiveCalls
    }

    // MARK: PlayerSettingsTransport

    func effectiveValues(keys: [SettingKey]) async throws -> EffectiveSettingValuesResponse {
        if let effectiveGate { await effectiveGate.waitIfBlocked() }
        let (settings, error, reportedRevision, additionalKeys) = lock.withLock {
            // The callback can change effectiveError while other refresh batches run.
            onEffectiveValues?(keys)
            recordedEffectiveCalls.append(keys)
            let requested = Set(keys.map(\.rawValue))
            let values = effective.filter { requested.contains($0.key) }
            return (values, effectiveError, revision, alsoDefines)
        }
        if keys.contains(.playbackNextUpEnabled) {
            await nextUpResponseGate?.waitIfBlocked()
        }
        if let error { throw error }
        // Like the server, refuse a batch naming a key it doesn't define.
        if let undefined = keys.first(where: { !$0.isServed(atRevision: reportedRevision) && !additionalKeys.contains($0) }) {
            throw SettingsAPIError.unknownSetting(key: undefined.rawValue)
        }
        return EffectiveSettingValuesResponse(settings: settings, revision: reportedRevision)
    }

    func putValue(
        key: SettingKey,
        scope: PlayerSettingWriteScope,
        value: SettingJSONValue,
        profileId: String?
    ) async throws {
        try failIfCancelled()
        onAttemptStart?()
        await writeGate.waitIfBlocked()
        if let writeDelay {
            try? await Task.sleep(for: writeDelay)
        }
        try failIfCancelled()
        let write = Write(
            key: key,
            value: value,
            profileId: profileId ?? currentProfileId?(),
            scope: scope
        )
        let error = lock.withLock { () -> SettingsAPIError? in
            recordedWrites.append(write)
            guard writeFailures > 0 else { return nil }
            writeFailures -= 1
            return writeError
        }
        onWrite?(write)
        if let error { throw error }
    }

    func deleteValue(key: SettingKey, scope: PlayerSettingWriteScope, profileId: String?) async throws {
        try failIfCancelled()
        await writeGate.waitIfBlocked()
        try failIfCancelled()
        let delete = Delete(key: key, scope: scope)
        let error = lock.withLock { () -> SettingsAPIError? in
            recordedDeletes.append(delete)
            guard deleteFailures > 0 else { return nil }
            deleteFailures -= 1
            return deleteError
        }
        onDelete?(delete)
        if let error { throw error }
    }

    /// Behave the way `URLSession` does when the enclosing task is cancelled.
    ///
    /// Without this the fake is *more forgiving than the network*: it is pure
    /// in-process work whose only suspension is a `try?`-swallowed sleep, so a
    /// drain running under a cancelled task succeeds here and fails against a
    /// real server with `NSURLErrorCancelled`. That is precisely the shape of
    /// the debounce bug this suite has to be able to see — the request never
    /// leaves the device, `HTTPClient` reports it as `.network`,
    /// `SettingsAPIError.from` maps it to `.transport`, and the write only
    /// lands on the first backoff retry.
    private func failIfCancelled() throws {
        guard !Task.isCancelled else {
            recordCancellation()
            throw SettingsAPIError.transport(description: "cancelled")
        }
    }

    private func recordCancellation() {
        lock.lock()
        cancelledAttempts += 1
        lock.unlock()
    }

    /// How many sends were attempted under a cancelled task.
    func cancelledAttemptCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelledAttempts
    }
}

actor SettingsWriteGate {
    private var isBlocked = false
    private var remainingUnblockedEntries = 0
    private(set) var hasBlockedEntry = false
    private var hasEntered = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func block(afterUnblockedEntries: Int = 0) {
        isBlocked = true
        remainingUnblockedEntries = afterUnblockedEntries
        hasBlockedEntry = false
    }

    func waitIfBlocked() async {
        hasEntered = true
        let observers = entryWaiters
        entryWaiters.removeAll()
        for observer in observers {
            observer.resume()
        }
        guard isBlocked else { return }
        if remainingUnblockedEntries > 0 {
            remainingUnblockedEntries -= 1
            return
        }
        hasBlockedEntry = true
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        isBlocked = false
        let resumptions = releaseWaiters
        releaseWaiters.removeAll()
        for continuation in resumptions {
            continuation.resume()
        }
    }
}

/// A ``PlayerSettingsWriteJournal`` in memory, so a test can hand the same
/// "disk" to a second flusher and model a relaunch without touching
/// `UserDefaults`.
final class InMemoryWriteJournal: PlayerSettingsWriteJournal, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [SettingKey: PendingSettingWrite] = [:]

    var stored: [SettingKey: PendingSettingWrite] {
        get { load() }
        set { save(newValue) }
    }

    func load() -> [SettingKey: PendingSettingWrite] {
        lock.lock()
        defer { lock.unlock() }
        return contents
    }

    func save(_ pending: [SettingKey: PendingSettingWrite]) {
        lock.lock()
        contents = pending
        lock.unlock()
    }

    func retire(_ key: SettingKey, matching write: PendingSettingWrite) {
        lock.lock()
        if let persisted = contents[key],
           persisted.operation == write.operation {
            contents.removeValue(forKey: key)
        }
        lock.unlock()
    }

    func acknowledge(
        _ key: SettingKey,
        storing profileValue: SettingJSONValue,
        matching write: PendingSettingWrite,
        leaving remainder: PendingSettingWrite?
    ) {
        lock.lock()
        if let persisted = contents[key] {
            if persisted.hasSameDesiredState(as: write) {
                contents[key] = remainder
            } else if persisted.owedProfileValue == profileValue {
                contents[key] = persisted.droppingOwedProfileValue()
            }
        }
        lock.unlock()
    }
}

/// Lock-backed key list for @Sendable flusher observers.
final class LockedKeys: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SettingKey] = []

    var value: [SettingKey] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ keys: [SettingKey]) {
        lock.lock()
        stored = keys
        lock.unlock()
    }

    func append(_ key: SettingKey) {
        lock.lock()
        stored.append(key)
        lock.unlock()
    }
}

/// Lock-backed mutable scope for @Sendable journal-provider closures.
final class LockedScopeValue: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String

    init(_ value: String) {
        stored = value
    }

    var value: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

/// A ``PlayerSettings`` wired to a fake transport and an isolated
/// `UserDefaults`, so a test never touches the singleton, the network, or the
/// simulator's shared preferences.
@MainActor
final class PlayerSettingsHarness {
    let settings: PlayerSettings
    let transport: FakeSettingsTransport
    let defaults: UserDefaults

    private let suiteName: String

    init(
        debounce: Duration = .milliseconds(10),
        retryPolicy: PlayerSettingsFlusher.RetryPolicy = .default
    ) throws {
        let suiteName = "player-settings-flush-tests-\(UUID().uuidString)"
        self.suiteName = suiteName
        self.defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        // Reset and relaunch must use the same partition as the cache. If the
        // test host has a profile, start its isolated suite with no overrides
        // and no legacy settings to import. Migration tests seed their own scope.
        if let scope = PlayerSettings.currentScopeIdentifier {
            defaults.set(true, forKey: "player.serverDeviceSettingsMigration.\(scope)")
            defaults.set([String](), forKey: "player.serverDeviceSettings.\(scope).player.deviceOverriddenKeys")
        }
        self.transport = FakeSettingsTransport()
        self.settings = PlayerSettings(
            defaults: defaults,
            flusher: PlayerSettingsFlusher(transport: transport, debounce: debounce, retryPolicy: retryPolicy)
        )
    }

    deinit {
        // The suite is uniquely named per test, so nothing leaks between them;
        // this only keeps the simulator's preferences directory from growing a
        // plist per test run.
        UserDefaults().removePersistentDomain(forName: suiteName)
    }
}
