import Foundation
import Observation

@MainActor @Observable
final class WatchPartySession {
    static let shared = WatchPartySession()

    enum Connection: Equatable { case idle, connecting, connected, reconnecting, ended, failed }
    private(set) var connection: Connection = .idle
    private(set) var capabilities: WatchPartyCapabilities?
    private(set) var supportsPlayback = false
    @ObservationIgnored private var supportsFallback = false
    private(set) var state = WatchPartyRoomState()
    private(set) var votes = WatchPartyVotes()
    private(set) var errorMessage: String?
    private(set) var isBusy = false {
        // `refreshSuggestions` waits for this, and one that came meanwhile has
        // no vote of this profile yet.
        didSet { if !isBusy, votes.lacksPersonalVotes { refreshSuggestions() } }
    }
    private(set) var recentRoom: WatchPartyRecentRoom?
    private(set) var wasReplaced = false
    private(set) var selectedItem: WatchPartySelectedItem?
    /// Caller-supplied details for a host pick. The lobby shows it while the
    /// selection request and catalog read run, so it lays out once.
    private(set) var selectionPreview: WatchPartySelectedItem?
    /// The room's selected title is hidden from this profile (library or
    /// rating restriction). The member cannot ready up or play it.
    private(set) var selectedItemUnavailable = false
    private(set) var picker: WatchPartyPicker?
    private(set) var isLoadingPicker = false
    private(set) var playbackContext: WatchPartyPlaybackContext?
    private(set) var activity: WatchPartyActivity?
    private let countdownState = WatchPartyCountdown()
    var countdown: WatchPartyUpNext? { countdownState.transition }
    private var pendingTitleChange: WatchPartyTitleChange?
    var wantsTitlePicker: Bool { pendingTitleChange?.state == .ready }
    @ObservationIgnored private var pendingControls: [String: WatchPartyControlReceipt] = [:]
    @ObservationIgnored private var seenActivity: [String] = []
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var startNotice = WatchPartyStartNotice()
    @ObservationIgnored private var failureNotice = WatchPartyPlaybackFailureNotice()
    var hasUpgrades: Bool { capabilities?.partyUpgrades == true }
    func secondsRemaining(_ advance: WatchPartyUpNext, at date: Date) -> Int {
        advance.secondsRemaining(serverNow: date.addingTimeInterval(serverOffset))
    }
    var room: WatchPartyRoom? { state.room }
    var isEngaged: Bool { room != nil && !state.terminal }
    var voteWinner: WatchPartySuggestion? { WatchPartyLobbyPolicy.voteWinner(votes.rows) }
    /// Independent of `isBusy` so the lobby's button layout does not change
    /// while an unrelated request runs; `mutate` still refuses a second call.
    var canStartPlayback: Bool {
        guard room?.selfCanManageRoom == true, room?.phase == .lobby, room?.preparationPending != true else { return false }
        if room?.selectionMode == .vote { return voteWinner != nil }
        return capabilities?.stagedSelection == true && !(room?.selectedContentId?.isEmpty ?? true)
    }
    /// The server can host a synchronized party for this profile: the room
    /// socket protocol, connection replacement, and coordinated fixed-file
    /// playback. Every Watch Party entry point and `enter` share this gate.
    var supportsSynchronizedParty: Bool {
        capabilities?.supportsSocket == true && capabilities?.connectionReplaced == true && supportsPlayback
    }
    var inviteURL: URL? {
        guard isEngaged, let path = room?.invitePath, let auth else { return nil }
        return WatchPartyLobbyPolicy.inviteURL(path: path, serverURL: auth.account.serverURL)
    }

    @ObservationIgnored private let api: APIv2Client
    @ObservationIgnored private let tokenStore: TokenStore
    @ObservationIgnored private let recentStore: WatchPartyRecentStore
    @ObservationIgnored private var recentPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var lastPersistedRecent: WatchPartyRecentRoom?
    @ObservationIgnored private var lastRecentPersistence: Date = .distantPast
    @ObservationIgnored private var auth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private var recentAuth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private var supportCheck: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private var roomToken = ""
    @ObservationIgnored private var engagement = UUID()
    @ObservationIgnored private var connectionID = UUID()
    @ObservationIgnored private var socket: WatchPartySocket?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var reportTask: Task<Void, Never>?
    @ObservationIgnored private var commandTask: Task<Void, Never>?
    @ObservationIgnored private var suggestionsTask: Task<Void, Never>?
    @ObservationIgnored private var suggestionsTaskID = UUID()
    @ObservationIgnored private var selectedItemTask: Task<Void, Never>?
    /// Positive local playback belongs to the current selected content/library.
    @ObservationIgnored private var locallyStartedPosition: Double?
    @ObservationIgnored private var pickerRequestID = UUID()
    @ObservationIgnored private var pendingPickerRead: WatchPartyPickerRead?
    @ObservationIgnored private weak var adapter: WatchPartyPlaybackAdapter?
    @ObservationIgnored private var commands = WatchPartyCommandState()
    @ObservationIgnored private var applyingCommand: String?
    @ObservationIgnored private var attachmentConfirmed = false
    @ObservationIgnored private var issuedAttachSession: String?
    @ObservationIgnored private var lastAttach: Date = .distantPast
    @ObservationIgnored private var lastReport: Date = .distantPast
    @ObservationIgnored private var lastPing: Date = .distantPast
    /// Clock samples taken on the current socket; until there are a few,
    /// pings run fast to fill the clock.
    @ObservationIgnored private var connectionSamples = 0
    /// The playhead at the drift loop's last tick, to tell a held clock from
    /// a playing one.
    @ObservationIgnored private var lastLoopSample: (at: Date, sourceTime: Double)?
    @ObservationIgnored private var lastReady: Date = .distantPast
    /// The playback session whose media has been playable at least once. Its
    /// position is real from then on, including while it rebuffers.
    @ObservationIgnored private var playableSession: String?
    @ObservationIgnored private var stall = WatchPartyStallTimer()
    @ObservationIgnored private var clock = WatchPartyClock()
    private var serverOffset: TimeInterval { clock.offset }
    /// Local receipt time of the current room snapshot. Its anchor position is
    /// already projected to the server's build time, so only this age remains.
    @ObservationIgnored private var roomReceivedAt: Date = .distantPast
    @ObservationIgnored private var lastCommandCompleted: Date = .distantPast
    @ObservationIgnored private var mutationSequence: UInt64 = 0

    init(api: APIv2Client = SiloAPI.shared.apiV2Client, tokenStore: TokenStore = .shared,
         recentStore: WatchPartyRecentStore = WatchPartyRecentStore()) {
        self.api = api
        self.tokenStore = tokenStore
        self.recentStore = recentStore
    }

    /// Startup and the profile menu can coincide. Share a probe for this
    /// identity and leave a failed probe eligible for the next menu open.
    func refreshSupportIfNeeded(for expected: CapturedOrdinaryRequestAuth? = nil) async {
        guard !Task.isCancelled, let captured = await tokenStore.captureOrdinaryRequestAuth(),
              captured.profileId != nil, expected?.sameCredentialIdentity(as: captured) != false,
              supportCheck?.sameCredentialIdentity(as: captured) != true,
              !supportsSynchronizedParty || auth?.sameCredentialIdentity(as: captured) != true else { return }
        supportCheck = captured
        defer {
            if supportCheck?.sameCredentialIdentity(as: captured) == true { supportCheck = nil }
        }
        await refreshCapabilities()
    }

    func refreshCapabilities() async {
        let owner = engagement
        guard let captured = await tokenStore.captureOrdinaryRequestAuth(), captured.profileId != nil,
              owner == engagement else { return }
        if let recentAuth, !recentAuth.sameCredentialIdentity(as: captured) { forgetRecentRoomInMemory() }
        if isEngaged, let auth, !auth.sameCredentialIdentity(as: captured) { leave(forgetRecent: true); return }
        await restoreRecentRoom(auth: captured, owner: owner)
        _ = await loadCapabilities(auth: captured, owner: owner)
    }

    private func loadCapabilities(auth captured: CapturedOrdinaryRequestAuth, owner: UUID) async -> Bool {
        do {
            async let rooms = api.watchPartyCapabilities(auth: captured)
            async let playback = api.playbackCapabilities(auth: captured)
            let (roomCaps, playbackCaps) = try await (rooms, playback)
            guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: captured) != nil,
                  owner == engagement, !Task.isCancelled else { return false }
            capabilities = roomCaps
            supportsPlayback = playbackCaps.state == "available" && playbackCaps.allowed
                && playbackCaps.features.contains("watch_party_coordinator_v1") && playbackCaps.features.contains("fixed_media_file_v1")
            supportsFallback = playbackCaps.features.contains("watch_party_source_fallback_v1")
            auth = captured
            if self === Self.shared, captured.credentialOwner != .temporary {
                SessionConfiguration.shared.record { $0.watchParty = self.supportsSynchronizedParty }
            }
            errorMessage = nil
            return true
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: captured) != nil,
                  owner == engagement else { return false }
            if auth?.sameCredentialIdentity(as: captured) != true {
                capabilities = nil
                supportsPlayback = false
                supportsFallback = false
            }
            errorMessage = AppLanguage.string(.watchPartyErrorSupportCheck(error.localizedDescription))
            return false
        }
    }

    @discardableResult
    func create(selection: WatchPartySelection? = nil, mode: WatchPartySelectionMode = .hostPick,
                preview: WatchPartySelectedItem? = nil) async -> Bool {
        // `enter` refuses, with its own message, when a party is already open.
        let ownsPreview = !isEngaged && !isBusy && selection != nil && mode == .hostPick
        if ownsPreview { selectionPreview = preview }
        let entered = await enter(keepsSelectionPreview: ownsPreview) {
            try await self.api.createWatchPartyRoom(selectionMode: mode, auth: $0)
        }
        guard entered else {
            if ownsPreview { selectionPreview = nil }
            return false
        }
        if let selection, mode == .hostPick { return await select(selection) }
        return true
    }

    @discardableResult
    func join(code: String) async -> Bool {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { errorMessage = AppLanguage.string(.watchPartyErrorCodeRequired); return false }
        return await enter { try await self.api.joinWatchPartyRoom(code: code, auth: $0) }
    }

    @discardableResult
    func join(invitation: String) async -> Bool {
        let value = invitation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains("://") else { return await join(code: value) }
        guard let url = URL(string: value), let parsed = WatchPartyInvitation(url: url) else {
            errorMessage = AppLanguage.string(.watchPartyErrorInvalidInvitation)
            return false
        }
        return await join(joinToken: parsed.joinToken, serverURL: parsed.serverURL)
    }

    @discardableResult
    private func join(joinToken: String, serverURL: String) async -> Bool {
        await enter(invitationServer: serverURL) { try await self.api.joinWatchPartyRoom(joinToken: joinToken, auth: $0) }
    }

    @discardableResult
    func rejoinRecent() async -> Bool {
        guard let recentRoom, let recentAuth,
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: recentAuth) != nil else {
            forgetRecentRoomInMemory()
            errorMessage = AppLanguage.string(.watchPartyErrorRecentElsewhere)
            return false
        }
        return await enter(expectedRoomID: recentRoom.roomId, expectedAuth: recentAuth) {
            try await self.api.joinWatchPartyRoom(code: recentRoom.code, auth: $0)
        }
    }

    private func enter(invitationServer: String? = nil, expectedRoomID: String? = nil,
                       expectedAuth: CapturedOrdinaryRequestAuth? = nil, keepsSelectionPreview: Bool = false,
                       _ operation: (CapturedOrdinaryRequestAuth) async throws -> WatchPartyRoomResponse) async -> Bool {
        guard !isBusy else { return false }
        guard !isEngaged else {
            errorMessage = AppLanguage.string(.watchPartyErrorAlreadyInParty)
            return false
        }
        let owner = engagement
        isBusy = true
        // Only the create that set it may carry a preview into the new room.
        if !keepsSelectionPreview { selectionPreview = nil }
        errorMessage = nil
        defer { if owner == engagement { isBusy = false } }
        guard let captured = await tokenStore.captureOrdinaryRequestAuth(), captured.profileId != nil,
              owner == engagement else {
            if owner == engagement { errorMessage = AppLanguage.string(.watchPartyErrorNoProfile) }
            return false
        }
        if let expectedAuth, !expectedAuth.sameCredentialIdentity(as: captured) {
            forgetRecentRoomInMemory()
            errorMessage = AppLanguage.string(.watchPartyErrorRecentElsewhere)
            return false
        }
        if let invitationServer, !WatchPartyLobbyPolicy.sameServer(invitationServer, captured.account.serverURL) {
            errorMessage = AppLanguage.string(.watchPartyErrorOtherServer)
            return false
        }
        if let recentAuth, !recentAuth.sameCredentialIdentity(as: captured) { forgetRecentRoomInMemory() }
        guard await loadCapabilities(auth: captured, owner: owner), owner == engagement else { return false }
        guard supportsSynchronizedParty else {
            errorMessage = AppLanguage.string(.watchPartyErrorUnavailable)
            return false
        }
        do {
            let response = try await operation(captured)
            guard await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: captured) != nil,
                  owner == engagement, !Task.isCancelled else { return false }
            if let expectedRoomID, response.room.roomId != expectedRoomID { throw WatchPartyAPIError.invalidResponse }
            cancelConnection()
            state = WatchPartyRoomState()
            votes = WatchPartyVotes()
            selectedItem = nil
            selectedItemUnavailable = false
            // A failure belongs to the room it happened in, however that
            // room was left.
            failureNotice = WatchPartyPlaybackFailureNotice()
            picker = nil
            wasReplaced = false
            roomToken = response.roomAccessToken
            accept(response.room)
            guard !state.terminal else { return false }
            startConnection()
            return true
        } catch {
            if owner == engagement {
                // A rejoin that the server refuses as gone or closed (409 after
                // the host's grace expired) must not keep offering the room.
                if expectedRoomID != nil, isTerminalError(error) || Self.isConflict(error) { clearRecentRoom() }
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    func leave(forgetRecent: Bool = false) {
        if forgetRecent { clearRecentRoom() }
        engagement = UUID()
        cancelConnection()
        adapter?.stop()
        adapter = nil
        commands = WatchPartyCommandState()
        state = WatchPartyRoomState()
        votes = WatchPartyVotes()
        selectedItem = nil
        selectionPreview = nil
        selectedItemUnavailable = false
        picker = nil
        roomToken = ""
        auth = nil
        capabilities = nil
        supportsPlayback = false
        supportsFallback = false
        clock = WatchPartyClock()
        playbackContext = nil
        connection = .idle
        errorMessage = nil
        wasReplaced = false
        isBusy = false
    }

    /// Leave the room without crossing an identity boundary. Support was read
    /// for this same identity, so the Watch Party entry points stay offered.
    func leaveRoom() {
        let support = (capabilities, supportsPlayback, supportsFallback)
        leave()
        (capabilities, supportsPlayback, supportsFallback) = support
    }

    /// The saved entry is scoped to its durable owner, so an identity mismatch
    /// drops only this copy. A PIN profile that unlocks again has a new proof
    /// but the same owner, and `restoreRecentRoom` reloads its entry.
    private func forgetRecentRoomInMemory() {
        recentPersistenceTask?.cancel()
        recentPersistenceTask = nil
        recentRoom = nil
        recentAuth = nil
        lastPersistedRecent = nil
        lastRecentPersistence = .distantPast
    }

    private func clearRecentRoom() {
        forgetRecentRoomInMemory()
        recentStore.clear()
    }

    private func restoreRecentRoom(auth: CapturedOrdinaryRequestAuth, owner: UUID) async {
        guard recentRoom == nil, let durable = await tokenStore.captureDurableAccountAuth(),
              durable.request.sameCredentialIdentity(as: auth), let storedOwner = WatchPartyRecentOwner(auth: durable),
              owner == engagement else { return }
        guard let saved = recentStore.load(owner: storedOwner),
              await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil, owner == engagement else { return }
        recentRoom = saved
        recentAuth = auth
        lastPersistedRecent = saved
        lastRecentPersistence = Date()
    }

    private func persistRecentRoom() {
        guard let recentRoom, let auth else { return }
        // Roster/readiness snapshots are frequent. Persist changed display data
        // immediately and renew an unchanged active room at most once an hour.
        guard recentRoom != lastPersistedRecent || Date().timeIntervalSince(lastRecentPersistence) >= 60 * 60 else { return }
        let owner = engagement
        recentPersistenceTask?.cancel()
        let store = recentStore
        let writeGeneration = store.writeGeneration
        recentPersistenceTask = Task { [weak self] in
            guard let self, let durable = await self.tokenStore.captureDurableAccountAuth(),
                  durable.request.sameCredentialIdentity(as: auth), let storedOwner = WatchPartyRecentOwner(auth: durable),
                  self.recentRoom == recentRoom, !Task.isCancelled else { return }
            do {
                try await self.tokenStore.withCurrentDurableAuthority(durable) {
                    guard store.save(recentRoom, owner: storedOwner, expectedGeneration: writeGeneration) else {
                        throw CancellationError()
                    }
                }
                guard owner == self.engagement, !Task.isCancelled else { return }
                self.lastPersistedRecent = recentRoom
                self.lastRecentPersistence = Date()
            } catch { /* Recent-room storage does not prevent joining or playback. */ }
        }
    }

    /// Catalog continuations retain this owner even if the user switches profiles.
    func catalogAuth() async throws -> CapturedOrdinaryRequestAuth {
        let owner = engagement
        guard let auth, await ownsCurrentIdentity(), owner == engagement, isEngaged else {
            throw HTTPError.requestIdentityChanged
        }
        return auth
    }

    /// Leaves the room when the captured identity is no longer current;
    /// checked before room I/O.
    private func validateIdentity() async -> Bool {
        guard isEngaged else { return true }
        let owner = engagement
        let valid = await ownsCurrentIdentity()
        guard owner == engagement else { return false }
        guard valid else { leave(); forgetRecentRoomInMemory(); return false }
        return true
    }

    private func ownsCurrentIdentity() async -> Bool {
        guard let auth else { return false }
        return await tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil
    }

    private func terminate(_ message: String, replaced: Bool = false, canRejoin: Bool = true) {
        engagement = UUID()
        state.end()
        selectionPreview = nil
        wasReplaced = replaced
        isBusy = false
        if !canRejoin { clearRecentRoom() }
        cancelConnection()
        adapter?.stop()
        adapter = nil
        playbackContext = nil
        commands = WatchPartyCommandState()
        connection = .ended
        errorMessage = message
        roomToken = ""
    }

    private func cancelConnection() {
        activityTask?.cancel()
        activityTask = nil
        seenActivity = []
        activity = nil
        countdownState.clear()
        pendingTitleChange = nil
        closeSocketReceipts()
        startNotice = WatchPartyStartNotice()
        connectionID = UUID()
        connectionTask?.cancel(); connectionTask = nil
        reportTask?.cancel(); reportTask = nil
        commandTask?.cancel(); commandTask = nil
        suggestionsTask?.cancel(); suggestionsTask = nil
        suggestionsTaskID = UUID()
        selectedItemTask?.cancel(); selectedItemTask = nil
        pickerRequestID = UUID()
        pendingPickerRead = nil
        isLoadingPicker = false
        socket?.close(); socket = nil
        adapter?.cancelCorrection()
        adapter?.releaseHeldSeek()
        attachmentConfirmed = false
        applyingCommand = nil
    }

    /// Drops queued and in-flight transport commands and the attach handshake.
    /// A held seek request waits on a command dropped here, so it ends too.
    private func resetCommandState() {
        adapter?.releaseHeldSeek()
        commandTask?.cancel()
        commandTask = nil
        applyingCommand = nil
        commands = WatchPartyCommandState()
        attachmentConfirmed = false
        issuedAttachSession = nil
    }

    private func startConnection() {
        connectionTask?.cancel()
        let owner = engagement
        connectionTask = Task { [weak self] in
            var failures = 0
            while let self, !Task.isCancelled, self.engagement == owner, self.isEngaged {
                guard await self.validateIdentity(), let auth = self.auth, let room = self.room else { return }
                self.connection = failures == 0 ? .connecting : .reconnecting
                self.connectionID = UUID()
                let socketID = self.connectionID
                let socket = WatchPartySocket()
                self.socket = socket
                self.resetCommandState()
                self.stall.reset()
                // A catch-up nudge does not outlive the connection it came on.
                self.adapter?.cancelCorrection()
                var openedAt: Date?
                do {
                    let receipt = self.state.receipt
                    let response = try await self.api.watchPartyRoom(id: room.roomId, token: self.roomToken, auth: auth)
                    guard await self.ownsCurrentIdentity(), owner == self.engagement, socketID == self.connectionID else { return }
                    self.roomToken = response.roomAccessToken
                    self.accept(response.room, requestReceipt: receipt)
                    guard self.isEngaged else { return }
                    let ticket = try await self.api.watchPartySocketTicket(roomId: room.roomId, token: self.roomToken, auth: auth)
                    guard await self.ownsCurrentIdentity(), owner == self.engagement, socketID == self.connectionID else { return }
                    let events = try socket.connect(serverURL: auth.account.serverURL, roomId: room.roomId, ticket: ticket)
                    for try await event in events {
                        guard await self.validateIdentity(), !Task.isCancelled, owner == self.engagement, socketID == self.connectionID else { return }
                        switch event {
                        case .opened:
                            openedAt = Date()
                            self.connection = .connected
                            self.errorMessage = nil
                            if self.hasUpgrades {
                                try await socket.send(WatchPartyClientMessage(type: "party_features", preparation: true))
                                guard self.engagement == owner, self.connectionID == socketID else { return }
                            }
                            self.startReporting(owner: owner, socketID: socketID)
                            self.refreshSuggestions()
                            self.retryPickerRead()
                        case .message(let message): self.receive(message)
                        }
                        if self.state.terminal { return }
                    }
                } catch {
                    guard owner == self.engagement, socketID == self.connectionID, !Task.isCancelled else { return }
                    // The room read and ticket refuse an ended room with 409.
                    // Only members with a live socket receive room_closed.
                    if Self.isConflict(error) {
                        self.terminate(AppLanguage.string(.watchPartyEndedEnded), canRejoin: false)
                        return
                    }
                    if self.isTerminalError(error) {
                        self.terminate(AppLanguage.string(.watchPartyEndedExpired))
                        return
                    }
                }
                socket.close()
                // leave() and terminate() finish the stream without an error.
                guard owner == self.engagement, socketID == self.connectionID, !Task.isCancelled else { return }
                // The host may have canceled the countdown before the socket closed.
                // Keep the picker request for the matching lobby on reconnect.
                self.closeSocketReceipts()
                self.reportTask?.cancel()
                self.commandTask?.cancel()
                self.adapter?.cancelCorrection()
                // The room's seek for a held request may never arrive now.
                self.adapter?.releaseHeldSeek()
                self.attachmentConfirmed = false
                // The server ends every room socket at its connection deadline
                // (five minutes, or sooner when the bearer expires). A socket
                // that stayed up reconnects at once, without backing off or
                // showing the party as reconnecting. One that closes soon after
                // opening keeps backing off.
                if let openedAt, Date().timeIntervalSince(openedAt) >= 30 {
                    failures = 0
                    continue
                }
                failures += 1
                self.connection = .reconnecting
                do { try await Task.sleep(for: Self.retryDelay(after: failures)) }
                catch { return }
            }
        }
    }

    private static func retryDelay(after failures: Int) -> Duration {
        .seconds(min(15, pow(2, Double(min(failures - 1, 4)))))
    }

    private func isTerminalError(_ error: Error) -> Bool {
        if let error = error as? HTTPError {
            switch error {
            case .authorityChanged, .requestIdentityChanged: return true
            default: break
            }
        }
        if let error = error as? APIv2Error {
            switch error {
            case .httpStatus(let status): return [401, 403, 404, 410].contains(status)
            case .problem(let problem): return [401, 403, 404, 410].contains(problem.status)
            default: break
            }
        }
        if let error = error as? WatchPartySocketError, case .unsupportedProtocol = error { return true }
        return error is DecodingError || error is WatchPartyAPIError
    }

    private func receive(_ message: WatchPartyServerMessage) {
        switch message {
        case .controlResult(let result):
            pendingControls[result.requestId]?.receive(result)
            // A picker read after timeout may precede the server commit.
            if let read = pendingPickerRead, read.requestId == result.requestId,
               read.change.message.type == result.action {
                if result.ok { retryPickerRead(after: result.requestId) }
                else { pendingPickerRead = nil }
            }
            // A rejection can arrive after the receipt timer has elapsed.
            if !result.ok, result.action == "advance_action", result.requestId == pendingTitleChange?.requestId {
                pendingTitleChange = nil
                errorMessage = AppLanguage.string(.shellErrorGeneric)
            }
        case .snapshot(let room): accept(room)
        case .activity(let event):
            guard room?.isPlaying == true, !event.eventId.isEmpty, !seenActivity.contains(event.eventId) else { return }
            seenActivity.append(event.eventId)
            if seenActivity.count > 64 { seenActivity.removeFirst() }
            activityTask?.cancel()
            activityTask = Task { [weak self] in
                if event.action == "seek" {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                }
                self?.activity = event
                do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
                self?.activity = nil
            }
        case .transport(let command):
            guard let room, commands.receive(command, room: room, sessionId: adapter?.snapshot.sessionId) else { return }
            if command.action == .seek { adapter?.roomSeekArrived(at: command.positionSeconds) }
            // A rate nudge keeps running until the command executes; changing
            // the rate or play state on receipt would act a lead early.
            commandTask?.cancel()
            commandTask = nil
            applyingCommand = nil
            applyPendingCommand()
        case .suggestions(let suggestions):
            guard let room, suggestions.allSatisfy({ $0.roomId == room.roomId }) else { return }
            votes.receive(suggestions)
            refreshSuggestions()
        case .pong(let client, let received, let sent, let receivedAt):
            if clock.record(clientSent: client, serverReceived: received, serverSent: sent, clientReceived: receivedAt) {
                connectionSamples += 1
            }
        case .closed: terminate(AppLanguage.string(.watchPartyEndedEnded), canRejoin: false)
        case .connectionReplaced:
            terminate(AppLanguage.string(.watchPartyEndedReplaced), replaced: true)
        case .error(let code, let message):
            if code == "connection_replaced" {
                terminate(AppLanguage.string(.watchPartyEndedReplaced), replaced: true)
            }
            else if code == "bad_request" {
                // Before the attach is confirmed, a `bad_request` most likely
                // refused the attach and explains why the party isn't syncing,
                // so show it. Later refusals (for example a report that raced
                // the room back to the lobby) give the viewer nothing to act on.
                if adapter != nil && !attachmentConfirmed { errorMessage = message }
            }
            else { errorMessage = message }
        case .unknown: break
        }
    }

    private func accept(_ incoming: WatchPartyRoom, requestReceipt: UInt64? = nil) {
        let old = room
        guard state.accept(incoming, requestReceipt: requestReceipt) else { return }
        roomReceivedAt = Date()
        if incoming.phase == .ended { terminate(AppLanguage.string(.watchPartyEndedEnded), canRejoin: false); return }
        if let auth {
            recentAuth = auth
            recentRoom = WatchPartyRecentRoom(roomId: incoming.roomId, code: incoming.code,
                selectedTitle: selectedItem?.contentId == incoming.selectedContentId ? selectedItem?.title : nil)
            persistRecentRoom()
        }
        if old?.selectedContentId != incoming.selectedContentId || old?.selectedLibraryId != incoming.selectedLibraryId {
            refreshSelectedItem(incoming)
        }
        let newEpoch = old?.selectionRevision != incoming.selectionRevision || old?.phase != incoming.phase
        updateTitleChange(incoming)
        if newEpoch {
            activityTask?.cancel()
            activity = nil
            startNotice = WatchPartyStartNotice()
            resetCommandState()
            stall.reset()
            adapter?.stop()
            adapter = nil
            playbackContext = Self.playbackContext(for: incoming)
        }
        countdownState.update(incoming, newEpoch: newEpoch, serverNow: Date().addingTimeInterval(serverOffset))
        if let adapter {
            adapter.canPlayPause = incoming.permitsPlayPause
            adapter.canSeek = incoming.permitsSeeking
            if incoming.upNext == nil { adapter.releasePreparation() }
            attachmentConfirmed = incoming.attachedSessionId == adapter.snapshot.sessionId
                && issuedAttachSession == adapter.snapshot.sessionId && adapter.snapshot.sessionId != nil
            applyPendingCommand()
        }
    }

    /// Snapshots report the anchor already projected to when the server built
    /// them; `anchorUpdatedAt` is the last re-anchor, so projecting from it
    /// would count that playback twice. Only the snapshot's local age remains.
    static func playbackContext(for room: WatchPartyRoom, elapsedSinceSnapshot: TimeInterval = 0) -> WatchPartyPlaybackContext? {
        guard room.phase == .playing, let contentId = room.selectedContentId,
              let file = room.selectedFileId.flatMap(Int.init), file > 0 else { return nil }
        let position = room.anchorPositionSeconds + (room.playbackState == .playing && !room.isPaused
            ? max(0, elapsedSinceSnapshot) : 0)
        return WatchPartyPlaybackContext(roomId: room.roomId, selectionRevision: room.selectionRevision,
            contentId: contentId, fileId: file, libraryId: room.selectedLibraryId.flatMap(Int.init), startPosition: position,
            preparation: room.upNext.map { WatchPartyPreparation(roomId: room.roomId, transitionId: $0.transitionId) })
    }

    func bind(_ adapter: WatchPartyPlaybackAdapter, context: WatchPartyPlaybackContext) {
        guard isEngaged, playbackContext == context else { return }
        self.adapter = adapter
        adapter.canPlayPause = room?.permitsPlayPause == true
        adapter.canSeek = room?.permitsSeeking == true
        adapter.onSnapshot = { [weak self, weak adapter] _ in
            guard let self, self.adapter === adapter else { return }
            self.applyPendingCommand()
            if let adapter { self.withdrawFailureNoticeIfReady(adapter.snapshot) }
            if let adapter, !adapter.awaitsFirstFrame, self.room?.upNext == nil {
                self.countdownState.clear()
                self.notifyStartedIfNeeded(adapter)
            }
        }
        adapter.onSessionCommitted = { [weak self, weak adapter] _ in
            guard let self, self.adapter === adapter else { return }
            self.attachmentConfirmed = false
            self.issuedAttachSession = nil
            self.stall.reset()
            self.lastAttach = .distantPast
            // A nudge belongs to the stream it measured, not the new session.
            adapter?.cancelCorrection()
        }
        adapter.onResyncRequired = { [weak self, weak adapter] in
            guard let self, self.adapter === adapter else { return }
            self.resetCommandState()
            self.lastAttach = .distantPast
            if let room = self.room {
                let position = Self.playbackContext(for: room, elapsedSinceSnapshot: Date().timeIntervalSince(self.roomReceivedAt))?
                    .startPosition ?? room.anchorPositionSeconds
                adapter?.restoreIfNeeded(at: position)
            }
        }
        adapter.onUserTransport = { [weak self, weak adapter] action, position, paused in
            guard let self, self.adapter === adapter else { return false }
            return self.requestTransport(action, position: position, paused: paused)
        }
        adapter.onMarkerSeek = { [weak self, weak adapter] target, paused, intent in
            guard let self, self.adapter === adapter else { return false }
            return self.requestTransport(.seek(target), position: target, paused: paused, intent: intent)
        }
        adapter.onLocalExit = { [weak self, weak adapter] in
            guard let self, self.adapter === adapter else { return }
            self.leaveRoom()
        }
        adapter.onFailure = { [weak self, weak adapter] reason, message in
            guard let self, self.adapter === adapter else { return }
            self.handlePlaybackFailure(reason: reason, message: message, context: context)
        }
        adapter.prepare(context)
        if room?.upNext == nil { adapter.releasePreparation() }
    }

    private func notifyStartedIfNeeded(_ adapter: WatchPartyPlaybackAdapter) {
        guard room?.upNext == nil, room?.playbackState == .playing, connection == .connected,
              attachmentConfirmed, let id = adapter.startedPreparationSessionId,
              id == adapter.snapshot.sessionId,
              let attempt = startNotice.begin(session: id, connection: connectionID) else { return }
        send(WatchPartyClientMessage(type: "party_started", sessionId: id)) { [weak self] delivered in
            self?.startNotice.finish(attempt, delivered: delivered)
        }
    }

    /// Returns whether the request was sent; a dropped one never reaches the room.
    private func requestTransport(_ action: WatchPartyPlaybackAction, position: Double, paused: Bool, intent: String? = nil) -> Bool {
        guard connection == .connected, attachmentConfirmed, let room,
              action.isPermitted(canPlayPause: room.permitsPlayPause, canSeek: room.permitsSeeking) else { return false }
        // Play and pause carry the local position, which the room adopts as
        // its anchor. Before the media has first become playable that
        // position isn't real, so the press is dropped (#410 tracks queueing
        // it). A seek carries its own target.
        switch action {
        case .seek: break
        case .play, .pause:
            guard let snapshot = adapter?.snapshot, let session = snapshot.sessionId,
                  snapshot.isReady || playableSession == session else { return false }
        }
        let wire: WatchPartyTransportAction
        let target: Double
        switch action {
        case .play: wire = .play; target = position
        case .pause: wire = .pause; target = position
        case .seek(let value): wire = .seek; target = value
        }
        return send(WatchPartyClientMessage(type: "transport_request", action: wire.wireValue,
            positionSeconds: target, isPaused: paused, intent: hasUpgrades ? intent : nil))
    }

    private func applyPendingCommand() {
        guard commandTask == nil, connection == .connected, attachmentConfirmed,
              let adapter, adapter.snapshot.isReady, let command = commands.pending,
              let context = playbackContext, command.selectionRevision == context.selectionRevision else { return }
        let owner = engagement
        let socketID = connectionID
        let sessionID = adapter.snapshot.sessionId
        applyingCommand = command.commandId
        commandTask = Task { [weak self, weak adapter] in
            guard let self, let adapter else { return }
            defer {
                if self.applyingCommand == command.commandId {
                    self.applyingCommand = nil
                    self.commandTask = nil
                }
            }
            do {
                let delay = command.executeAt.timeIntervalSince(Date().addingTimeInterval(self.serverOffset))
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                guard await self.validateIdentity(), !Task.isCancelled, owner == self.engagement, socketID == self.connectionID,
                      self.commands.pending?.commandId == command.commandId, self.playbackContext == context,
                      adapter.snapshot.sessionId == sessionID else { return }
                adapter.roomCommandStarts(seekingTo: command.action == .seek ? command.positionSeconds : nil)
                let target = WatchPartyCommandState.projectedPosition(command, serverNow: Date().addingTimeInterval(self.serverOffset))
                if command.playbackState != .playing { _ = try await adapter.apply(.pause) }
                // An explicit seek enters the waiting barrier and must always
                // land on its target. A play or pause, including the server's
                // corrections, converges a playing member by rate and moves a
                // stopped one only when the move is cheap or the drift large.
                // The host seeks from a narrower band; see `WatchPartyCorrection.hostSeek`.
                let seekBand = WatchPartyCorrection.seekBand(isHost: self.room?.selfRole == .host)
                switch WatchPartyCommandState.positionStep(command, memberPlaying: adapter.snapshot.isPlaying,
                                                           drift: target - adapter.snapshot.sourceTime,
                                                           reachableInPlace: adapter.canReachInPlace(target),
                                                           seekBand: seekBand) {
                case .roomSeek: _ = try await adapter.apply(.seek(target), origin: .room)
                case .correct: _ = try await adapter.correct(to: target, seekBand: seekBand)
                case .realign:
                    let seekStarted = Date()
                    let landed = try await adapter.apply(.seek(target), origin: .realign)
                    // The room played on during that seek; land on it before playing.
                    if let ahead = WatchPartyCommandState.realignFollowUp(
                        command, serverNow: Date().addingTimeInterval(self.serverOffset),
                        sourceTime: landed.sourceTime, seekTook: Date().timeIntervalSince(seekStarted)
                    ), adapter.canReachInPlace(ahead) {
                        try Task.checkCancellation()
                        _ = try await adapter.apply(.seek(ahead), origin: .realign)
                    }
                case .none: break
                }
                try Task.checkCancellation()
                guard owner == self.engagement, socketID == self.connectionID,
                      self.commands.pending?.commandId == command.commandId else { return }
                _ = try await adapter.apply(command.playbackState == .playing ? .play : .pause)
                try Task.checkCancellation()
                guard owner == self.engagement, socketID == self.connectionID,
                      self.commands.pending?.commandId == command.commandId else { return }
                if command.playbackState == .playing, self.room?.upNext == nil {
                    self.countdownState.clear()
                }
                self.commands.complete(command.commandId)
                self.lastCommandCompleted = Date()
            } catch is CancellationError {
            } catch {
                if owner == self.engagement { self.errorMessage = AppLanguage.string(.watchPartyErrorWaitingForPlayer) }
            }
        }
    }

    private func startReporting(owner: UUID, socketID: UUID) {
        reportTask?.cancel()
        lastAttach = .distantPast; lastPing = .distantPast; lastReady = .distantPast
        connectionSamples = 0
        reportTask = Task { [weak self] in
            while let self, !Task.isCancelled, owner == self.engagement, socketID == self.connectionID {
                guard await self.validateIdentity() else { return }
                await self.report()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func report() async {
        guard connection == .connected, let socket else { return }
        let owner = engagement
        let socketID = connectionID
        let context = playbackContext
        let now = Date()
        do {
            // A clock step discards older samples; warm up again until it refills.
            let warming = min(connectionSamples, clock.samples.count) < WatchPartyClock.warmupSamples
            let pingInterval = warming ? WatchPartyClock.warmupInterval : WatchPartyClock.interval
            if now.timeIntervalSince(lastPing) >= pingInterval {
                lastPing = now
                try await socket.send(WatchPartyClientMessage(type: "ping", clientSentAt: now))
            }
            guard owner == engagement, socketID == connectionID, context == playbackContext,
                  let adapter, let room, let session = adapter.snapshot.sessionId,
                  adapter.context == playbackContext else { return }
            let snapshot = adapter.snapshot
            if snapshot.isReady { playableSession = session }
            if !adapter.awaitsFirstFrame, snapshot.isReady, snapshot.sourceTime.isFinite, snapshot.sourceTime > 0,
               snapshot.fileId == context?.fileId, context?.contentId == room.selectedContentId {
                locallyStartedPosition = snapshot.sourceTime
                if selectedItem?.contentId == room.selectedContentId {
                    selectedItem?.recordPlaybackProgress(snapshot.sourceTime)
                }
                if selectionPreview?.contentId == room.selectedContentId {
                    selectionPreview?.recordPlaybackProgress(snapshot.sourceTime)
                }
            }
            if !attachmentConfirmed {
                // Attach as soon as the stream has a committed session, as the
                // web client does. The start barrier only waits for attached
                // members, so waiting for playable media here let a member that
                // loaded faster release the room without this one. Commands
                // that arrive before the media is ready stay pending until it is.
                if now.timeIntervalSince(lastAttach) >= 1.5 {
                    lastAttach = now
                    issuedAttachSession = session
                    try await socket.send(WatchPartyClientMessage(type: "attach_session", sessionId: session))
                }
                return
            }
            notifyStartedIfNeeded(adapter)
            applyPendingCommand()
            // A participant can stall after its initial ready report. Revoke
            // that readiness before the room schedules the prepared start.
            if room.upNext != nil, room.members.first(where: \.isSelf)?.isReady == true,
               !snapshot.isReady || snapshot.isSeeking || snapshot.isBuffering || snapshot.isEnded {
                try await socket.send(WatchPartyClientMessage(type: "buffering", sessionId: session,
                    positionSeconds: snapshot.sourceTime, isPaused: true))
                return
            }
            guard !snapshot.isSeeking, commands.pending == nil,
                  now.timeIntervalSince(lastCommandCompleted) >= 0.25,
                  snapshot.fileId == playbackContext?.fileId else {
                stall.interrupt(buffering: snapshot.isBuffering)
                // A pending command keeps a running nudge until it executes,
                // but a member that rebuffers meanwhile resumes at 1x.
                if snapshot.isBuffering { adapter.cancelCorrection() }
                return
            }
            // Only a playing room pauses for a stall; in a waiting room the
            // barrier already waits for this member.
            if room.playbackState == .playing, stall.observe(buffering: snapshot.isBuffering, at: now) {
                try await socket.send(WatchPartyClientMessage(type: "buffering", sessionId: session,
                    positionSeconds: snapshot.sourceTime, isPaused: !snapshot.isPlaying))
            }
            // A rebuffering member resumes at 1x; a nudge would drain the
            // buffer it just refilled. The loop starts it again if needed.
            guard !snapshot.isBuffering, snapshot.isReady else {
                adapter.cancelCorrection()
                return
            }
            if let transition = room.upNext,
               !snapshot.canPrepare(for: transition, serverNow: now.addingTimeInterval(serverOffset)) { return }
            nudgeTowardRoom(room, snapshot: snapshot, adapter: adapter)
            let completed = commands.completed
            let ready = WatchPartyCommandState.canAcknowledge(completed, roomPlaybackState: room.playbackState,
                sourceTime: snapshot.sourceTime, isHost: room.selfRole == .host)
            if ready, WatchPartyCommandState.awaitsReadiness(room), now.timeIntervalSince(lastReady) >= 0.5 {
                lastReady = now
                try await socket.send(WatchPartyClientMessage(type: "ready", sessionId: session, commandId: completed?.commandId,
                    positionSeconds: snapshot.sourceTime, isPaused: !snapshot.isPlaying))
            }
            guard owner == engagement, socketID == connectionID, context == playbackContext,
                  adapter.snapshot.sessionId == session else { return }
            if ready, now.timeIntervalSince(lastReport) >= 1.5 {
                lastReport = now
                try await socket.send(WatchPartyClientMessage(type: "state_report", sessionId: session, commandId: completed?.commandId,
                    positionSeconds: snapshot.sourceTime, isPaused: !snapshot.isPlaying, isReady: true))
            }
        } catch { socket.close() }
    }

    /// Keeps a playing member on the room between commands. The last command
    /// this member ran is the room's position at its execute time, advancing
    /// at 1x while the room plays, so drift is measured locally every tick and
    /// closed by rate, or on Apple TV by an in-place seek; the server only
    /// steps in for drift the nudge has not fixed.
    private func nudgeTowardRoom(_ room: WatchPartyRoom, snapshot: WatchPartyPlaybackSnapshot,
                                 adapter: WatchPartyPlaybackAdapter) {
        // Sampled after the report's sends, alongside the player position.
        let now = Date()
        let previous = lastLoopSample
        lastLoopSample = (at: now, sourceTime: snapshot.sourceTime)
        let advancing = previous.map {
            now.timeIntervalSince($0.at) < WatchPartyCommandState.heldClockInterval
                || snapshot.sourceTime - $0.sourceTime >= WatchPartyCommandState.heldClockAdvance
        } ?? true
        switch WatchPartyCommandState.loopStep(reference: commands.completed, room: room, memberPlaying: snapshot.isPlaying,
                                               sourceTime: snapshot.sourceTime, serverNow: now.addingTimeInterval(serverOffset),
                                               sinceCompleted: now.timeIntervalSince(lastCommandCompleted),
                                               playheadAdvancing: advancing) {
        case .reset: adapter.cancelCorrection()
        case .wait: break
        case .nudge(let drift): adapter.nudge(drift: drift)
        }
    }

    /// The return value indicates queueing. Completion runs after the socket
    /// write, including when the queued message becomes stale before dispatch.
    @discardableResult
    private func send(_ message: WatchPartyClientMessage, completion: ((Bool) -> Void)? = nil) -> Bool {
        let owner = engagement
        let socketID = connectionID
        guard let socket, let room else { completion?(false); return false }
        let sessionId = adapter?.snapshot.sessionId
        Task { [weak self] in
            var delivered = false
            defer { completion?(delivered) }
            guard let self, await self.validateIdentity(), owner == self.engagement, socketID == self.connectionID,
                  self.room?.roomId == room.roomId, self.room?.selectionRevision == room.selectionRevision,
                  self.room?.phase == room.phase else { return }
            if message.type == "transport_request" || message.type == "party_started" {
                guard self.attachmentConfirmed, self.adapter?.snapshot.sessionId == sessionId else { return }
            }
            if message.type == "transport_request" {
                guard message.action == "seek" ? self.room?.permitsSeeking == true : self.room?.permitsPlayPause == true else { return }
            }
            if let id = message.requestId {
                guard self.pendingControls[id] != nil else { return }
                if message.type == "advance_action", self.pendingTitleChange?.requestId != id { return }
            }
            if message.type == "advance_action" || message.type == "party_start" || message.type == "party_options" {
                guard self.room?.selfCanManageRoom == true else { return }
            }
            if let transition = message.transitionId, self.room?.upNext?.transitionId != transition { return }
            if message.type == "party_start", self.room?.selectedContentId != room.selectedContentId { return }
            do {
                let receipt = message.requestId.flatMap { self.pendingControls[$0] }
                try await socket.send(message) { receipt?.willWrite() }
                delivered = true
            } catch { socket.close() }
        }
        return true
    }

    private func closeSocketReceipts() {
        for receipt in pendingControls.values { receipt.close() }
        pendingControls.removeAll()
    }

    private func sendControl(_ message: WatchPartyClientMessage,
                             using existing: WatchPartyControlReceipt? = nil) async -> WatchPartyControlReceipt.Outcome {
        guard connection == .connected, isEngaged else { return .dropped }
        let receipt = existing ?? WatchPartyControlReceipt(action: message.type)
        var request = message
        request.requestId = receipt.id
        pendingControls[receipt.id] = receipt
        defer { pendingControls.removeValue(forKey: receipt.id) }
        send(request) { [weak self] sent in
            if receipt.didWrite(sent) { self?.retryPickerRead(after: receipt.id) }
        }
        return await receipt.outcome()
    }

    func setAutoAdvance(_ enabled: Bool) {
        guard hasUpgrades, connection == .connected, room?.selfCanManageRoom == true else { return }
        send(WatchPartyClientMessage(type: "party_options", autoAdvance: enabled))
    }

    func allowGuestControls(_ enabled: Bool) {
        guard hasUpgrades, connection == .connected, room?.selfCanManageRoom == true else { return }
        send(WatchPartyClientMessage(type: "party_options", guestControlPolicy: enabled ? .guestPlayPause : .hostOnly,
                                    guestsCanSeek: enabled))
    }

    func advance(_ transition: WatchPartyUpNext, playNow: Bool, changeTitle: Bool = false) {
        guard hasUpgrades, connection == .connected, room?.selfCanManageRoom == true,
              room?.upNext?.transitionId == transition.transitionId else { return }
        let message = WatchPartyClientMessage(type: "advance_action", action: playNow ? "play_now" : "cancel",
                                              transitionId: transition.transitionId)
        pendingTitleChange = nil
        guard changeTitle, !playNow, let room, let contentId = room.selectedContentId else {
            send(message)
            return
        }
        let receipt = WatchPartyControlReceipt(action: message.type)
        pendingTitleChange = WatchPartyTitleChange(requestId: receipt.id, roomId: room.roomId,
            transitionId: transition.transitionId, revision: room.selectionRevision, contentId: contentId)
        Task { [weak self] in
            guard let self, self.pendingTitleChange?.requestId == receipt.id else { return }
            let outcome = await self.sendControl(message, using: receipt)
            guard self.pendingTitleChange?.requestId == receipt.id, let current = self.room else { return }
            self.updateTitleChange(current, outcome: outcome)
            if outcome == .dropped || outcome == .rejected {
                self.errorMessage = AppLanguage.string(.shellErrorGeneric)
            }
        }
    }

    private func updateTitleChange(_ room: WatchPartyRoom, outcome: WatchPartyControlReceipt.Outcome? = nil) {
        guard var change = pendingTitleChange else { return }
        change.update(room, outcome: outcome)
        pendingTitleChange = change.state == .cancelled ? nil : change
    }

    func takeTitlePickerRequest() -> Bool {
        guard wantsTitlePicker else { return false }
        pendingTitleChange = nil
        return true
    }

    func setVisibility(_ change: WatchPartyVisibilityChange) async -> Bool {
        guard hasUpgrades, connection == .connected, !Task.isCancelled, !change.id.isEmpty, let scope = pickerScope else { return false }
        let receipt = WatchPartyControlReceipt(action: change.message.type)
        // A write completion or reconnect can arrive before sendControl
        // returns. Register first so the initial read can drain those signals.
        pendingPickerRead = WatchPartyPickerRead(requestId: receipt.id, scope: scope, change: change)
        let result = await sendControl(change.message, using: receipt)
        guard pendingPickerRead?.requestId == receipt.id else { return false }
        switch result {
        case .dropped, .rejected:
            pendingPickerRead = nil
            return false
        case .accepted, .unconfirmed:
            return await reconcilePickerRead(receipt.id)
        }
    }

    /// A reconnect, late write or receipt retries the read, never the mutation.
    private func retryPickerRead(after requestId: String? = nil) {
        let scope = pickerScope
        guard pendingPickerRead?.scope == scope else { pendingPickerRead = nil; return }
        guard pendingPickerRead?.requestRetry(in: scope, after: requestId) == true,
              let id = pendingPickerRead?.requestId else { return }
        Task { [weak self] in _ = await self?.reconcilePickerRead(id) }
    }

    private func reconcilePickerRead(_ id: String) async -> Bool {
        while let read = pendingPickerRead, read.requestId == id {
            guard read.scope == pickerScope, !Task.isCancelled else { pendingPickerRead = nil; return false }
            let refreshed = await refreshPicker(reconciling: id)
            // A denial or replacement during the read invalidates this result.
            guard pendingPickerRead?.requestId == id else { return false }
            guard read.scope == pickerScope else { pendingPickerRead = nil; return false }
            switch pendingPickerRead?.didRead(refreshed ? picker : nil) {
            case .confirmed:
                pendingPickerRead = nil
                return true
            case .retry: continue
            case .waiting, nil: return false
            }
        }
        return false
    }

    func setLobbyReady(_ ready: Bool) {
        guard room?.phase == .lobby, capabilities?.lobbyReady == true else { return }
        send(WatchPartyClientMessage(type: "lobby_ready", ready: ready))
    }

    @discardableResult
    func select(_ selection: WatchPartySelection, preview: WatchPartySelectedItem? = nil) async -> Bool {
        guard isEngaged, room?.selectionMode == .hostPick else {
            if selectionPreview?.contentId == selection.contentId { selectionPreview = nil }
            return false
        }
        if let preview, preview.contentId == selection.contentId { selectionPreview = preview }
        let selected: Bool
        if room?.phase == .lobby, capabilities?.stagedSelection == true {
            selected = await stage(selection)
        } else {
            selected = await mutate { try await self.api.setWatchPartySelection(roomId: $0, token: $1, selection: selection, auth: $2) }
        }
        if !selected, selectionPreview?.contentId == selection.contentId { selectionPreview = nil }
        return selected
    }

    /// This direct picker action must never turn into an immediate room
    /// replacement if a second host device starts playback before our task runs.
    @discardableResult
    func stageEpisode(_ selection: WatchPartySelection, preview: WatchPartySelectedItem) async -> Bool {
        guard room?.selectionMode == .hostPick, selection.contentId == preview.contentId else { return false }
        selectionPreview = preview
        let staged = await stage(selection)
        if !staged, selectionPreview == preview { selectionPreview = nil }
        return staged
    }

    private func stage(_ selection: WatchPartySelection) async -> Bool {
        guard capabilities?.stagedSelection == true, room?.phase == .lobby, room?.selectionMode == .hostPick else { return false }
        return await mutate { try await self.api.stageWatchPartySelection(roomId: $0, token: $1, selection: selection, auth: $2) }
    }

    @discardableResult
    func startPlayback(fromBeginning: Bool = false) async -> Bool {
        guard canStartPlayback else { return false }
        if !fromBeginning, hasUpgrades, let room, room.bookmark != nil {
            guard !isBusy else { return false }
            let owner = engagement
            isBusy = true
            errorMessage = nil
            defer { if owner == engagement { isBusy = false } }
            let result = await sendControl(WatchPartyClientMessage(type: "party_start", resume: true))
            guard owner == engagement, isEngaged, let current = self.room else { return false }
            if result == .accepted { return true }
            if result == .unconfirmed, current.isPlaying, current.selectedContentId == room.selectedContentId,
               current.selectionRevision - 1 == room.selectionRevision { return true }
            errorMessage = AppLanguage.string(.shellErrorGeneric)
            return false
        }
        if room?.selectionMode == .vote, let winner = voteWinner { return await promoteSuggestion(id: winner.id) }
        return await mutate { try await self.api.startWatchPartyPlayback(roomId: $0, token: $1, auth: $2) }
    }

    @discardableResult
    func stopPlayback() async -> Bool {
        guard capabilities?.stopPlayback == true, room?.phase == .playing else { return false }
        return await mutate { try await self.api.stopWatchPartyPlayback(roomId: $0, token: $1, auth: $2) }
    }

    @discardableResult
    func setMode(_ mode: WatchPartySelectionMode) async -> Bool {
        guard capabilities?.selectionModeSwitch == true, room?.phase == .lobby else { return false }
        return await mutate { try await self.api.setWatchPartySelectionMode(roomId: $0, token: $1, mode: mode, auth: $2) }
    }

    @discardableResult
    func setPolicy(_ policy: WatchPartyGuestControlPolicy) async -> Bool {
        await mutate { try await self.api.setWatchPartyPolicy(roomId: $0, token: $1, policy: policy, auth: $2) }
    }

    func endParty() async {
        guard await validateIdentity(), !isBusy, isEngaged, room?.selfCanManageRoom == true, let room, let auth else { return }
        let owner = engagement
        isBusy = true
        errorMessage = nil
        defer { if owner == engagement { isBusy = false } }
        do {
            try await api.closeWatchPartyRoom(roomId: room.roomId, token: roomToken, auth: auth)
            guard await ownsCurrentIdentity(), owner == engagement else { return }
            terminate(AppLanguage.string(.watchPartyEndedEnded), canRejoin: false)
        } catch { if owner == engagement { errorMessage = error.localizedDescription } }
    }

    private func mutate(_ operation: (String, String, CapturedOrdinaryRequestAuth) async throws -> WatchPartyRoomResponse) async -> Bool {
        guard await validateIdentity(), !isBusy, isEngaged, room?.selfCanManageRoom == true, let room, let auth else { return false }
        let owner = engagement
        let receipt = state.receipt
        mutationSequence &+= 1
        let sequence = mutationSequence
        isBusy = true
        errorMessage = nil
        defer { if owner == engagement { isBusy = false } }
        do {
            let response = try await operation(room.roomId, roomToken, auth)
            guard await validateIdentity(), owner == engagement, isEngaged, sequence == mutationSequence else { return false }
            roomToken = response.roomAccessToken
            accept(response.room, requestReceipt: receipt)
            errorMessage = nil
            return true
        } catch {
            if owner == engagement { errorMessage = error.localizedDescription }
            return false
        }
    }

    func canRemoveSuggestion(_ suggestion: WatchPartySuggestion) -> Bool {
        isEngaged && WatchPartyLobbyPolicy.canRemove(suggestion, room: room)
    }

    @discardableResult
    func addSuggestion(_ suggestion: WatchPartyNewSuggestion) async -> Bool {
        await mutateSuggestions { room, token, auth in
            _ = try await self.api.addWatchPartySuggestion(roomId: room, token: token, suggestion: suggestion, auth: auth)
        }
    }

    @discardableResult
    func deleteSuggestion(id: String) async -> Bool {
        guard let suggestion = votes.rows.first(where: { $0.id == id }), canRemoveSuggestion(suggestion) else { return false }
        return await mutateSuggestions { try await self.api.deleteWatchPartySuggestion(roomId: $0, token: $1, suggestionId: id, auth: $2) }
    }

    @discardableResult
    func setVote(suggestionId: String, voted: Bool) async -> Bool {
        guard votes.rows.contains(where: { $0.id == suggestionId }) else { return false }
        return await mutateSuggestions { try await self.api.voteWatchPartySuggestion(roomId: $0, token: $1, suggestionId: suggestionId, voted: voted, auth: $2) }
    }

    @discardableResult
    func promoteSuggestion(id: String) async -> Bool {
        guard room?.phase == .lobby, votes.rows.contains(where: { $0.id == id }) else { return false }
        if room?.selectionMode == .vote, capabilities?.voteHostOverride != true, voteWinner?.id != id { return false }
        return await mutate { try await self.api.promoteWatchPartySuggestion(roomId: $0, token: $1, suggestionId: id, auth: $2) }
    }

    private func mutateSuggestions(_ operation: (String, String, CapturedOrdinaryRequestAuth) async throws -> Void) async -> Bool {
        guard await validateIdentity(), !isBusy, isEngaged, room?.phase == .lobby, let room, let auth else { return false }
        let owner = engagement
        isBusy = true
        errorMessage = nil
        suggestionsTask?.cancel()
        suggestionsTask = nil
        suggestionsTaskID = UUID()
        votes.invalidatePersonalReads()
        defer { if owner == engagement { isBusy = false } }
        do {
            try await operation(room.roomId, roomToken, auth)
            guard await validateIdentity(), owner == engagement, isEngaged else { return false }
        } catch {
            // A lost mutation response does not prove the server rejected the
            // change. Read personal votes again without replaying the mutation.
            if owner == engagement, !Task.isCancelled {
                try? await loadSuggestions(roomId: room.roomId, auth: auth, owner: owner)
                if owner == engagement { errorMessage = error.localizedDescription }
            }
            return false
        }
        do {
            try await loadSuggestions(roomId: room.roomId, auth: auth, owner: owner)
        } catch {
            if owner == engagement { errorMessage = AppLanguage.string(.watchPartyErrorSuggestionsSaved(error.localizedDescription)) }
        }
        return owner == engagement && isEngaged
    }

    private func refreshSuggestions() {
        guard suggestionsTask == nil, !isBusy, isEngaged, let room, let auth else { return }
        let owner = engagement
        let requestID = UUID()
        suggestionsTaskID = requestID
        suggestionsTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.suggestionsTaskID == requestID { self.suggestionsTask = nil } }
            do {
                try await Task.sleep(for: .milliseconds(200))
                try await self.loadSuggestions(roomId: room.roomId, auth: auth, owner: owner)
            } catch is CancellationError {
            } catch {
                if owner == self.engagement { self.errorMessage = AppLanguage.string(.watchPartyErrorSuggestionsRefresh(error.localizedDescription)) }
            }
        }
    }

    private func loadSuggestions(roomId: String, auth: CapturedOrdinaryRequestAuth, owner: UUID) async throws {
        for _ in 0..<3 {
            let revision = votes.revision
            var rows: [WatchPartySuggestion] = []
            var cursor: String?
            var cursors = Set<String>()
            repeat {
                try Task.checkCancellation()
                let page = try await api.watchPartySuggestions(roomId: roomId, token: roomToken, cursor: cursor, auth: auth)
                guard await validateIdentity(), owner == engagement, isEngaged else { throw CancellationError() }
                try Task.checkCancellation()
                rows += page.items
                cursor = page.page.hasMore ? page.page.nextCursor : nil
                if let cursor, !cursors.insert(cursor).inserted { throw WatchPartyAPIError.invalidResponse }
            } while cursor != nil
            if votes.reconcile(rows, requestedAt: revision) { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw WatchPartyAPIError.invalidResponse
    }

    /// True when this call stored a fresh picker. False when it failed, was
    /// superseded, or was skipped because another read was in flight.
    @discardableResult
    func refreshPicker(reconciling readID: String? = nil) async -> Bool {
        // A rejection or a newer change can arrive while identity or the
        // picker is loading. Check before claiming the read and publishing it.
        func current() -> Bool {
            !Task.isCancelled && (readID == nil || pendingPickerRead?.requestId == readID)
        }
        guard let scope = pickerScope, await validateIdentity(), scope == pickerScope, current(),
              capabilities?.picker == true, readID != nil || !isLoadingPicker,
              let room, let auth else { return false }
        let owner = engagement
        let requestID = UUID()
        pickerRequestID = requestID
        isLoadingPicker = true
        defer { if pickerRequestID == requestID { isLoadingPicker = false } }
        do {
            let result = try await api.watchPartyPicker(roomId: room.roomId, token: roomToken, auth: auth)
            guard await validateIdentity(), scope == pickerScope, pickerRequestID == requestID, current() else { return false }
            picker = result
            // The active reader consumes its own result. A normal shelf refresh
            // can also satisfy an outstanding request between retries.
            if let read = pendingPickerRead, !read.isChecking, read.scope == scope, read.change.matches(result) {
                pendingPickerRead = nil
            }
            return true
        } catch is CancellationError {
        } catch {
            if readID == nil, owner == engagement, scope == pickerScope, pickerRequestID == requestID, !Task.isCancelled {
                errorMessage = AppLanguage.string(.watchPartyErrorPickerLoad(error.localizedDescription))
            }
        }
        return false
    }

    /// Compare a synchronous owner snapshot and selection revision where a
    /// SwiftUI task publishes or displays data. The revision also changes on
    /// profile proof replacement, including a switch away and back.
    var pickerScope: WatchPartyMemberHistory.Scope? {
        let selection = tokenStore.selectionRevision
        let owner = tokenStore.ownerSnapshot
        guard isEngaged, let room, let auth, owner.matches(auth), selection == tokenStore.selectionRevision else { return nil }
        return .init(engagement: engagement, owner: owner, selection: selection, roomId: room.roomId)
    }

    func memberHistoryQuery(_ contentIds: [String]) -> WatchPartyMemberHistory.Query? {
        guard capabilities?.memberState == true, !contentIds.isEmpty, let scope = pickerScope else { return nil }
        return .init(scope: scope, contentIds: contentIds)
    }

    func readMemberState(_ query: WatchPartyMemberHistory.Query) async -> WatchPartyMemberState? {
        guard capabilities?.memberState == true, let auth, query.scope == pickerScope,
              await validateIdentity(), !Task.isCancelled, query.scope == pickerScope else { return nil }
        let maximum = capabilities?.maxMemberStateIds ?? 200
        let ids = WatchPartyLobbyPolicy.memberStateIDs(query.contentIds, maximum: maximum > 0 ? maximum : 200)
        guard !ids.isEmpty else { return nil }
        do {
            let result = try await api.watchPartyMemberState(roomId: query.scope.roomId, token: roomToken, contentIds: ids, auth: auth)
            guard !Task.isCancelled, await validateIdentity(), self.auth?.sameCredentialIdentity(as: auth) == true,
                  query.scope == pickerScope else { return nil }
            return result
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, query.scope == pickerScope, self.auth?.sameCredentialIdentity(as: auth) == true {
                errorMessage = AppLanguage.string(.watchPartyWhoSeenError(error.localizedDescription))
            }
        }
        return nil
    }

    private func refreshSelectedItem(_ room: WatchPartyRoom) {
        selectedItemTask?.cancel()
        locallyStartedPosition = nil
        selectedItem = nil
        selectedItemUnavailable = false
        if let preview = selectionPreview, let contentId = room.selectedContentId, contentId != preview.contentId {
            selectionPreview = nil
        }
        guard let contentId = room.selectedContentId, !contentId.isEmpty, let auth else { return }
        let owner = engagement
        selectedItemTask = Task { [weak self] in
            guard let self else { return }
            var failures = 0
            while !Task.isCancelled {
                do {
                    // The room draws its backdrop across the whole window, like a detail hero.
                    let detail = try await self.api.catalogItem(id: contentId, libraryId: room.selectedLibraryId,
                                                                artwork: await SiloAPI.shared.artworkQuery(.watchParty, slotWidthsOnly: true), auth: auth)
                    var item = WatchPartySelectedItem(detail)
                    // Servers with `episode_parent_artwork` already put the
                    // season or series poster on the episode.
                    if detail.type == "episode", detail.episodeShowPoster == nil,
                       let seriesId = detail.seriesId, !seriesId.isEmpty,
                       let poster = await self.showPoster(seriesId: seriesId, seasonNumber: detail.seasonNumber,
                                                          libraryId: room.selectedLibraryId, auth: auth) {
                        item.posterUrl = poster.url
                        item.posterThumbhash = poster.thumbhash
                        item.posterIsEpisodeStill = false
                    }
                    guard await self.validateIdentity(), owner == self.engagement, self.isEngaged, !Task.isCancelled,
                          self.room?.selectedContentId == contentId, self.room?.selectedLibraryId == room.selectedLibraryId else { return }
                    if let position = self.locallyStartedPosition { item.recordPlaybackProgress(position) }
                    if let preview = self.selectionPreview { item.keepBackdrop(of: preview) }
                    self.selectedItem = item
                    if self.selectionPreview?.contentId == contentId { self.selectionPreview = nil }
                    self.recentRoom?.selectedTitle = detail.title
                    self.persistRecentRoom()
                    return
                } catch {
                    // Metadata is optional, but a refusal means this profile cannot
                    // see the title at all and playback will be refused the same way.
                    guard !Task.isCancelled, owner == self.engagement, self.isEngaged,
                          self.room?.selectedContentId == contentId else { return }
                    if Self.isAccessRefusal(error) {
                        self.selectedItemUnavailable = true
                        if self.selectionPreview?.contentId == contentId { self.selectionPreview = nil }
                    }
                    guard PlaybackReconnectPolicy.isTransient(error) else { return }
                }
                // Nothing else asks for it again while the title stays selected.
                failures += 1
                try? await Task.sleep(for: Self.retryDelay(after: failures))
            }
        }
    }

    /// Portrait art for an episode: its season's poster, else the series'.
    /// Both reads are best effort; nil keeps the episode's own artwork.
    private func showPoster(seriesId: String, seasonNumber: Int64?, libraryId: String?,
                            auth: CapturedOrdinaryRequestAuth) async -> (url: String, thumbhash: String?)? {
        if let seasonNumber,
           let seasons = try? await api.catalogSeasons(seriesId: seriesId, libraryId: libraryId,
                                                        artwork: await SiloAPI.shared.artworkQuery(.seasons, slotWidthsOnly: true), auth: auth),
           let season = seasons.first(where: { $0.seasonNumber == seasonNumber }),
           let url = season.posterUrl, !url.isEmpty {
            return (url, season.posterThumbhash)
        }
        guard !Task.isCancelled,
              let series = try? await api.catalogItem(id: seriesId, libraryId: libraryId,
                                                      artwork: await SiloAPI.shared.artworkQuery(.cards, slotWidthsOnly: true), auth: auth),
              let url = series.posterUrl, !url.isEmpty else { return nil }
        return (url, series.posterThumbhash)
    }

    nonisolated static func isConflict(_ error: Error) -> Bool {
        guard let error = error as? APIv2Error else { return false }
        switch error {
        case .httpStatus(let status): return status == 409
        case .problem(let problem): return problem.status == 409
        default: return false
        }
    }

    nonisolated static func isAccessRefusal(_ error: Error) -> Bool {
        guard let error = error as? APIv2Error else { return false }
        switch error {
        case .httpStatus(let status): return [403, 404].contains(status)
        case .problem(let problem): return [403, 404].contains(problem.status)
        default: return false
        }
    }

    /// The room stops saying why a title cannot play once the player has it
    /// ready, playing or paused as the room is
    /// (``WatchPartyPlaybackFailureNotice``).
    private func withdrawFailureNoticeIfReady(_ snapshot: WatchPartyPlaybackSnapshot) {
        guard let session = snapshot.sessionId, snapshot.isReady,
              !snapshot.isBuffering, !snapshot.isSeeking, !snapshot.isEnded,
              failureNotice.ready(session: session, showing: errorMessage) else { return }
        errorMessage = nil
    }

    private func handlePlaybackFailure(reason: String?, message: String, context: WatchPartyPlaybackContext) {
        let shown = selectedItemUnavailable ? AppLanguage.string(.watchPartyErrorTitleUnavailable) : message
        errorMessage = shown
        failureNotice.failed(shown, session: adapter?.snapshot.sessionId)
        guard supportsFallback, let reason, let fallback = WatchPartySourceFallbackReason(rawValue: reason),
              let auth, let room, room.selectionRevision == context.selectionRevision else { return }
        let owner = engagement
        let receipt = state.receipt
        Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await self.api.watchPartySourceFallback(roomId: room.roomId, token: self.roomToken,
                    selectionRevision: context.selectionRevision, failedFileId: String(context.fileId), reason: fallback, auth: auth)
                guard await self.validateIdentity(), owner == self.engagement, self.playbackContext == context else { return }
                self.roomToken = response.roomAccessToken
                self.accept(response.room, requestReceipt: receipt)
            } catch { /* Retain the original playback refusal when no fallback exists. */ }
        }
    }
}

/// The server removes upNext before its scheduled command takes effect.
/// Reveal the normal player at that anchor even if attachment or buffering
/// delays local playback. Only the adapter can report a prepared start.
@MainActor @Observable
final class WatchPartyCountdown {
    private(set) var transition: WatchPartyUpNext?
    @ObservationIgnored private var release: Task<Void, Never>?

    func update(_ room: WatchPartyRoom, newEpoch: Bool, serverNow: Date) {
        if newEpoch || room.upNext != nil {
            clear()
            transition = room.upNext
            return
        }
        guard transition != nil else { return }
        let delay = room.anchorUpdatedAt.timeIntervalSince(serverNow)
        guard room.playbackState == .playing, !room.isPaused, delay > 0 else {
            clear()
            return
        }
        // Repeated snapshots must not extend the original command lead.
        guard release == nil else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        release = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    func clear() {
        release?.cancel()
        release = nil
        if transition != nil { transition = nil }
    }
}
