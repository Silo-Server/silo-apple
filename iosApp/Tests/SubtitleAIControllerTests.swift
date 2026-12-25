//
//  SubtitleAIControllerTests.swift
//  SiloTests
//
//  Controller-level tests for the poller-vs-websocket completion race — the
//  highest-risk seam in the AI subtitle pipeline. The
//  websocket `completed` path and the poller-authority terminal path BOTH route
//  through `completePersistedHandoff`, guarded by the `handedOffJobIds` latch, so
//  the persisted track must register EXACTLY once regardless of which driver
//  wins — and in every ordering the live coordinator must close its synthetic
//  track and reach `.completed` (so a dropped socket never strands the viewer
//  in `.streaming` with an orphaned live row).
//
//  Driven headless: a REAL `LiveSubtitleCoordinator` over fake controls/sink,
//  a stubbed handoff-listing fetch, and the controller's test seams that seed
//  `activeJob` without the network. No HTTP, no libass, no player.
//

import XCTest
import Foundation
@testable import Silo

@MainActor
final class SubtitleAIControllerTests: XCTestCase {

    // MARK: - Fakes (mirror LiveSubtitleCoordinatorTests' seams)

    private final class FakeControls: LivePlaybackControls {
        var isPlaying: Bool
        init(isPlaying: Bool) { self.isPlaying = isPlaying }
        func pause() { isPlaying = false }
        func play() { isPlaying = true }
    }

    private final class FakeSink: LiveSubtitleSink {
        private(set) var registerCount = 0
        private(set) var closeCount = 0
        private(set) var lastRegisteredId: Int?
        private(set) var closedKeys: [String] = []

        func installLiveTrack(trackKey: String, label: String?, language: String?) {}
        func feedCue(_ cue: PlaybackRealtimeSubtitleCue) {}
        func selectLive(trackKey: String) {}
        func closeLiveTrack(trackKey: String) { closeCount += 1; closedKeys.append(trackKey) }
        // The M5 seamless-swap variant: in production the VM performs the close
        // after the persisted selection lands; headless, we count it the same
        // (the coordinator has finished with the synthetic track either way).
        func closeLiveTrackAfterPersistedSelected(trackKey: String) {
            closeCount += 1; closedKeys.append(trackKey)
        }
        private(set) var restored: [Int64?] = []
        private(set) var failureNotices: [String] = []
        func restorePriorSelection(_ selection: Int64?) { restored.append(selection) }
        func registerPersisted(subtitleId: Int) { registerCount += 1; lastRegisteredId = subtitleId }
        func showPreparingNotice() {}
        func showFailureNotice(_ message: String) { failureNotices.append(message) }
    }

    /// Clock whose scheduled action is fired (or cancelled) on demand.
    private final class ManualClock: LiveSubtitleClock {
        final class Handle: LiveSubtitleCancellable {
            var cancelled = false
            func cancel() { cancelled = true }
        }
        private(set) var lastAction: (@MainActor () -> Void)?
        func scheduleSafetyResume(
            after seconds: TimeInterval,
            _ action: @escaping @MainActor () -> Void
        ) -> LiveSubtitleCancellable {
            lastAction = action
            return Handle()
        }

        /// Fire the most recently scheduled safety action (simulates timeout).
        func fire() { lastAction?() }
    }

    // MARK: - Builders

    /// One harness: a real coordinator + controller wired to fakes. The
    /// controller's `registerAndSelectDescriptor` increments `registerSelectCount`
    /// (this is what the SHARED latched handoff invokes exactly once); the
    /// coordinator's own `registerPersisted` is recorded separately on the sink.
    private struct Harness {
        let controller: SubtitleAIController
        let coordinator: LiveSubtitleCoordinator
        let sink: FakeSink
        let controls: FakeControls
        let clock: ManualClock
        /// OWNED handoffs (auto-select): the shared latched handoff for a job
        /// this client started.
        let registerSelectCount: () -> Int
        /// REGISTER-ONLY handoffs (no auto-select): the `subtitle_ready`
        /// broadcast path for a track finished elsewhere. The descriptor carries
        /// the synthesized combined `index`, not the DB id, so we record that.
        let registerOnlyCount: () -> Int
        /// The combined `index` of the last register-only (`ready`) handoff.
        let lastRegisterOnlyIndex: () -> Int?
        let waitForRegisterSelectCount: (Int) async -> Void
        let waitForRegisterOnlyCount: (Int) async -> Void
    }

    private func makeHarness(
        mediaFileId: Int = 1,
        downloaded: [DownloadedSubtitle],
        isPlaying: Bool = true,
        priorSelection: Int64? = nil,
        fetch: (@Sendable (Int) async throws -> [DownloadedSubtitle])? = nil,
        servesNewRows: Bool = true,
        viewerPickedMeanwhile: @escaping @MainActor () -> Bool = { false },
        replanOntoStoredSubtitle: @escaping @MainActor (DownloadedSubtitle, Int) -> Bool = { _, _ in false }
    ) -> Harness {
        let controls = FakeControls(isPlaying: isPlaying)
        let sink = FakeSink()
        let clock = ManualClock()
        let coordinator = LiveSubtitleCoordinator(
            controls: controls,
            sink: sink,
            clock: clock,
            selectionSnapshot: { priorSelection }
        )

        let counters = HandoffCounters()
        let controller = SubtitleAIController(
            mediaFileId: { mediaFileId },
            currentTime: { 0 },
            sessionId: { "sess-1" },
            realtimeUnavailable: { false },
            liveCoordinator: coordinator,
            handoffContext: {
                SubtitleAIController.HandoffContext(
                    sessionId: "sess-1",
                    ordinals: DownloadedSubtitleOrdinals(published: [:], next: 3),
                    resolveURL: { path in servesNewRows ? URL(string: "https://host\(path)") : nil }
                )
            },
            registerAndSelectDescriptor: { _ in counters.recordSelect() },
            registerDescriptorWithoutSelecting: { descriptor in
                counters.recordOnly(index: descriptor.index)
            },
            replanOntoStoredSubtitle: replanOntoStoredSubtitle,
            viewerPickedSubtitle: { _ in viewerPickedMeanwhile() },
            downloadedSubtitlesFetch: fetch ?? { _ in downloaded }
        )
        return Harness(
            controller: controller,
            coordinator: coordinator,
            sink: sink,
            controls: controls,
            clock: clock,
            registerSelectCount: { counters.selectCount },
            registerOnlyCount: { counters.onlyCount },
            lastRegisterOnlyIndex: { counters.lastOnlyIndex },
            waitForRegisterSelectCount: { count in await counters.waitForSelectCount(count) },
            waitForRegisterOnlyCount: { count in await counters.waitForOnlyCount(count) }
        )
    }

    /// Reference box so the controller's `@MainActor` register closures can
    /// mutate shared counters the test reads back (a `var` captured by an
    /// `@escaping @MainActor` closure isn't shareable across the boundary).
    @MainActor
    private final class HandoffCounters {
        private struct Waiter {
            let target: Int
            let continuation: CheckedContinuation<Void, Never>
        }

        var selectCount = 0
        var onlyCount = 0
        var lastOnlyIndex: Int?
        private var selectWaiters: [Waiter] = []
        private var onlyWaiters: [Waiter] = []

        func recordSelect() {
            selectCount += 1
            resumeSatisfiedWaiters(&selectWaiters, currentCount: selectCount)
        }

        func recordOnly(index: Int) {
            onlyCount += 1
            lastOnlyIndex = index
            resumeSatisfiedWaiters(&onlyWaiters, currentCount: onlyCount)
        }

        func waitForSelectCount(_ target: Int) async {
            guard selectCount < target else { return }
            await withCheckedContinuation { continuation in
                selectWaiters.append(Waiter(target: target, continuation: continuation))
            }
        }

        func waitForOnlyCount(_ target: Int) async {
            guard onlyCount < target else { return }
            await withCheckedContinuation { continuation in
                onlyWaiters.append(Waiter(target: target, continuation: continuation))
            }
        }

        private func resumeSatisfiedWaiters(
            _ waiters: inout [Waiter],
            currentCount: Int
        ) {
            var remaining: [Waiter] = []
            for waiter in waiters {
                if currentCount >= waiter.target {
                    waiter.continuation.resume()
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
        }
    }

    private actor CallCounter {
        private var count = 0
        func next() -> Int { count += 1; return count }
    }

    /// Holds listing fetches until the test lets them through, in order.
    private actor FetchGate {
        private var held: [CheckedContinuation<Void, Never>] = []
        private var arrived = 0
        private var isOpen = false
        private var watchers: [(Int, CheckedContinuation<Void, Never>)] = []

        func wait() async {
            arrived += 1
            watchers.removeAll { target, watcher in
                guard arrived >= target else { return false }
                watcher.resume()
                return true
            }
            guard !isOpen else { return }
            await withCheckedContinuation { held.append($0) }
        }

        func waitUntilHeld(_ count: Int) async {
            guard arrived < count else { return }
            await withCheckedContinuation { watchers.append((count, $0)) }
        }

        func releaseNext() {
            if !held.isEmpty { held.removeFirst().resume() }
        }

        func openAll() {
            isOpen = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    /// A persisted downloaded subtitle whose `id` matches a job's
    /// `result_subtitle_id` so the handoff can synthesize a descriptor.
    private func persisted(id: Int) -> DownloadedSubtitle {
        DownloadedSubtitle(id: String(id), mediaFileId: 1, provider: "p", language: "es", format: "subrip", releaseName: "r")
    }

    private func runningJob(id: String, resultSubtitleId: Int? = nil) -> SubtitleJob {
        aiJob(id: id, status: .running, resultSubtitleId: resultSubtitleId)
    }
    private func completedJob(id: String, resultSubtitleId: Int) -> SubtitleJob {
        aiJob(id: id, status: .completed, resultSubtitleId: resultSubtitleId)
    }

    private func started(_ trackKey: String) -> PlaybackRealtimeSubtitleEvent {
        .started(.init(fileId: 1, jobId: nil, trackKey: trackKey, language: "es", label: "Spanish", totalCues: 10))
    }
    private func cues(_ trackKey: String) -> PlaybackRealtimeSubtitleEvent {
        .cues(.init(trackKey: trackKey, cues: [PlaybackRealtimeSubtitleCue(start: 10, end: 12, text: "hi")], done: 1, total: 10))
    }
    private func completedEvent(_ trackKey: String, subtitleId: Int) -> PlaybackRealtimeSubtitleEvent {
        .completed(.init(trackKey: trackKey, subtitleId: subtitleId, language: "es", label: "Spanish"))
    }
    private func readyEvent(fileId: Int = 1, subtitleId: Int) -> PlaybackRealtimeSubtitleEvent {
        .ready(.init(fileId: fileId, subtitleId: subtitleId, language: "es", label: "Spanish"))
    }

    // MARK: - (a) websocket-completed-then-poller

    func testWebsocketCompletesThenPollerRegistersExactlyOnce() async {
        let h = makeHarness(downloaded: [persisted(id: 555)])
        let job = runningJob(id: "42", resultSubtitleId: nil)
        h.controller.seedAcceptedJobForTesting(job)

        // Live job starts + streams a cue (coordinator → .streaming).
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        XCTAssertEqual(h.coordinator.phase, .streaming)
        XCTAssertTrue(h.controller.livePresentationActive)

        // Websocket wins: the coordinator's `completed` drives its own teardown,
        // and the sink-adapter callback (simulated here) routes the persisted id
        // through the controller's shared latched handoff.
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await h.waitForRegisterSelectCount(1)

        // Poller arrives second with the same completion.
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))

        XCTAssertEqual(h.registerSelectCount(), 1, "persisted track registered exactly once")
        XCTAssertEqual(h.coordinator.phase, .completed, "coordinator completed")
        XCTAssertEqual(h.controller.phase, .completed, "controller completed")
        XCTAssertFalse(h.controller.livePresentationActive)
    }

    /// A Silo Direct plan serves no row stored after it. The viewer's own job
    /// then finishes through a new plan, asked for once.
    func testOwnedJobReplansWhenThePlanCannotServeItsSubtitle() async {
        var replanned: [String] = []
        let h = makeHarness(downloaded: [persisted(id: 555)], servesNewRows: false) { row, ordinal in
            replanned.append("\(row.id)@\(ordinal)")
            return true
        }
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42", resultSubtitleId: nil))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        for _ in 0..<200 where replanned.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(replanned, ["555@3"])
        XCTAssertEqual(h.registerSelectCount(), 0)
        XCTAssertEqual(h.controller.phase, .completed)
    }

    /// A plan that can't be asked for ends like any other subtitle that
    /// can't be added.
    func testAReplanThatCannotStartRestoresTheEarlierSubtitle() async throws {
        let h = makeHarness(downloaded: [persisted(id: 555)], priorSelection: 7, servesNewRows: false)
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        try await Task.sleep(for: .milliseconds(50))
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.sink.restored, [7])
        XCTAssertEqual(h.sink.failureNotices.count, 1)
        XCTAssertEqual(h.controller.phase, .failed)
    }

    /// Off, or another subtitle, picked while the job ran stays on: the
    /// finished one is added without being selected, and on Silo Direct,
    /// which would need a new plan for it, it waits for the next plan.
    func testAFinishedJobLeavesTheViewersNewerPickOn() async throws {
        for servesNewRows in [true, false] {
            var replanned = false
            let h = makeHarness(
                downloaded: [persisted(id: 555)], priorSelection: 7,
                servesNewRows: servesNewRows, viewerPickedMeanwhile: { true }
            ) { _, _ in
                replanned = true
                return true
            }
            h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
            h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(replanned)
            XCTAssertEqual(h.registerSelectCount(), 0)
            XCTAssertEqual(h.registerOnlyCount(), servesNewRows ? 1 : 0)
            XCTAssertEqual(h.controller.phase, .completed)
            XCTAssertEqual(h.sink.failureNotices, [])
        }
    }

    /// The pick a finished job gave way to can still be refused.
    func testAFinishedJobTurnsOnAfterAllWhenTheViewersPickIsRefused() async throws {
        var isPicked = true
        let h = makeHarness(downloaded: [persisted(id: 555)], viewerPickedMeanwhile: { isPicked })
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.registerSelectCount(), 0)
        isPicked = false
        h.controller.viewerPickWasRefused()
        h.controller.viewerPickWasRefused()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.registerSelectCount(), 1)
    }

    // MARK: - (b) poller-completed-then-websocket

    func testPollerCompletesThenWebsocketRegistersExactlyOnce() async {
        let h = makeHarness(downloaded: [persisted(id: 777)])
        h.controller.seedAcceptedJobForTesting(runningJob(id: "9"))
        h.controller.handle(started("ai-9"))
        h.controller.handle(cues("ai-9"))
        XCTAssertEqual(h.coordinator.phase, .streaming)

        // Poller wins.
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "9", resultSubtitleId: 777))
        await h.waitForRegisterSelectCount(1)

        XCTAssertEqual(h.registerSelectCount(), 1)
        XCTAssertEqual(h.coordinator.phase, .completed, "poller authority closed the live track")
        XCTAssertEqual(h.sink.closeCount, 1, "live track closed exactly once")

        // Websocket arrives second — must NOT double-register.
        h.controller.handle(completedEvent("ai-9", subtitleId: 777))
        h.controller.completeLivePersistedHandoff(subtitleId: 777)

        XCTAssertEqual(h.registerSelectCount(), 1, "still registered exactly once after late websocket")
        XCTAssertEqual(h.coordinator.phase, .completed)
    }

    // MARK: - (c) poller-wins-after-socket-drop

    func testPollerWinsAfterSocketDropClosesCoordinator() async {
        let h = makeHarness(downloaded: [persisted(id: 321)])
        h.controller.seedAcceptedJobForTesting(runningJob(id: "5"))

        // Live presentation is up and streaming when the socket silently drops.
        h.controller.handle(started("ai-5"))
        h.controller.handle(cues("ai-5"))
        XCTAssertEqual(h.coordinator.phase, .streaming)
        XCTAssertTrue(h.controller.livePresentationActive)

        // The `completed` websocket frame is LOST (socket drop, no replay). Only
        // the poller reaches completion.
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "5", resultSubtitleId: 321))
        await h.waitForRegisterSelectCount(1)

        // The persisted track registers once AND the coordinator closes
        // the orphaned live track + reaches `.completed` (not stuck `.streaming`).
        XCTAssertEqual(h.registerSelectCount(), 1, "registered exactly once")
        XCTAssertEqual(h.coordinator.phase, .completed, "coordinator must not strand in .streaming")
        XCTAssertEqual(h.sink.closeCount, 1, "synthetic live track closed")
        XCTAssertTrue(h.sink.closedKeys.contains("ai-5"))
        XCTAssertFalse(h.controller.livePresentationActive)
    }

    // MARK: - (c2) ready-broadcast dedup against the owned WS completion

    /// The server broadcasts `subtitle_ready` for a file to ALL its sessions —
    /// INCLUDING the session that just completed the job. When the websocket
    /// `completed` path registers the persisted track it does NOT write
    /// `activeJob.resultSubtitleId` (the poller does, ~1.5s later), so the
    /// back-to-back `subtitle_ready` for the SAME id would slip past the
    /// `activeJob.resultSubtitleId` guard and trigger a redundant second
    /// downloaded-subtitles fetch + register. The controller records the owned
    /// handoff's subtitle id at registration time and short-circuits `ready` on
    /// it, so the self-handoff broadcast is a no-op.
    func testReadyMatchingJustWebsocketCompletedJobDoesNotReregister() async {
        let h = makeHarness(downloaded: [persisted(id: 555)])
        // Accepted running job with NO result id yet — exactly the state the
        // websocket `completed` path runs in (poller hasn't snapshotted it).
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42", resultSubtitleId: nil))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        XCTAssertEqual(h.coordinator.phase, .streaming)

        // Websocket completes: registers the owned persisted track exactly once
        // and records its id as the owned handoff.
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await h.waitForRegisterSelectCount(1)
        XCTAssertEqual(h.registerSelectCount(), 1, "owned WS completion registered once")

        // The server's `subtitle_ready` for that SAME id arrives right after. It
        // must be recognized as this client's own just-completed handoff and
        // skipped — NOT a second register on either path.
        h.controller.handle(readyEvent(subtitleId: 555))
        XCTAssertEqual(
            h.registerSelectCount(), 1,
            "ready for the just-WS-completed id must not trigger a second owned register"
        )
        XCTAssertEqual(
            h.registerOnlyCount(), 0,
            "ready for the just-WS-completed id must not take the register-only path either"
        )
    }

    /// A `subtitle_ready` for a DIFFERENT subtitle id (a translation finished
    /// elsewhere / on another device) is NOT the owned handoff, so it still
    /// registers — register-only (no auto-select). Guards against the dedup
    /// over-matching and swallowing legitimate broadcasts.
    func testReadyForDifferentIdStillRegisters() async {
        let h = makeHarness(downloaded: [persisted(id: 555), persisted(id: 900)])
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42", resultSubtitleId: nil))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await h.waitForRegisterSelectCount(1)
        XCTAssertEqual(h.registerSelectCount(), 1)

        // A different file-scoped subtitle becomes ready → register-only.
        h.controller.handle(readyEvent(subtitleId: 900))
        await h.waitForRegisterOnlyCount(1)
        XCTAssertEqual(h.registerSelectCount(), 1, "owned auto-select count unchanged")
        XCTAssertEqual(h.registerOnlyCount(), 1, "different ready id registered once (register-only)")
        // next ordinal (3) + unpublished rows before id 900 in the listing (1) == combined index 4.
        XCTAssertEqual(h.lastRegisterOnlyIndex(), 4)
    }

    /// The server sends `completed` and `ready` back to back. When the
    /// broadcast's listing lands after the job's own, the poller's completed
    /// snapshot must still know the job was handed off: selecting it again
    /// would undo what the viewer picked since.
    func testReadyRacingTheOwnHandoffDoesNotLetThePollerSelectAgain() async throws {
        let listing = [persisted(id: 555)]
        let fetches = FetchGate()
        let h = makeHarness(downloaded: [], fetch: { _ in
            await fetches.wait()
            return listing
        })
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await fetches.waitUntilHeld(1)
        h.controller.handle(readyEvent(subtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        await fetches.releaseNext()
        await h.waitForRegisterSelectCount(1)
        await fetches.openAll()
        try await Task.sleep(for: .milliseconds(50))

        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.registerSelectCount(), 1)
    }

    /// The live track is gone once the server reports completion, so a
    /// finished subtitle that can't be added has to say so and put the
    /// earlier one back.
    func testAFailedHandoffAfterALiveCompletionRestoresTheEarlierSubtitle() async throws {
        let h = makeHarness(downloaded: [], priorSelection: 7)
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        try await Task.sleep(for: .milliseconds(50))
        // The poller retries the same handoff, and the listing still lacks it.
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.sink.restored, [7])
        XCTAssertEqual(h.sink.failureNotices.count, 1)
    }

    /// The retry can fail while the first attempt's listing is only slow.
    func testASlowHandoffStillWinsAfterThePollersRetryFails() async throws {
        let listing = [persisted(id: 555)]
        let slow = FetchGate()
        let calls = CallCounter()
        let h = makeHarness(downloaded: [], priorSelection: 7, fetch: { _ in
            guard await calls.next() == 1 else { return [] }
            await slow.wait()
            return listing
        })
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await slow.waitUntilHeld(1)
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        await slow.openAll()
        await h.waitForRegisterSelectCount(1)
        XCTAssertEqual(h.sink.restored, [])
        XCTAssertEqual(h.sink.failureNotices, [])
    }

    /// Both listings can be out at once. After one added the track, an empty
    /// second one must not turn the finished job into a failed one.
    func testAnEmptySecondListingDoesNotFailAFinishedJob() async throws {
        let listing = [persisted(id: 555)]
        let gate = FetchGate()
        let calls = CallCounter()
        let h = makeHarness(downloaded: [], fetch: { _ in
            let isFirst = await calls.next() == 1
            await gate.wait()
            return isFirst ? listing : []
        })
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.handle(completedEvent("ai-42", subtitleId: 555))
        h.controller.completeLivePersistedHandoff(subtitleId: 555)
        await gate.waitUntilHeld(1)
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        await gate.waitUntilHeld(2)
        await gate.releaseNext()
        await h.waitForRegisterSelectCount(1)
        await gate.openAll()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.controller.phase, .completed)
        XCTAssertEqual(h.sink.failureNotices, [])
    }

    /// The job ran on file 1, and file 2 plays by the time it finishes. Its
    /// live track goes too, since nothing else will close it.
    func testAJobThatFinishesOnAnotherFileAddsNothingThere() async throws {
        let h = makeHarness(mediaFileId: 2, downloaded: [persisted(id: 555)])
        h.controller.seedAcceptedJobForTesting(runningJob(id: "42"))
        h.controller.handle(started("ai-42"))
        h.controller.handle(cues("ai-42"))
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "42", resultSubtitleId: 555))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.registerSelectCount(), 0)
        XCTAssertEqual(h.sink.closedKeys, ["ai-42"])
        XCTAssertEqual(h.sink.failureNotices, [])
    }

    // MARK: - (d) early-frame buffering (M5)

    /// `started` + `cues` race ahead of the 202 (so `activeJob` isn't set yet):
    /// they must be buffered during the in-flight submit window, then replayed
    /// in order once the accepted job lands — so the coordinator engages the
    /// live cue experience (preparing → streaming) even on a fast LAN where the
    /// websocket beats the HTTP response.
    func testEarlyFramesBeforeAcceptAreBufferedThenReplayed() async {
        let h = makeHarness(downloaded: [persisted(id: 99)])

        // Submit is in flight; the 202 hasn't returned the job id yet.
        h.controller.beginSubmitWindowForTesting()
        XCTAssertEqual(h.coordinator.phase, .preparing, "submit starts the visible preparing state")
        XCTAssertTrue(h.controller.livePresentationActive)
        XCTAssertFalse(h.controls.isPlaying, "submit pauses playback before websocket started")

        // Early frames arrive over the websocket BEFORE `activeJob` is known.
        h.controller.handle(started("ai-77"))
        h.controller.handle(cues("ai-77"))

        // They are buffered (not dropped) until the accepted job id lands.
        XCTAssertEqual(h.controller.bufferedEarlyFrameCountForTesting, 2, "early frames buffered")
        XCTAssertEqual(h.coordinator.phase, .preparing, "coordinator waits with playback paused")
        XCTAssertTrue(h.controller.livePresentationActive)

        // The 202 lands: the buffered frames replay through the coordinator.
        h.controller.seedAcceptedJobForTesting(runningJob(id: "77"))

        XCTAssertEqual(h.controller.bufferedEarlyFrameCountForTesting, 0, "buffer drained after replay")
        XCTAssertEqual(h.coordinator.phase, .streaming, "replayed started+cues drove preparing→streaming")
        XCTAssertEqual(h.controls.isPlaying, true, "resumed on the replayed first cue batch")
        XCTAssertTrue(h.controller.livePresentationActive)
    }

    /// Buffered frames whose `track_key` doesn't match the landed job are
    /// discarded (a stale racing job), and the matching ones still replay.
    func testEarlyFramesForOtherTrackKeyDiscardedOnAccept() async {
        let h = makeHarness(downloaded: [persisted(id: 1)])
        h.controller.beginSubmitWindowForTesting()
        XCTAssertEqual(h.coordinator.phase, .preparing)
        XCTAssertTrue(h.controller.livePresentationActive)

        // A frame for a different (stale) job key, plus the real one.
        h.controller.handle(started("ai-OTHER"))
        h.controller.handle(started("ai-3"))
        XCTAssertEqual(h.controller.bufferedEarlyFrameCountForTesting, 2)

        h.controller.seedAcceptedJobForTesting(runningJob(id: "3"))

        // Only `ai-3` replayed → coordinator installed exactly that track.
        XCTAssertEqual(h.controller.bufferedEarlyFrameCountForTesting, 0)
        XCTAssertEqual(h.coordinator.phase, .preparing, "matching started replayed (no cues yet)")
    }

    func testCancelDuringSubmitWindowResumesSubmitPause() {
        let h = makeHarness(downloaded: [persisted(id: 1)])
        h.controller.beginSubmitWindowForTesting()
        XCTAssertFalse(h.controls.isPlaying)

        h.controller.cancelActiveJob()

        XCTAssertTrue(h.controls.isPlaying, "cancel resumes playback when submit paused it")
        XCTAssertEqual(h.coordinator.phase, .idle)
        XCTAssertFalse(h.controller.livePresentationActive)
        XCTAssertEqual(h.controller.phase, .idle)
    }

    /// Dismissing a failure returns the controller to idle, so the menu
    /// offers languages again instead of reopening on the old error.
    func testAcknowledgedFailureReturnsToIdle() {
        let h = makeHarness(downloaded: [])
        let track = PlayerTrack(trackId: 9, kind: .sub, title: nil, lang: "en", codec: "subrip",
                                audioChannelCount: nil, bitrate: nil, isDefault: false, isForced: false,
                                isHearingImpaired: false, isExternal: false, isSelected: false,
                                ffIndex: 3, srcId: nil)
        h.controller.translateExisting(track: track, to: "de")
        XCTAssertEqual(h.controller.phase, .failed)

        h.controller.acknowledgeFailure()

        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertNil(h.controller.errorMessage)
        XCTAssertFalse(h.controller.isBusy)
    }

    // MARK: - (e) no `started` within the safety window

    /// A job with no `started` frame (poll-only, or queued on the server) must
    /// not hold the submit pause past the safety window, and the poller must
    /// still hand the finished track off afterwards.
    func testSubmitPauseReleasesAfterSafetyWindowAndPollerStillHandsOff() async {
        let h = makeHarness(downloaded: [persisted(id: 555)])
        h.controller.beginSubmitWindowForTesting()
        XCTAssertFalse(h.controls.isPlaying, "submit pauses playback")

        h.clock.fire()

        XCTAssertTrue(h.controls.isPlaying, "safety window resumes the submit pause")
        XCTAssertEqual(h.coordinator.phase, .preparing, "the job is still pending")
        XCTAssertTrue(h.controller.livePresentationActive)
        XCTAssertEqual(h.controller.phase, .submitting)

        h.controller.seedAcceptedJobForTesting(runningJob(id: "12"))
        h.controller.deliverPollerTerminalForTesting(completedJob(id: "12", resultSubtitleId: 555))
        await h.waitForRegisterSelectCount(1)

        XCTAssertEqual(h.registerSelectCount(), 1, "poller hands the persisted track off once")
        XCTAssertEqual(h.coordinator.phase, .completed)
        XCTAssertFalse(h.controller.livePresentationActive)
        XCTAssertEqual(h.controller.phase, .completed)
        XCTAssertEqual(h.sink.closeCount, 0, "no live track was ever installed")
    }
}

// MARK: - Local job builder (no network)

/// Build a `SubtitleJob` the way the v2 projection does: opaque string IDs.
private func aiJob(id: String, status: AIJobStatus, resultSubtitleId: Int?) -> SubtitleJob {
    SubtitleJob(id: id, mediaFileId: 1, kind: .translate, sourceIndex: 0, sourceLanguage: nil,
                targetLanguage: nil, engine: nil, model: nil, status: status,
                progress: status == .completed ? 1 : 0, progressMessage: nil,
                resultSubtitleId: resultSubtitleId.map(String.init), errorMessage: nil,
                createdAt: nil, updatedAt: nil)
}

