//
//  LiveSubtitleCoordinator.swift
//  Silo (iOS + tvOS)
//
//  The live AI-subtitle state machine. Layers a real-time, playhead-first cue
//  experience over the websocket on top of the polling authority:
//
//    beginPreparing
//              → on submit: snapshot the selection; pause if playing; show
//                "Preparing…"; arm the 30s safety timer. If no `started`
//                arrives in that window (poll-only job, or one still queued on
//                the server), resume if we paused and retract the notice while
//                the job keeps running; the poller handoff, a failure, a
//                cancel, or a late `started` still settles it.
//    started   → snapshot the current subtitle selection; pause if playing
//                (remember `wasPlaying`); install + select a synthetic Aether-
//                clocked overlay track; show "Preparing…"; arm a 30s safety-resume
//                timer (so a job that never streams a cue can't strand the
//                viewer paused).
//    cues      → feed each cue to the live track; on the FIRST batch, cancel
//                the safety timer, hide the overlay, and resume playback
//                (playhead-first) if we paused.
//    completed → hand the persisted subtitle off (via the controller
//                handoff, which the poller may have already performed — the
//                two share ONE terminal action and must not double-register);
//                swap selection from the live track to the persisted one;
//                close the live track.
//    failed    → also fired on the 30s cue timeout or a socket-lost-with-no-poll-
//                completion: close the live track, restore the prior
//                selection, resume if we paused, surface a soft notice.
//
//  Design contract:
//    - The coordinator tracks `wasPlaying` and ends its own pause exactly
//      once. The viewer can still press Play or Pause during a live job; the
//      production `LivePlaybackControls` lets that outrank the resume.
//    - It is driver-agnostic: the same transitions run whether the driver is
//      the websocket (premium) or the poller (authority/fallback). The owning
//      controller forwards both.
//    - A monotonically-bumped generation + the active `track_key` guard against
//      stale callbacks: events/cues/timeouts for a torn-down or superseded job
//      are ignored, so a late websocket frame can't reanimate a finished job.
//    - `@MainActor @Observable` so its `phase` binds to UI directly and all
//      mutations stay on main; the sink/controls hop to the player's queues.
//
//  Everything the coordinator touches the player through is behind the
//  ``LivePlaybackControls`` and ``LiveSubtitleSink`` seams, and the safety
//  timer is an injected factory, so the whole machine is unit-tested headless
//  — no media engine, websocket, or player (see `LiveSubtitleCoordinatorTests`).
//

import Foundation
import OSLog

// MARK: - Seams

/// Playback transport the coordinator drives. `play` ends the pause the
/// coordinator made, unless the viewer has pressed Play or Pause since.
@MainActor
protocol LivePlaybackControls: AnyObject {
    func pause()
    func play()
    var isPlaying: Bool { get }
}

/// The live-track surface the coordinator manipulates: a synthetic overlay
/// track, its selection, the persisted-track handoff, and the "Preparing…"
/// notice. Implemented as an adapter over the live-track primitives, the
/// completion handoff, the VM's selection plumbing, and the notice surface.
@MainActor
protocol LiveSubtitleSink: AnyObject {
    /// Open a synthetic styled live track (and add its picker row) for the
    /// given `trackKey`. The ordinal that backs the track id is derived from
    /// the key by the adapter.
    func installLiveTrack(trackKey: String, label: String?, language: String?)
    /// Feed one streamed cue in absolute Silo source seconds. The adapter owns
    /// normalization and `LiveSubtitleTrack` dedupe.
    func feedCue(_ cue: PlaybackRealtimeSubtitleCue)
    /// Select the live track installed for `trackKey`.
    func selectLive(trackKey: String)
    /// Close the synthetic live track for `trackKey` and remove its picker row,
    /// immediately. Used on the failure / timeout / teardown / supersede paths,
    /// where no persisted track is arriving to take over the caption.
    func closeLiveTrack(trackKey: String)
    /// Close the synthetic live track for `trackKey`, but DEFER the row removal
    /// until AFTER the handed-off persisted track is selected. Used on the
    /// success path so there is never a frame with no subtitle selected
    /// between dropping the live row and the persisted track landing. If the
    /// persisted selection never lands (handoff failed), the row is closed
    /// after a short wait and `priorSelection` is restored.
    func closeLiveTrackAfterPersistedSelected(trackKey: String, restoring priorSelection: Int64?)
    /// Restore whatever subtitle selection was active before the live job
    /// began (the snapshot the coordinator captured and passed back here).
    func restorePriorSelection(_ selection: Int64?)
    /// Hand the persisted subtitle off and swap the live selection to it.
    /// Idempotent / shared with the poller — the adapter de-dupes so the
    /// websocket and the poller don't double-register the track.
    func registerPersisted(subtitleId: Int)
    /// Show the "Preparing… subtitles" notice while the first cues arrive.
    func showPreparingNotice()
    /// Retract the "Preparing… subtitles" notice once playback has resumed
    /// (first cues) or the job finished, so it doesn't linger past its purpose.
    func hidePreparingNotice()
    /// Surface a soft failure notice (job failed / timed out / gave up).
    func showFailureNotice(_ message: String)
}

extension LiveSubtitleSink {
    /// Default no-op: surfaces that don't show a preparing notice (e.g. test
    /// fakes) need no change when the notice is retracted.
    func hidePreparingNotice() {}
}

/// A cancellable handle for the safety-resume timer.
protocol LiveSubtitleCancellable: AnyObject {
    func cancel()
}

/// Schedules the safety-resume action. Injected so tests drive it
/// deterministically instead of waiting 30 wall-clock seconds. Production
/// uses ``RealLiveSubtitleClock`` (a `Task.sleep`).
@MainActor
protocol LiveSubtitleClock {
    /// Run `action` after `seconds`, unless the returned handle is cancelled
    /// first. The action runs on the main actor.
    func scheduleSafetyResume(
        after seconds: TimeInterval,
        _ action: @escaping @MainActor () -> Void
    ) -> LiveSubtitleCancellable
}

/// Production clock: a cancellable `Task.sleep` on the main actor.
@MainActor
final class RealLiveSubtitleClock: LiveSubtitleClock {
    /// `nonisolated` so it can be the default-argument value for the
    /// coordinator's (main-actor) initializer — default arguments evaluate in a
    /// nonisolated context, so a `@MainActor` init couldn't be called there.
    /// The body stores nothing, so it is main-safe.
    nonisolated init() {}

    func scheduleSafetyResume(
        after seconds: TimeInterval,
        _ action: @escaping @MainActor () -> Void
    ) -> LiveSubtitleCancellable {
        let handle = TaskCancellable()
        handle.task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            action()
        }
        return handle
    }

    private final class TaskCancellable: LiveSubtitleCancellable {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel(); task = nil }
    }
}

// MARK: - Coordinator

/// The live AI-subtitle state machine. See the file header for the transition
/// contract.
@MainActor
@Observable
final class LiveSubtitleCoordinator {

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "LiveSubtitle"
    )

    /// Safety net so the viewer is never stranded on a paused frame. If no
    /// `started` arrives within this window after submit, resume playback and
    /// keep waiting for the job. If a started job streams no cue within this
    /// window, resume playback and fail out.
    static let safetyResumeSeconds: TimeInterval = 30

    /// Where the live machine is. The owning controller maps this onto the
    /// "Preparing…" overlay; tests assert on it.
    enum Phase: Equatable {
        /// No live job.
        case idle
        /// Submit/start received: paused, overlay up, waiting for either the
        /// live `started` frame or poller completion. The submit pause lasts
        /// at most `safetyResumeSeconds`; if `started` hasn't landed by then,
        /// playback resumes and the job stays here until the poller settles
        /// it. Once `started` lands, the synthetic track is installed/selected
        /// and the cue safety timer arms.
        case preparing
        /// First cues arrived: resumed, cues rendering live.
        case streaming
        /// `completed`: handed off to the persisted track.
        case completed
        /// `failed` / timed out / gave up: prior selection restored.
        case failed
    }

    private(set) var phase: Phase = .idle

    // MARK: Injected collaborators

    private let controls: LivePlaybackControls
    private let sink: LiveSubtitleSink
    private let clock: LiveSubtitleClock

    /// Main-actor isolated. The selection snapshot hook is injected as an
    /// immutable `let` rather than a settable property, so the seam is fixed
    /// at construction.
    init(
        controls: LivePlaybackControls,
        sink: LiveSubtitleSink,
        clock: LiveSubtitleClock = RealLiveSubtitleClock(),
        selectionSnapshot: (@MainActor () -> Int64?)? = nil
    ) {
        self.controls = controls
        self.sink = sink
        self.clock = clock
        self.selectionSnapshotProvider = selectionSnapshot
    }

    // MARK: Per-job state

    /// The live job's `track_key`. Every callback is matched against this; a
    /// mismatch means the event belongs to a stale / superseded job and is
    /// dropped.
    private var activeTrackKey: String?

    /// Snapshot of the subtitle selection before the live job began, restored
    /// on failure.
    private var priorSelection: Int64?

    /// A job the websocket reported complete whose persisted track hasn't
    /// landed yet, with the selection to go back to if it never does.
    private struct PendingHandoff {
        let priorSelection: Int64?
    }
    private var pendingHandoff: PendingHandoff?

    /// Whether we paused for this job (so we resume exactly once, and only if
    /// we were the ones who paused).
    private var wasPlaying = false

    /// Set once the first cue batch has been processed for the active job, so
    /// later batches don't re-resume / re-cancel the timer.
    private var didResume = false

    /// The armed safety-resume timer, cancelled on first cues / completion /
    /// teardown.
    private var safetyTimer: LiveSubtitleCancellable?

    /// Bumped on every job start and on `teardown()`. Async/scheduled work
    /// captures it and discards itself when it no longer matches — so a stale
    /// timer or late frame can't act on a finished job.
    private var generation = 0

    /// Hook the adapter injects at construction so the coordinator can read the
    /// live `selectedSubtitleId` at `started` time (the snapshot it restores on
    /// failure). A `let` (constructor injection), not a settable property:
    /// infrastructure, not observable UI state.
    @ObservationIgnored
    private let selectionSnapshotProvider: (@MainActor () -> Int64?)?

    /// Called after the safety timeout fails the live presentation out. The
    /// owning controller sets this so it can settle its own state when the
    /// websocket was the only driver left. A settable hook because the
    /// controller is built after the coordinator.
    @ObservationIgnored
    var onSafetyTimeout: (@MainActor () -> Void)?

    // MARK: - Driver entry point

    /// Whether a live job is currently in flight (preparing or streaming).
    var isActive: Bool { phase == .preparing || phase == .streaming }

    /// Whether the websocket has attached a live track (`started` arrived) to
    /// the in-flight job. A poll-only job is active without one.
    var hasLiveTrack: Bool { isActive && activeTrackKey != nil }

    /// Start the user-visible AI subtitle wait as soon as the user submits the
    /// job, before the websocket's `started` event exists. This keeps the
    /// pause/progress UX tied to the user's action instead of backend timing.
    ///
    /// Arms the safety timer so the pause is bounded. If `started` lands in
    /// time, it replaces this timer with the cue timer. If not, the timer
    /// resumes playback and retracts the notice but keeps the job active.
    func beginPreparing() {
        guard !isActive else { return }
        generation &+= 1
        pendingHandoff = nil
        activeTrackKey = nil
        didResume = false
        priorSelection = currentSelectionSnapshot()
        wasPlaying = controls.isPlaying
        if wasPlaying {
            controls.pause()
        }
        sink.showPreparingNotice()
        phase = .preparing
        armSafetyTimer()
    }

    /// Feed one decoded subtitle event into the machine. The owning controller
    /// forwards both websocket events and poller-derived events here; the
    /// machine itself is driver-agnostic.
    func handle(_ event: PlaybackRealtimeSubtitleEvent) {
        switch event {
        case .started(let started):
            onStarted(started)
        case .cues(let cues):
            onCues(cues)
        case .completed(let completed):
            onCompleted(completed)
        case .failed(let failed):
            onFailed(failed)
        case .ready:
            // `ready` is file-scoped and handled by the controller (append the
            // track so it's selectable), not by the per-job machine.
            break
        }
    }

    // MARK: - Transitions

    private func onStarted(_ started: PlaybackRealtimeSubtitleEvent.Started) {
        let hasPendingPreparation = phase == .preparing && activeTrackKey == nil

        // A second `started` for a DIFFERENT job supersedes the current one —
        // tear the old live track down first so we never leave two installed.
        // Tear down with `resume: false` — the new job is about to
        // re-pause anyway, so resuming here would cause a resume-then-repause
        // flicker. The new job's own `wasPlaying` snapshot (captured just below,
        // after this teardown restores the prior selection) decides the final
        // play/pause state.
        if let active = activeTrackKey, active != started.trackKey {
            Self.logger.info("[AI-LIVE] superseding active job \(active, privacy: .public) with \(started.trackKey, privacy: .public)")
            teardownActiveTrack(restoreSelection: true, resume: false)
        } else if activeTrackKey == started.trackKey {
            // Duplicate `started` (e.g. websocket replay) — ignore.
            return
        }

        activeTrackKey = started.trackKey
        // Snapshot the selection BEFORE we install/select the live track. A
        // queued job can start long after the submit, so what the viewer picked
        // in between is what comes back.
        priorSelection = currentSelectionSnapshot()
        if !hasPendingPreparation {
            generation &+= 1
            didResume = false
            wasPlaying = controls.isPlaying
            if wasPlaying {
                controls.pause()
            }
            sink.showPreparingNotice()
        }

        sink.installLiveTrack(
            trackKey: started.trackKey,
            label: started.label,
            language: started.language
        )
        sink.selectLive(trackKey: started.trackKey)
        phase = .preparing

        Self.logger.info(
            "[AI-LIVE] started trackKey=\(started.trackKey, privacy: .public) wasPlaying=\(self.wasPlaying, privacy: .public) totalCues=\(started.totalCues ?? -1, privacy: .public)"
        )

        armSafetyTimer()
    }

    private func onCues(_ batch: PlaybackRealtimeSubtitleEvent.Cues) {
        guard isOwnedAndActive(batch.trackKey) else { return }

        for cue in batch.cues {
            sink.feedCue(cue)
        }

        // First non-empty batch is the resume trigger (playhead-first): cancel
        // the safety timer and resume if we paused. An empty first batch
        // (`done` heartbeat with no cues) does NOT resume — we keep waiting for
        // real cues, still bounded by the safety timer.
        if !didResume, !batch.cues.isEmpty {
            didResume = true
            cancelSafetyTimer()
            phase = .streaming
            if wasPlaying {
                controls.play()
            }
            // Playback has resumed with the first cue on screen — retract the
            // "playback resumes in a moment" notice so it doesn't outlive the
            // pause it described.
            sink.hidePreparingNotice()
            Self.logger.info(
                "[AI-LIVE] first cues trackKey=\(batch.trackKey, privacy: .public) count=\(batch.cues.count, privacy: .public) resumed=\(self.wasPlaying, privacy: .public)"
            )
        }
    }

    private func onCompleted(_ completed: PlaybackRealtimeSubtitleEvent.Completed) {
        guard isOwnedAndActive(completed.trackKey) else { return }

        cancelSafetyTimer()

        // If completion arrives before any cue (short clip / instant job),
        // make sure we don't leave the viewer paused.
        if !didResume, wasPlaying {
            controls.play()
        }
        didResume = true
        sink.hidePreparingNotice()

        // Hand off to the persisted track. The adapter de-dupes with the
        // poller so the track is registered once; selection swaps live→persisted
        // there. If the websocket completion lacks the id, keep the active job
        // recoverable so the poller authority can perform the handoff.
        guard let subtitleId = completed.subtitleId else {
            Self.logger.warning("[AI-LIVE] completed trackKey=\(completed.trackKey, privacy: .public) carried no subtitle_id; relying on poller handoff")
            phase = .streaming
            return
        }
        pendingHandoff = PendingHandoff(priorSelection: priorSelection)
        sink.registerPersisted(subtitleId: subtitleId)

        // Seamless swap: the persisted track is being registered + selected
        // asynchronously (the registration hops the main queue). Defer closing
        // the synthetic live row until that selection lands so there is no
        // no-subtitle flicker; the live track keeps rendering its last cues in
        // the meantime.
        sink.closeLiveTrackAfterPersistedSelected(trackKey: completed.trackKey, restoring: priorSelection)
        phase = .completed
        clearJob()
        Self.logger.info("[AI-LIVE] completed trackKey=\(completed.trackKey, privacy: .public) subtitleId=\(completed.subtitleId ?? -1, privacy: .public)")
    }

    private func onFailed(_ failed: PlaybackRealtimeSubtitleEvent.Failed) {
        guard isOwnedAndActive(failed.trackKey) else { return }
        failOut(message: failed.message ?? AppLanguage.string(.playerAiTranslateFailed))
    }

    // MARK: - Failure / timeout (shared terminal path)

    private func armSafetyTimer() {
        let gen = generation
        safetyTimer?.cancel()
        safetyTimer = clock.scheduleSafetyResume(after: Self.safetyResumeSeconds) { [weak self] in
            guard let self, gen == self.generation else { return }
            guard self.phase == .preparing else { return }
            self.safetyTimer = nil
            if self.activeTrackKey == nil {
                self.releaseSubmitPause()
                return
            }
            Self.logger.warning("[AI-LIVE] safety timeout — no cues within \(Self.safetyResumeSeconds, privacy: .public)s, resuming")
            self.failOut(message: AppLanguage.string(.playerLiveSubtitlesStartFailed))
            self.onSafetyTimeout?()
        }
    }

    /// No `started` frame arrived within the safety window: the job is poll-only
    /// (no `session_id`) or still queued on the server. Resume if we paused and
    /// retract the notice, but keep the job owned so the poller handoff, a
    /// failure, a cancel, or a late `started` still settle it. Clearing
    /// `wasPlaying` means no later path resumes again or pauses a second time.
    private func releaseSubmitPause() {
        Self.logger.warning("[AI-LIVE] no live start within \(Self.safetyResumeSeconds, privacy: .public)s; resuming while the job finishes")
        if !didResume, wasPlaying {
            controls.play()
        }
        wasPlaying = false
        sink.hidePreparingNotice()
    }

    /// Terminal failure path shared by the `failed` event, the cue safety
    /// timeout, and a socket-lost-with-no-poll-completion give-up: close the live
    /// track, restore the prior selection, resume if we paused, soft notice.
    private func failOut(message: String) {
        guard isActive || activeTrackKey != nil else { return }
        teardownActiveTrack(restoreSelection: true, resume: true)
        phase = .failed
        sink.showFailureNotice(message)
    }

    /// User-cancel path: restore the prior selection and resume if this
    /// coordinator paused playback, without surfacing a failure notice.
    func cancelActivePresentation() {
        guard isActive || activeTrackKey != nil else { return }
        teardownActiveTrack(restoreSelection: true, resume: true)
        sink.hidePreparingNotice()
        phase = .idle
    }

    /// Called by the controller when the live driver gives up (socket lost and
    /// the poller never reached completion). Same terminal path as `failed`.
    func liveDriverDidGiveUp(message: String = AppLanguage.string(.playerLiveSubtitlesInterrupted)) {
        guard isActive else { return }
        failOut(message: message)
    }

    /// The persisted track of a job the websocket completed is registered and
    /// selected.
    func persistedHandoffDidLand() {
        pendingHandoff = nil
    }

    /// The persisted track of a job the websocket completed can't be added.
    /// The live machine is already done with that job, so this is the only
    /// place left to restore the earlier selection and say so.
    func persistedHandoffDidFail(message: String) {
        guard let handoff = pendingHandoff else { return }
        pendingHandoff = nil
        phase = .failed
        sink.restorePriorSelection(handoff.priorSelection)
        sink.showFailureNotice(message)
    }

    /// Called by the controller when the poller has already completed the
    /// handoff for the active job (poller-as-authority won the race). Swap off
    /// the live track and close it WITHOUT re-registering — the persisted track
    /// is already in the list.
    func persistedHandoffAlreadyDone(trackKey: String?) {
        // If the completion is for the active job (or the controller couldn't
        // resolve a key but a job is active), finish cleanly.
        guard isActive else { return }
        if let trackKey, let active = activeTrackKey, trackKey != active { return }
        cancelSafetyTimer()
        if !didResume, wasPlaying {
            controls.play()
        }
        didResume = true
        sink.hidePreparingNotice()
        if let active = activeTrackKey {
            // Seamless swap: the poller authority has already registered +
            // selected the persisted track (or is doing so on the main queue);
            // defer the live-row close until that selection lands so there is no
            // no-subtitle flicker.
            sink.closeLiveTrackAfterPersistedSelected(trackKey: active, restoring: priorSelection)
        }
        phase = .completed
        clearJob()
        Self.logger.info("[AI-LIVE] poller authority completed handoff; deferred live-track close to persisted selection")
    }

    // MARK: - Teardown

    /// Full teardown (controller reset / session end). Cancels the timer,
    /// restores selection if a job is live, and bumps the generation so any
    /// outstanding scheduled work no-ops.
    func teardown() {
        generation &+= 1
        pendingHandoff = nil
        if isActive || activeTrackKey != nil {
            teardownActiveTrack(restoreSelection: true, resume: false)
            sink.hidePreparingNotice()
        }
        cancelSafetyTimer()
        phase = .idle
    }

    private func teardownActiveTrack(restoreSelection: Bool, resume: Bool) {
        cancelSafetyTimer()
        let key = activeTrackKey
        if resume, !didResume, wasPlaying {
            controls.play()
        }
        if let key {
            sink.closeLiveTrack(trackKey: key)
        }
        if restoreSelection {
            sink.restorePriorSelection(priorSelection)
        }
        clearJob()
    }

    private func clearJob() {
        activeTrackKey = nil
        priorSelection = nil
        wasPlaying = false
        didResume = false
        generation &+= 1
    }

    // MARK: - Guards / helpers

    /// True when `trackKey` belongs to the active live job and that job is
    /// still preparing/streaming. Stale or unknown keys are rejected.
    private func isOwnedAndActive(_ trackKey: String) -> Bool {
        guard let active = activeTrackKey, active == trackKey else { return false }
        return phase == .preparing || phase == .streaming
    }

    private func cancelSafetyTimer() {
        safetyTimer?.cancel()
        safetyTimer = nil
    }

    private func currentSelectionSnapshot() -> Int64? {
        // The sink protocol is action-only; the adapter exposes the VM's live
        // `selectedSubtitleId` through `selectionSnapshotProvider` so the
        // coordinator can snapshot it at `started` time and hand it back on
        // `restorePriorSelection`. Modelled as a closure (rather than a
        // returning sink method) so the fake in tests scripts it trivially.
        selectionSnapshotProvider?()
    }
}
