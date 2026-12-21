#if os(iOS) || os(tvOS)
import Foundation
import Observation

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

    private(set) var snapshot: SiloRemoteSnapshot?
    private(set) var pending: SiloRemoteOperation?
    private(set) var invite: SiloRemoteCommand?
    private(set) var joining: SiloRemoteCommand?
    private(set) var failure: LocalizedStringResource?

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
    @ObservationIgnored private var yielded: String?
    @ObservationIgnored private var applyingTransport = false
    @ObservationIgnored private var queuedTransport: [(request: SiloRemoteOperation, group: String)] = []
    @ObservationIgnored private var presentation: UUID?
    @ObservationIgnored private var mountedStart: SiloRemoteStart?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var inviteTimeout: Task<Void, Never>?
    @ObservationIgnored private var preparePresentation: () -> Void = {}
    #if os(iOS)
    @ObservationIgnored var sceneIsActive = false
    @ObservationIgnored private var covers = Set<UUID>()
    @ObservationIgnored private let coversChanged = SiloControlChangeSignal()

    func cover(_ id: UUID, isVisible: Bool) {
        if isVisible { covers.insert(id) } else { covers.remove(id) }
        coversChanged.notify()
    }

    /// The root full-screen player cannot mount behind the Remote and Play on
    /// sheets. Wait on their actual dismissal, including a nested TV picker.
    private func waitForCovers() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !covers.isEmpty, !Task.isCancelled, .now < deadline {
            await coversChanged.nextChange(before: deadline)
        }
        return covers.isEmpty && !Task.isCancelled
    }
    #endif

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
        pending = nil
        queuedTransport.removeAll()
        joining = nil
        presentation = nil
        withheldFailure = nil
        accepted = nil
        yielded = nil
        failure = nil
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

    private func drainTransport() {
        guard let next = queuedTransport.first else { return }
        guard let api, let device = transportSource, device.id == next.request.sourceId,
              device.sessionId == next.request.sessionId, device.groupId == next.group else {
            queuedTransport.removeAll()
            return
        }
        guard pending == nil else { return }
        submit(queuedTransport.removeFirst().request, via: api)
    }

    func attach(_ model: PlayerViewModel, start: SiloRemoteStart?) {
        if player !== model {
            player?.setRemoteGroupActive(false)
            queuedTransport.removeAll()
        }
        player = model
        playerOwner = client.tokenStore.ownerSnapshot
        mountedStart = start
        model.setRemoteGroupActive(transportSource?.groupId != nil)
        model.notifyRemoteSeek = { [weak self] in self?.poll?.cancel() }
        model.pendingGroupPlayIntent = { [weak self, weak model] in
            guard let self, let model, self.player === model, !self.applyingTransport,
                  let device = self.transportSource, let group = device.groupId else { return nil }
            let queued = self.queuedTransport.last { $0.group == group && $0.request.action != "seek" }
            guard let request = queued?.request ?? self.pending,
                  request.sourceId == device.id, request.sessionId == device.sessionId,
                  request.action == "play" || request.action == "pause" else { return nil }
            return request.action == "play"
        }
        model.sendGroupTransport = { [weak self, weak model] action, position in
            guard let self, let model, self.player === model, !self.applyingTransport,
                  let device = self.transportSource, let group = device.groupId else { return false }
            // Keep the last absolute seek and the last play/pause in input order.
            self.queuedTransport.removeAll { ($0.request.action == "seek") == (action == "seek") }
            let request = SiloRemoteOperation(action: action, sourceId: device.id, sessionId: device.sessionId,
                                              position: position)
            if self.pending == nil { self.failure = nil }
            self.queuedTransport.append((request, group))
            self.drainTransport()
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
        model.notifyRemoteSeek = nil
        model.sendGroupTransport = nil
        if let joining { failLaunch(joining, closing: model) }
        poll?.cancel()
    }

    func playerChanged(_ model: PlayerViewModel) {
        guard player === model else { return }
        model.setRemoteGroupActive(transportSource?.groupId != nil)
        drainTransport()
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
        guard let api, pending == nil, targets?.isEmpty != true else { return }
        let request = SiloRemoteOperation(action: action, sourceId: device?.id, sessionId: device?.sessionId,
                                          targetIds: targets, position: position, name: name, groupId: groupId)
        failure = nil
        submit(request, via: api)
    }

    private func submit(_ request: SiloRemoteOperation, via api: SiloRemoteAPI) {
        pending = request
        let epoch = generation
        Task {
            do {
                let sent = Date()
                let result = try await api.send("operations", request)
                guard epoch == generation else { return }
                accept(result, sent: sent)
                poll?.cancel()
            } catch {
                guard epoch == generation, pending?.id == request.id else { return }
                pending = nil
                queuedTransport.removeAll()
                failure = .remoteDevicesFailed
                poll?.cancel()
            }
        }
    }

    private func accept(_ result: SiloRemoteSnapshot, sent: Date?) {
        if let snapshot {
            guard result.revision > snapshot.revision ||
                (result.revision == snapshot.revision && result.serverMs >= snapshot.serverMs) else { return }
            if snapshot.selfId != result.selfId {
                pending = nil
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
        if let operation = result.operations.first(where: { $0.id == pending?.id }),
           operation.status == "completed" || operation.status == "failed" {
            if operation.status == "failed" {
                failure = operation.reason?.contains("limit") == true ? .remoteDevicesLimit : .remoteDevicesFailed
            }
            pending = nil
        }
        drainTransport()
        updateFollower(result)
        if let invite, !result.commands.contains(where: { $0.id == invite.id }) { self.invite = nil }
        if let joining, !result.commands.contains(where: { $0.id == joining.id }) { cancelLaunch(joining) }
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

    private func updateFollower(_ result: SiloRemoteSnapshot) {
        correction?.cancel()
        player?.setRemoteGroupActive(transportSource?.groupId != nil)
        guard let device = result.local, let group = device.groupId, device.leader != true,
              let leader = result.devices.first(where: { $0.leader == true && $0.groupId == group }),
              leader.fileId == device.fileId, leader.contentId == device.contentId,
              result.commands.isEmpty, pending == nil else {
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
            #if os(iOS)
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
                  command.action == "start" ? accepted == command.operationId : yielded == command.operationId
            else { return failed }
            accepted = nil
            yielded = nil
            joining = command
            preparePresentation()
            #if os(iOS)
            guard await waitForCovers() else {
                if joining?.id == command.id { joining = nil }
                return failed
            }
            #endif
            guard await client.tokenStore.isCurrentProfileSelection(selection), !Task.isCancelled,
                  joining?.id == command.id else { return nil }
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
            if command.action == "yield" { yielded = command.operationId }
            return .init(commandId: command.id, result: "ended", position: position, sessionId: session)
        }
        applyingTransport = true
        defer { applyingTransport = false }
        do {
            switch command.action {
            case "play": try player.applySiloControlCommand(.init(name: .play))
            case "pause": try player.applySiloControlCommand(.init(name: .pause))
            case "seek":
                guard let position = command.position, position.isFinite, position >= 0 else { return failed }
                try player.applySiloControlCommand(.init(name: .seek, seconds: position))
            default: return failed
            }
            return .init(commandId: command.id, result: "applied", position: player.progressReportPosition, sessionId: session)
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
        handlers[command.id] = Task {
            let released = await model?.waitForRemoteRelease() ?? true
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
