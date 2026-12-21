#if os(iOS) || os(tvOS)
import Foundation
import Observation
import UIKit

struct SiloRemoteFailure: Equatable, Identifiable {
    let id = UUID()
    let message: String
}

enum SiloRemoteStatus: Equatable {
    case moving, joining
    case failed(SiloRemoteFailure)
}

@Observable @MainActor
final class SiloRemoteDevices {
    static let shared = SiloRemoteDevices()
    private let client: APIv2Client
    @ObservationIgnored private var clock = WatchPartyClock()
    @ObservationIgnored private var anchor = ContinuousClock.now
    @ObservationIgnored private var correction: Task<Void, Never>?

    init(client: APIv2Client = SiloAPI.shared.apiV2Client) {
        self.client = client
    }

    /// A play, pause or seek for `group`, or for one screen on its own.
    struct Transport {
        let request: SiloRemoteOperation
        let group: String?
        let asked = ContinuousClock.now
    }

    private(set) var snapshot: SiloRemoteSnapshot?
    /// The change to which screens play that this device started.
    private(set) var pending: SiloRemoteOperation?
    private(set) var transport: Transport?
    private(set) var invite: SiloRemoteCommand?
    private(set) var joining: SiloRemoteCommand?
    private(set) var failure: SiloRemoteFailure?
    private var queuedTransport: [Transport] = []
    /// `pending` has run long enough to need feedback.
    private var showsProgress = false
    /// This screen closed its player to follow the group to another episode.
    private var following: String?
    private var panels = Set<UUID>()

    @ObservationIgnored private weak var router: AppRouter?
    @ObservationIgnored private weak var player: PlayerViewModel?
    @ObservationIgnored private var playerOwner: CredentialOwnerSnapshot?
    @ObservationIgnored private weak var audio: AudioPlaybackStore?
    @ObservationIgnored private var api: SiloRemoteAPI?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var poll: Task<SiloRemoteSnapshot, Error>?
    @ObservationIgnored private var handlers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var receipts: [SiloRemoteResponse] = []
    @ObservationIgnored private var withheldFailure: String?
    @ObservationIgnored private var accepted: String?
    /// The operation that may restore this screen because it yielded to it.
    /// Pressing Next again replaces an unfinished restore with another under
    /// the same operation, so this lasts until its commands are gone.
    @ObservationIgnored var yielded: (operation: String, restoring: Bool)?
    /// The last unfinished player on its way out, holding its stream.
    @ObservationIgnored private var releasing: Task<Bool, Never>?
    @ObservationIgnored private var applyingTransport = false
    /// The operation of the last group seek this screen ran.
    @ObservationIgnored private var performedSeek: String?
    @ObservationIgnored private var presentation: UUID?
    @ObservationIgnored private var mountedStart: SiloRemoteStart?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var inviteTimeout: Task<Void, Never>?
    @ObservationIgnored private var progressDelay: Task<Void, Never>?
    @ObservationIgnored private var failureExpiry: Task<Void, Never>?
    @ObservationIgnored private var followingExpiry: Task<Void, Never>?
    @ObservationIgnored private var preparePresentation: () -> Void = {}
    @ObservationIgnored var screen = SiloRemoteScreen()
    #if os(iOS)
    @ObservationIgnored var sceneIsActive = false
    @ObservationIgnored weak var control: SiloControlClient?
    /// The TV this phone's Remote controlled when it started `pending`.
    @ObservationIgnored private var controlledSource: String?
    #endif

    /// What the Play on panel shows.
    var status: SiloRemoteStatus? {
        if let failure { return .failed(failure) }
        if following != nil { return .joining }
        guard showsProgress else { return nil }
        switch pending?.action {
        case "move": return .moving
        case "add": return .joining
        default: return nil
        }
    }

    /// What every other screen shows. The panel has its own, and a player
    /// keeps its picture and controls clear.
    var rootStatus: SiloRemoteStatus? {
        panels.isEmpty && !hasPlayer ? status : nil
    }

    /// A player is open here or about to be.
    var hasPlayer: Bool { joining != nil || router?.presentedPlayer != nil }

    func panel(_ id: UUID, isVisible: Bool) {
        if isVisible {
            // The viewer opened it for something new.
            if panels.isEmpty { dismissFailure() }
            panels.insert(id)
        } else {
            panels.remove(id)
        }
    }

    func dismissFailure() {
        failureExpiry?.cancel()
        failure = nil
    }

    private func report(_ message: String) {
        if panels.isEmpty, router?.presentedPlayer != nil, let player {
            player.showRemoteFailure(message)
            return
        }
        let failure = SiloRemoteFailure(message: message)
        self.failure = failure
        failureExpiry?.cancel()
        failureExpiry = Task {
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 12 : 6))
            if !Task.isCancelled, self.failure?.id == failure.id { self.failure = nil }
        }
    }

    /// The player cannot mount while something covers the view that presents
    /// it. This screen has agreed to play and the source has stopped, so a
    /// page that is open, or opened since the player closed, gives way.
    private func waitForScreen() async -> Bool {
        let started = ContinuousClock.now
        while screen.isCovered(router, true), !Task.isCancelled {
            let waited = started.duration(to: .now)
            guard waited < .seconds(3) else { return false }
            // Remote's own sheets and a closing player leave by themselves.
            if waited > .milliseconds(700) { screen.uncover(router) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !Task.isCancelled
    }

    func run(router: AppRouter, audio: AudioPlaybackStore, prepare: @escaping () -> Void) async {
        end()
        guard await client.http.waitForRequestDispatchOpen(),
              let owner = await client.tokenStore.captureOrdinaryRequestAuth(),
              let selection = await client.tokenStore.profileSelectionGeneration(matchingIdentityOf: owner),
              !Task.isCancelled else { return }
        let epoch = generation
        self.router = router
        self.audio = audio
        preparePresentation = prepare
        defer { if epoch == generation { end() } }
        var retry = 1
        let service = SiloRemoteAPI(owner: owner, selection: selection, client: client)
        while !Task.isCancelled, epoch == generation {
            do {
                if api == nil {
                    let capabilities = try await client.playbackCapabilities(auth: owner)
                    guard epoch == generation, !Task.isCancelled, capabilities.allowed,
                          ["remote_devices_v1", "playback_move_v1", "playback_group_v1"].allSatisfy(capabilities.features.contains)
                    else { return }
                    api = service
                }
                let ownsPlayer = playerOwner?.matches(owner) == true
                var request = ownsPlayer ? player?.remotePlaybackSample ?? SiloRemoteSync() : SiloRemoteSync()
                request.revision = snapshot?.revision ?? 0
                request.waitMs = snapshot == nil ? 0 : 10_000
                let started = ContinuousClock.now
                let sent = Date()
                let task = Task { [request] in try await service.send("sync", request) }
                poll = task
                let result = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: { task.cancel() }
                guard epoch == generation, !Task.isCancelled else { return }
                poll = nil
                accept(result, sent: request.waitMs == 0 ? sent : nil)
                retry = 1
                if result.revision == request.revision, started.duration(to: .now) < .milliseconds(250) {
                    try await Task.sleep(for: .milliseconds(result.commands.isEmpty ? 250 : 900))
                }
            } catch {
                guard !Task.isCancelled, epoch == generation else { return }
                if poll?.isCancelled == true {
                    poll = nil
                    continue
                }
                guard await client.tokenStore.isCurrentProfileSelection(selection) else { return }
                try? await Task.sleep(for: .seconds(retry))
                retry = min(retry * 2, 15)
            }
        }
    }

    private func end() {
        generation = UUID()
        if let presentation, router?.presentedPlayer?.id == presentation {
            let mounted = mountedStart?.attemptId == joining?.playbackAttemptId ? player : nil
            joining = nil
            mounted?.stopAndClose()
            router?.presentedPlayer = nil
        }
        poll?.cancel()
        poll = nil
        timeout?.cancel()
        inviteTimeout?.cancel()
        correction?.cancel()
        player?.setRemoteGroupActive(false)
        clock = WatchPartyClock()
        for task in handlers.values { task.cancel() }
        handlers.removeAll()
        receipts.removeAll()
        invite = nil
        endPending()
        transport = nil
        queuedTransport.removeAll()
        joining = nil
        presentation = nil
        withheldFailure = nil
        accepted = nil
        yielded = nil
        awaitNext(nil)
        dismissFailure()
        snapshot = nil
        api = nil
        preparePresentation = {}
    }

    private var transportSource: SiloRemoteDevice? {
        guard let api, playerOwner?.matches(api.owner) == true, playerOwner == client.tokenStore.ownerSnapshot,
              let device = snapshot?.local, let session = device.sessionId,
              session == player?.currentRemoteSessionId else { return nil }
        return device
    }

    /// The newest play/pause, or the newest seek, that `device` has been
    /// asked for and its group has not finished.
    private func requested(seek: Bool, from device: SiloRemoteDevice) -> Transport? {
        ([transport].compactMap(\.self) + queuedTransport).last {
            ($0.request.action == "seek") == seek && $0.request.sourceId == device.id &&
                $0.request.sessionId == device.sessionId && ($0.group == nil || $0.group == device.groupId)
        }
    }

    private func isCurrent(_ item: Transport) -> Bool {
        guard let device = snapshot?.devices.first(where: { $0.id == item.request.sourceId }),
              device.sessionId == item.request.sessionId, item.group == nil || device.groupId == item.group
        else { return false }
        return device.id != snapshot?.selfId || transportSource != nil
    }

    /// The server runs one at a time and lets controls through while an add
    /// or move waits for its screens to answer.
    private func drainTransport() {
        queuedTransport.removeAll { !isCurrent($0) }
        guard let api, transport == nil, !queuedTransport.isEmpty,
              pending == nil || pending?.action == "add" || pending?.action == "move" else { return }
        let next = queuedTransport.removeFirst()
        transport = next
        submit(next.request, via: api)
    }

    private func enqueue(_ request: SiloRemoteOperation, group: String?) {
        // Keep the last absolute seek and the last play/pause in input order.
        queuedTransport.removeAll {
            $0.request.sourceId == request.sourceId && ($0.request.action == "seek") == (request.action == "seek")
        }
        queuedTransport.append(Transport(request: request, group: group))
        drainTransport()
    }

    /// Lets go of a seek the player shows but the group will not run.
    private func settleHeldSeek() {
        if let player, player.pendingGroupSeek?() == nil { player.releaseWatchPartyHeldSeek() }
    }

    /// Between episodes the player's new session is not in the roster yet.
    /// The server keeps such a screen in the group, so its speed stays put.
    private func syncGroup() {
        if let device = transportSource {
            player?.setRemoteGroupActive(device.groupId != nil)
        } else if snapshot?.local?.groupId == nil {
            player?.setRemoteGroupActive(false)
        }
    }

    func attach(_ model: PlayerViewModel, start: SiloRemoteStart?) {
        if player !== model {
            player?.setRemoteGroupActive(false)
            queuedTransport.removeAll()
        }
        player = model
        playerOwner = client.tokenStore.ownerSnapshot
        mountedStart = start
        syncGroup()
        model.notifyRemoteSeek = { [weak self] in self?.poll?.cancel() }
        model.pendingGroupPlayIntent = { [weak self, weak model] in
            guard let self, let model, self.player === model, !self.applyingTransport,
                  let device = self.transportSource, device.groupId != nil else { return nil }
            return self.requested(seek: false, from: device).map { $0.request.action == "play" }
        }
        model.pendingGroupSeek = { [weak self, weak model] in
            guard let self, let model, self.player === model, let device = self.transportSource,
                  device.groupId != nil, let seek = self.requested(seek: true, from: device),
                  seek.request.id != self.performedSeek else { return nil }
            return seek.request.position
        }
        model.sendGroupTransport = { [weak self, weak model] action, position in
            guard let self, let model, self.player === model, !self.applyingTransport,
                  let device = self.transportSource, let group = device.groupId else { return false }
            self.enqueue(SiloRemoteOperation(action: action, sourceId: device.id, sessionId: device.sessionId,
                                             position: position), group: group)
            return true
        }
        poll?.cancel()
    }

    func detach(_ model: PlayerViewModel) {
        guard player === model else { return }
        queuedTransport.removeAll()
        player = nil
        playerOwner = nil
        mountedStart = nil
        model.setRemoteGroupActive(false)
        model.pendingGroupPlayIntent = nil
        model.pendingGroupSeek = nil
        model.notifyRemoteSeek = nil
        model.sendGroupTransport = nil
        if let joining { failLaunch(joining, closing: model) }
        poll?.cancel()
    }

    func playerChanged(_ model: PlayerViewModel) {
        guard player === model else { return }
        syncGroup()
        drainTransport()
        settleHeldSeek()
        poll?.cancel()
        guard let joining, mountedStart?.attemptId == joining.playbackAttemptId else { return }
        if model.error != nil {
            cancelLaunch(joining)
        } else if model.remoteSessionReady, model.currentRemoteContentId == joining.contentId {
            finishLaunch(joining, session: model.currentRemoteSessionId)
        }
    }

    func perform(_ action: String, from device: SiloRemoteDevice? = nil, targets: [String]? = nil,
                 position: Double? = nil, name: String? = nil, groupId: String? = nil) {
        guard let api, targets?.isEmpty != true else { return }
        let request = SiloRemoteOperation(action: action, sourceId: device?.id, sessionId: device?.sessionId,
                                          targetIds: targets, position: position, name: name, groupId: groupId)
        if ["play", "pause", "seek"].contains(action) {
            enqueue(request, group: device?.groupId)
            return
        }
        // Stopping also cancels a move or add that is waiting.
        guard pending == nil || (action == "stop_all" && pending?.action != "stop_all") else { return }
        dismissFailure()
        endPending()
        pending = request
        #if os(iOS)
        if action == "move", let session = device?.sessionId { controlledSource = control?.engage(playing: session) }
        #endif
        progressDelay = Task {
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled, pending?.id == request.id { showsProgress = true }
        }
        submit(request, via: api)
    }

    private func endPending() {
        progressDelay?.cancel()
        showsProgress = false
        pending = nil
        #if os(iOS)
        controlledSource = nil
        #endif
    }

    private func submit(_ request: SiloRemoteOperation, via api: SiloRemoteAPI) {
        let epoch = generation
        Task {
            do {
                let sent = Date()
                let result = try await api.send("operations", request)
                guard epoch == generation else { return }
                accept(result, sent: sent)
                poll?.cancel()
            } catch {
                guard epoch == generation else { return }
                if transport?.request.id == request.id {
                    transport = nil
                    queuedTransport.removeAll()
                    settleHeldSeek()
                    // A move that is past its offer has no use for it.
                    if pending == nil { reportTransportFailure() }
                } else if pending?.id == request.id {
                    endPending()
                    report(AppLanguage.string(.remoteDevicesFailed))
                } else {
                    return
                }
                poll?.cancel()
            }
        }
    }

    /// Only where the control is still on screen.
    private func reportTransportFailure() {
        guard !panels.isEmpty || router?.presentedPlayer != nil else { return }
        report(AppLanguage.string(.remoteDevicesFailed))
    }

    private func finish(_ operation: SiloRemoteSnapshot.Operation, in result: SiloRemoteSnapshot) {
        let failed = operation.status == "failed"
        guard failed || operation.status == "completed" else { return }
        if operation.id == transport?.request.id {
            transport = nil
            if failed, operation.reason != "cancelled" { reportTransportFailure() }
        } else if let request = pending, operation.id == request.id {
            #if os(iOS)
            if !failed, let controlledSource, let target = result.devices.first(where: { $0.id == request.targetIds?.first }),
               target.sessionId != nil, let control {
                Task { await control.follow(target, from: controlledSource) }
            }
            #endif
            endPending()
            if let skipped = operation.skipped, !skipped.isEmpty {
                let names = skipped.formatted(.list(type: .and).locale(AppLanguage.formattingLocale))
                report(AppLanguage.string(.remoteDevicesSkipped(names)))
            } else if failed, operation.reason != "cancelled" {
                report(AppLanguage.string(operation.reason?.contains("limit") == true ? .remoteDevicesLimit : .remoteDevicesFailed))
            }
        }
    }

    /// Shows that this screen is on its way to the group's next episode,
    /// from its player closing until the new one opens.
    private func awaitNext(_ operation: String?) {
        followingExpiry?.cancel()
        following = operation
        guard operation != nil else { return }
        followingExpiry = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { following = nil }
        }
    }

    private func accept(_ result: SiloRemoteSnapshot, sent: Date?) {
        if let snapshot {
            guard result.revision > snapshot.revision ||
                (result.revision == snapshot.revision && result.serverMs >= snapshot.serverMs) else { return }
            if snapshot.selfId != result.selfId {
                endPending()
                transport = nil
                queuedTransport.removeAll()
                invite = nil
                accepted = nil
                yielded = nil
                receipts.removeAll()
            }
        }
        let received = Date()
        let server = Date(timeIntervalSince1970: Double(result.serverMs) / 1_000)
        if let sent, received.timeIntervalSince(sent) <= 1 {
            clock.record(clientSent: sent, serverReceived: server, serverSent: server, clientReceived: received)
        }
        // sync can be a long poll. Estimate only the return leg, never half
        // of the time the server spent waiting for something to change.
        let transit = clock.samples.isEmpty ? 0 : min(1, max(0, received.timeIntervalSince(server) + clock.offset))
        anchor = .now - .seconds(transit)
        snapshot = result
        for operation in result.operations { finish(operation, in: result) }
        drainTransport()
        settleHeldSeek()
        updateFollower(result)
        if let invite, !result.commands.contains(where: { $0.id == invite.id }) { self.invite = nil }
        if let joining, !result.commands.contains(where: { $0.id == joining.id }) { cancelLaunch(joining) }
        if let granted = yielded, granted.restoring,
           !result.commands.contains(where: { $0.operationId == granted.operation }) { yielded = nil }
        for command in result.commands where handlers[command.id] == nil &&
            invite?.id != command.id && joining?.id != command.id && withheldFailure != command.id {
            if let receipt = receipts.first(where: { $0.commandId == command.id }) {
                deliver(receipt)
            } else {
                handle(command, serverMs: result.serverMs)
            }
        }
    }

    func position(_ device: SiloRemoteDevice) -> Double {
        let elapsed = anchor.duration(to: .now).components
        return device.projected(after: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }

    /// What the controls for `device` show: what was last asked for, before
    /// its screens confirm it.
    func isPaused(_ device: SiloRemoteDevice) -> Bool {
        requested(seek: false, from: device).map { $0.request.action == "pause" } ?? (device.paused == true)
    }

    func requestedPosition(_ device: SiloRemoteDevice) -> Double {
        guard let seek = requested(seek: true, from: device), let target = seek.request.position else {
            return position(device)
        }
        return isPaused(device) ? target : target + seek.asked.duration(to: .now) / .seconds(1)
    }

    private func updateFollower(_ result: SiloRemoteSnapshot) {
        correction?.cancel()
        syncGroup()
        guard let device = result.local, let group = device.groupId, device.leader != true,
              let leader = result.devices.first(where: { $0.leader == true && $0.groupId == group }),
              leader.fileId == device.fileId, leader.contentId == device.contentId,
              result.commands.isEmpty, transport == nil else {
            player?.followRemoteGroup(position: nil)
            return
        }
        correction = Task {
            while !Task.isCancelled, let player, playerOwner == client.tokenStore.ownerSnapshot,
                  device.sessionId == player.currentRemoteSessionId, player.remoteSessionReady {
                guard anchor.duration(to: .now) < .seconds(15) else {
                    player.followRemoteGroup(position: nil)
                    return
                }
                if player.isPlaying == (leader.paused != true) {
                    player.followRemoteGroup(position: position(leader), paused: leader.paused == true)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var idle: Bool { canReceive && joining == nil }

    private var canReceive: Bool {
        #if os(iOS)
        // Picture in Picture may keep sync running after the scene can show invitations.
        guard sceneIsActive else { return false }
        #endif
        return router?.authState == .authenticated && router?.presentedPlayer == nil && player == nil &&
            audio?.player.hasActiveSession != true && !WatchPartySession.shared.isEngaged &&
            client.tokenStore.temporaryOwnerSnapshot == nil
    }

    func answer(_ command: SiloRemoteCommand, accept: Bool) {
        guard invite?.id == command.id else { return }
        invite = nil
        inviteTimeout?.cancel()
        let ready = accept && idle
        if ready { accepted = command.operationId }
        deliver(.init(commandId: command.id, result: ready ? "ready" : "declined"))
    }

    private func handle(_ command: SiloRemoteCommand, serverMs: Int64) {
        guard let api else { return }
        let epoch = generation
        let received = anchor
        let budget = command.expiresAtMs.map { (Double($0) - Double(serverMs)) / 1_000 } ?? 90
        let deadline = received + .seconds(max(0, min(90, budget)))
        handlers[command.id] = Task {
            let waitMs = (command.executeAtMs ?? serverMs) - serverMs
            if waitMs > 0 {
                try? await Task.sleep(until: received.advanced(by: .milliseconds(min(waitMs, 30_000))), clock: .continuous)
            }
            guard !Task.isCancelled, epoch == generation,
                  await client.tokenStore.isCurrentProfileSelection(api.selection), epoch == generation else { return }
            guard snapshot?.commands.contains(where: { $0.id == command.id }) == true else {
                handlers[command.id] = nil
                return
            }
            guard ContinuousClock.now < deadline else {
                handlers[command.id] = nil
                return
            }
            let response = await apply(command, selection: api.selection, deadline: deadline)
            guard epoch == generation else { return }
            handlers[command.id] = nil
            if let response { deliver(response) }
        }
    }

    private func apply(_ command: SiloRemoteCommand, selection: UUID,
                       deadline: ContinuousClock.Instant) async -> SiloRemoteResponse? {
        let failed = SiloRemoteResponse(commandId: command.id, result: "failed")
        switch command.action {
        case "offer":
            guard idle, invite == nil else { return .init(commandId: command.id, result: "declined") }
            #if os(tvOS)
            // Accepting would stop the source for a player that cannot open
            // over this page.
            guard !screen.isCovered(router, false) else { return .init(commandId: command.id, result: "declined") }
            #else
            if pending?.id != command.operationId || pending?.targetIds?.contains(snapshot?.selfId ?? "") != true {
                invite = command
                inviteTimeout = Task {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    if !Task.isCancelled, invite?.id == command.id { invite = nil }
                }
                return nil
            }
            #endif
            accepted = command.operationId
            return .init(commandId: command.id, result: "ready")
        case "start", "restore":
            guard idle, let start = command.launch(selection: selection),
                  command.action == "start" ? accepted == command.operationId : yielded?.operation == command.operationId
            else { return failed }
            accepted = nil
            yielded?.restoring = true
            // Leave the server time to restore the source before it gives up.
            let deadline = deadline - .seconds(5)
            joining = command
            awaitNext(nil)
            preparePresentation()
            guard await waitForScreen() else {
                if joining?.id == command.id { joining = nil }
                return failed
            }
            guard await client.tokenStore.isCurrentProfileSelection(selection), !Task.isCancelled,
                  joining?.id == command.id else { return nil }
            _ = await releasing?.value
            guard joining?.id == command.id else { return nil }
            guard canReceive, ContinuousClock.now < deadline,
                  let id = router?.presentRemoteStart(command, start: start) else {
                joining = nil
                return failed
            }
            presentation = id
            timeout = Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, joining?.id == command.id else { return }
                cancelLaunch(command)
            }
            return nil
        default: break
        }
        // This screen went on to the next episode by itself. Its new session
        // withdraws the command once the server hears of it.
        if command.action == "yield", command.operationAction == "next", let player,
           player.currentRemoteSessionId != command.sessionId { return nil }
        guard let player, playerOwner == client.tokenStore.ownerSnapshot,
              player.remoteSessionReady, let session = command.sessionId,
              session == player.currentRemoteSessionId else { return failed }
        if command.action == "yield" || command.action == "stop" {
            let position = player.progressReportPosition
            let outgoing = router?.presentedPlayer?.id
            player.stopAndClose()
            guard await player.remoteStopConfirmed(sessionId: session),
                  !Task.isCancelled, api?.selection == selection else { return failed }
            if let outgoing, router?.presentedPlayer?.id == outgoing { router?.presentedPlayer = nil }
            if command.action == "yield" {
                yielded = (command.operationId, false)
                if command.operationAction == "next" { awaitNext(command.operationId) }
            }
            return .init(commandId: command.id, result: "ended", position: position, sessionId: session)
        }
        applyingTransport = true
        defer { applyingTransport = false }
        var reached = player.progressReportPosition
        do {
            switch command.action {
            case "play": try player.applySiloControlCommand(.init(name: .play))
            case "pause": try player.applySiloControlCommand(.init(name: .pause))
            case "seek":
                guard let position = command.position, position.isFinite, position >= 0 else { return failed }
                performedSeek = command.operationId
                try player.applySiloControlCommand(.init(name: .seek, seconds: position))
                // The engine is still on its way there, and the timeline may
                // already show a newer request.
                reached = player.duration > 0 ? min(position, player.duration) : position
            default: return failed
            }
            return .init(commandId: command.id, result: "applied", position: reached, sessionId: session)
        } catch { return failed }
    }

    private func cancelLaunch(_ command: SiloRemoteCommand) {
        let target = mountedStart?.attemptId == command.playbackAttemptId ? player : nil
        let id = presentation
        failLaunch(command, closing: target)
        if let id, router?.presentedPlayer?.id == id {
            target?.stopAndClose()
            router?.presentedPlayer = nil
        }
    }

    private func finishLaunch(_ command: SiloRemoteCommand, session: String?) {
        guard let session else { return }
        timeout?.cancel()
        joining = nil
        presentation = nil
        deliver(.init(commandId: command.id, result: "started",
                      position: player?.progressReportPosition, sessionId: session))
    }

    /// Explicit failure allows restoration at the source. Finish the failed
    /// output's normal stop before the source can spend its stream slot.
    private func failLaunch(_ command: SiloRemoteCommand, closing model: PlayerViewModel?) {
        timeout?.cancel()
        joining = nil
        presentation = nil
        let epoch = generation
        let release = Task { await model?.waitForRemoteRelease() ?? true }
        releasing = release
        handlers[command.id] = Task {
            let released = await release.value
            guard !Task.isCancelled, generation == epoch else { return }
            handlers[command.id] = nil
            guard snapshot?.commands.contains(where: { $0.id == command.id }) == true else { return }
            // A repeated command must not authorize restoration after an
            // uncertain stop. The server expires an unanswered start.
            guard released else {
                withheldFailure = command.id
                return
            }
            deliver(.init(commandId: command.id, result: "failed"))
        }
    }

    private func deliver(_ response: SiloRemoteResponse) {
        guard let api else { return }
        if !receipts.contains(where: { $0.commandId == response.commandId }) {
            receipts.append(response)
            if receipts.count > 64 { receipts.removeFirst() }
        }
        let epoch = generation
        handlers[response.commandId] = Task {
            let sent = Date()
            let result = try? await api.send("responses", response)
            guard epoch == generation else { return }
            if let result { accept(result, sent: sent) }
            handlers[response.commandId] = nil
            poll?.cancel()
        }
    }
}
#endif
