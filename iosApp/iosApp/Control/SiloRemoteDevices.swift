#if os(iOS) || os(tvOS)
import Foundation
import Observation
import OSLog
import SwiftUI

struct SiloRemoteFailure: Equatable, Identifiable {
    let id = UUID()
    let message: String
}

enum SiloRemoteStatus: Equatable {
    case moving, joining
    /// Whoever holds this phone may have to agree first.
    case asking(String)
    case failed(SiloRemoteFailure)
}

@Observable @MainActor
final class SiloRemoteDevices {
    static let shared = SiloRemoteDevices()
    private let client: APIv2Client
    @ObservationIgnored private var clock = SiloRemoteClock()
    @ObservationIgnored private var anchor = ContinuousClock.now
    @ObservationIgnored private var pacer: Task<Void, Never>?
    /// The group's leader, and how this screen keeps up with it.
    @ObservationIgnored private var leader: (id: String, session: String?, file: String?)?
    @ObservationIgnored private var line = SiloRemoteLine()
    @ObservationIgnored private var following = SiloRemoteFollowing()
    /// What this screen last told the server: its line while it plays, its
    /// position while it does not.
    @ObservationIgnored private var reported: (value: Double, isPlaying: Bool, at: ContinuousClock.Instant)?
    @ObservationIgnored private var samples = SiloRemoteSamples()
    /// Where the picture stands, and since when.
    @ObservationIgnored private var standing: (position: Double, since: ContinuousClock.Instant)?
    /// How long a load is worth a report every moment, and any standstill of
    /// a screen on its own. Internal for tests.
    @ObservationIgnored var longestLoad = Duration.seconds(SiloRemoteHold.longestAtAll)
    /// The server wants to know when a position was read.
    @ObservationIgnored private var datesPositions = false
    /// Ask and report several times a second for a moment, because playback
    /// changes and other screens have to know where to.
    @ObservationIgnored private var briskUntil = ContinuousClock.now
    /// When to note how far off the leader this screen is, some seconds after
    /// it began to follow or started again.
    @ObservationIgnored private var gapDueAt: Double?
    /// This screen joined paused because its leader stood still. That was no
    /// Pause if the leader goes on by itself.
    @ObservationIgnored private var joinedStandingStill = false
    /// The start this screen holds on its first frame for the leader.
    @ObservationIgnored private var cue: Cue?

    /// The TV channel on this screen.
    @ObservationIgnored private(set) lazy var channel = makeChannel()
    @ObservationIgnored private let makeStore: @MainActor () -> LiveTVStore
    @ObservationIgnored private let givenStream: LiveTVStreamPlayer?
    /// The server moves and shares channels too. It must not hear of them before.
    private(set) var takesChannels = false
    /// The channel every room of one playback is changing to.
    private(set) var tuning: Tuning?
    /// The same, if that is the playback the picker is about.
    var selectedTuning: Tuning? {
        guard let tuning, let selection else { return nil }
        guard let device = snapshot?.devices.first(where: { $0.id == selection.id }) else {
            return tuning.rooms.contains(selection.id) ? tuning : nil
        }
        return tuning.concerns(device) ? tuning : nil
    }
    @ObservationIgnored private var tuningStep: Task<Void, Never>?
    /// This screen closed its channel for another one that every room gets. It
    /// then starts without a question.
    @ObservationIgnored private var awaitsTuneUntil = ContinuousClock.now

    struct Tuning {
        let id = UUID()
        let channel: LiveTVChannel
        /// The rooms it is for.
        let rooms: Set<String>
        /// What they played, and what they play of it since. Another viewing in
        /// one of them has nothing to do with it.
        fileprivate(set) var viewings: Set<String>
        /// The channels that were asked for, one after the other.
        let channels: Set<String>
        /// The screen that changes first, and the viewing it was last seen with.
        let source: String
        fileprivate(set) var session: String
        fileprivate(set) var request: SiloRemoteOperation?
        /// How long the server may keep refusing it.
        fileprivate let until = ContinuousClock.now + .seconds(20)

        /// A room that changes has nothing on for a while, and then a new
        /// viewing of one of the channels.
        func concerns(_ device: SiloRemoteDevice) -> Bool {
            guard rooms.contains(device.id) else { return false }
            guard let session = device.sessionId else { return device.contentId == nil }
            return viewings.contains(session) || device.channelId.map(channels.contains) == true
        }
    }

    init(client: APIv2Client = SiloAPI.shared.apiV2Client, store: @escaping @MainActor () -> LiveTVStore = { .shared },
         stream: LiveTVStreamPlayer? = nil) {
        self.client = client
        makeStore = store
        givenStream = stream
    }

    private func makeChannel() -> SiloRemoteChannel {
        let tokens = client.tokenStore
        let channel = SiloRemoteChannel(store: makeStore(), stream: givenStream) { tokens.ownerSnapshot }
        channel.onChange = { [weak self] in
            self?.syncGroup()
            self?.reportNow()
        }
        return channel
    }

    private struct Cue {
        let command: String
        /// Where playback was as the command came.
        let line: Double
        /// The screens seen in the group it joins. The lead can pass from one
        /// to another while this one loads, and the first can leave.
        var screens: Set<String>
        var readyAt: ContinuousClock.Instant?
        /// Since when only the leader is missing for a start.
        var waitsSince: ContinuousClock.Instant?
    }

    /// Internal for tests.
    @ObservationIgnored var longestCue = 10.0

    /// How long a screen that joins has the connection first. Internal for
    /// tests.
    @ObservationIgnored var joiningTime = Duration.seconds(30)
    /// What a screen keeps for itself then. It has to outlast a line that
    /// drops out for a moment.
    private static let leastReadAhead = 30.0
    /// What each of several screens may have in hand.
    private static let sharedReadAhead = 60.0
    @ObservationIgnored private var leavesLineUntil = ContinuousClock.now
    /// How many others played along at last, or nil if this screen did not.
    @ObservationIgnored private var companions: Int?

    private typealias Launch = (request: SiloRemoteOperation, device: SiloRemoteDevice, isTaken: Bool)

    /// A play, pause or seek for `group`, or for one screen on its own.
    struct Transport {
        let request: SiloRemoteOperation
        let group: String?
        /// Where a seek has taken its screen, and since when it counts from there.
        fileprivate(set) var reached: (position: Double, at: ContinuousClock.Instant)?

        init(request: SiloRemoteOperation, group: String?) {
            self.request = request
            self.group = group
            if request.action == "seek" { reached = request.position.map { ($0, .now) } }
        }
    }

    private(set) var snapshot: SiloRemoteSnapshot?
    /// The rooms wanted for ``source`` and what is under way to get there.
    private(set) var rooms = SiloRemoteRooms()
    /// The playback that ``rooms`` is about.
    private var selection: SiloRemoteSnapshot.Selection?
    /// A Stop everywhere that has not finished.
    private(set) var stopping: SiloRemoteOperation?
    /// How long the server may keep refusing it.
    @ObservationIgnored private var stopsUntil = ContinuousClock.now
    /// The last move this device asked for, to follow playback to its room.
    @ObservationIgnored private var handover: SiloRemoteOperation?
    private(set) var transport: Transport?
    private(set) var invite: SiloRemoteCommand?
    private(set) var joining: SiloRemoteCommand?
    private(set) var failure: SiloRemoteFailure?
    #if os(iOS)
    /// The devices this one no longer asks its viewer about.
    private(set) var permissions: [SiloRemotePermission] = []
    @ObservationIgnored private var permissionScope = ""
    /// Internal for tests.
    @ObservationIgnored var savedPermissions = SiloRemotePermissions()
    @ObservationIgnored var openPicker: (String) -> Void = { SiloRemotePickerPresenter.present(session: $0) }
    /// The server can start a title on a screen that only has the app open.
    private var canLaunch = false
    #endif
    /// Another device was asked to play something, and has not said yet
    /// whether it does.
    private var asking: Launch?
    private var queuedTransport: [Transport] = []
    /// A room has been joining long enough to say so outside the picker.
    private var showsProgress = false
    /// This screen closed its player to follow the group to another episode.
    private var awaitedNext: String?
    private var panels = Set<UUID>()
    /// A player closed here for others. The server waits to hear of that, or
    /// may still bring the playback back.
    private var isAwaited = false
    /// Until when a move that fails brings its playback back.
    @ObservationIgnored private var restorableUntil = ContinuousClock.now

    @ObservationIgnored private weak var router: AppRouter?
    @ObservationIgnored private weak var player: PlayerViewModel?
    @ObservationIgnored private var playerOwner: CredentialOwnerSnapshot?
    @ObservationIgnored private weak var audio: AudioPlaybackStore?
    @ObservationIgnored private var api: SiloRemoteAPI?
    @ObservationIgnored private var generation = UUID()
    /// Polls for ``profile`` until ``end()``. The app may leave the screen
    /// before every room has changed.
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var profile: UUID?
    /// Counts the times the app came to the screen, for one that leaves late.
    @ObservationIgnored private var visit = 0
    @ObservationIgnored private var lingering: Task<Void, Never>?
    /// How long it goes on without its viewer. Internal for tests.
    @ObservationIgnored var longestLinger = Duration.seconds(90)
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid
    /// What was still wanted when the system stopped the app, or went wrong
    /// while it was off the screen.
    @ObservationIgnored private var kept: Kept?
    @ObservationIgnored private var owesProblems = false
    @ObservationIgnored private var owesTransportFailure = false
    /// Why a title did not start on another phone, if nobody saw it yet.
    @ObservationIgnored private var owedLaunchFailure: String?
    /// The message on screen that says so. It counts as seen once it is gone.
    @ObservationIgnored private var launchFailure: UUID?
    @ObservationIgnored private var poll: Task<SiloRemoteSnapshot, Error>?
    /// When ``poll`` went out, if the server answers it at once.
    @ObservationIgnored private var shortPollSent: ContinuousClock.Instant?
    /// The next one goes out as soon as that is back.
    @ObservationIgnored private var pollsAgain = false
    @ObservationIgnored private var handlers: [String: Task<Void, Never>] = [:]
    /// The changes of channel this screen is carrying out for every room.
    @ObservationIgnored private var changing: Set<String> = []
    @ObservationIgnored private var receipts: [SiloRemoteResponse] = []
    @ObservationIgnored private var withheldFailure: String?
    @ObservationIgnored private var accepted: String?
    /// The operation that may restore this screen because it yielded to it.
    /// Pressing Next again replaces an unfinished restore with another under
    /// the same operation, so this lasts until its commands are gone.
    @ObservationIgnored var yielded: (operation: String, restoring: Bool)?
    /// When Remote last closed a player here, which takes a moment to leave.
    @ObservationIgnored private var closedAt: ContinuousClock.Instant?
    /// The unfinished players on their way out, each holding a stream. Ends
    /// once all have closed, with the time until when one whose stop got no
    /// answer may keep its stream.
    @ObservationIgnored private var releasing: Task<ContinuousClock.Instant, Never>?
    /// All internal for tests.
    @ObservationIgnored var confirmStop: (PlayerViewModel, String) async -> Bool = { await $0.remoteStopConfirmed(sessionId: $1) }
    @ObservationIgnored var waitForRelease: (PlayerViewModel) async -> Bool = { await $0.waitForRemoteRelease() }
    @ObservationIgnored var longestRelease = Duration.seconds(30)
    /// The start taken back while its player was still loading. If the server
    /// saw its stream begin, a stop for that follows.
    @ObservationIgnored private var withdrawn: Task<Bool, Never>?
    @ObservationIgnored private var applyingTransport = false
    /// The operation of the last group seek this screen ran.
    @ObservationIgnored private var performedSeek: String?
    @ObservationIgnored private var presentation: UUID?
    @ObservationIgnored private var mountedStart: SiloRemoteStart?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var inviteTimeout: Task<Void, Never>?
    @ObservationIgnored private var progressDelay: Task<Void, Never>?
    /// Room changes and saved group edits on their way, by operation.
    @ObservationIgnored private var sent: [String: SiloRemoteOperation] = [:]
    @ObservationIgnored private var roomsRetry: Task<Void, Never>?
    /// The operations in the last snapshot that had not finished.
    @ObservationIgnored private var underWay: Set<String> = []
    /// The roster from before a move. Nothing plays while one screen closes
    /// and the next opens.
    @ObservationIgnored private var lastPlaying: SiloRemoteSnapshot?
    @ObservationIgnored private var failureExpiry: Task<Void, Never>?
    @ObservationIgnored private var followingExpiry: Task<Void, Never>?
    @ObservationIgnored private var preparePresentation: () -> Void = {}
    @ObservationIgnored var screen = SiloRemoteScreen()
    #if os(iOS)
    /// Only then may this phone take playback, and does anyone read a message.
    /// Under Control Center and the like both wait.
    @ObservationIgnored var sceneIsActive = false {
        didSet {
            guard sceneIsActive != oldValue else { return }
            if sceneIsActive {
                isInBackground = false
                reportOwedProblems()
            } else {
                keepUnreadProblems()
            }
        }
    }
    /// Since it was locked or left, until its scene is active again.
    @ObservationIgnored private var isInBackground = false
    /// How long a command waits for the viewer. The server changes no rooms of
    /// the group meanwhile. Internal for tests.
    @ObservationIgnored var longestAbsence = Duration.seconds(30)
    @ObservationIgnored weak var control: SiloControlClient?
    /// The TV this phone's Remote controlled when it sent each operation that
    /// takes playback off it.
    @ObservationIgnored private var controlled: [String: String] = [:]
    #endif

    private var status: SiloRemoteStatus? {
        if let failure { return .failed(failure) }
        if awaitedNext != nil { return .joining }
        guard showsProgress else { return (asking?.device.name).map { .asking($0) } }
        return rooms.isMoving ? .moving : .joining
    }

    /// What every screen but the rooms picker shows, which has its rows for
    /// this. A player keeps its picture and controls clear.
    var rootStatus: SiloRemoteStatus? {
        panels.isEmpty && !hasPlayer ? status : nil
    }

    /// The server has Remote and this profile may use it.
    var isAvailable: Bool { snapshot != nil }

    /// Internal for tests.
    var followsAnyone: Bool { leader != nil }

    /// A player is open here or about to be.
    var hasPlayer: Bool { joining != nil || router?.presentedPlayer != nil || showsChannel }

    private var showsChannel: Bool {
        let stream = channel.stream
        return stream.channel != nil && stream.coverPresented
    }

    /// Whether a TV goes on while its scene is inactive: for its player, or for
    /// what the server still expects after one closed.
    func staysInactive(_ router: AppRouter) -> Bool {
        router.presentedPlayer != nil || channel.stream.channel != nil || isAwaited
    }

    /// The viewing on this screen, once the server lists it. Its rooms can change.
    var channelSession: String? {
        guard let local = snapshot?.local, local.channelId != nil, channel.stream.viewing?.id == local.sessionId else { return nil }
        return local.sessionId
    }

    /// The rooms picker is open.
    var showsPicker: Bool { !panels.isEmpty }

    /// The rooms picker opened for the playback of `session`, or closed.
    func panel(_ id: UUID, isVisible: Bool, session: String? = nil) {
        if isVisible {
            if panels.isEmpty {
                // The viewer opened it for something new.
                dismissFailure()
                rooms.clearProblems()
                if rooms.isSettled, let snapshot { select(in: snapshot, session: session) }
            }
            panels.insert(id)
        } else {
            panels.remove(id)
        }
    }

    #if os(iOS)
    /// The phone was locked or left the app while playback was on its way
    /// here. Nobody expects it to start making sound now. One that already
    /// played only goes on to the next episode.
    func enteredBackground() {
        isInBackground = true
        if let joining, joining.action == "start" { cancelLaunch(joining) }
    }
    #endif

    // MARK: Rooms

    /// The roster to show. While a move or a change of channel has nothing
    /// playing, the one before.
    var roster: SiloRemoteSnapshot? {
        guard rooms.isMoving || selectedTuning != nil, let snapshot, source(in: snapshot) == nil else { return snapshot }
        return lastPlaying ?? snapshot
    }

    /// The screen that leads the playback the picker is about.
    var source: SiloRemoteDevice? { roster.flatMap(source(in:)) }

    /// The rooms that are on, wanted or already playing.
    var roomsOn: Set<String> { stopping == nil ? rooms.wanted : [] }

    /// The TVs that one tap can play on: those with nothing else on.
    var availableTVs: [SiloRemoteDevice] {
        snapshot?.devices.filter { $0.isTV && ($0.isIdle || isOurs($0)) && canJoin($0) } ?? []
    }

    /// An app from before channels cannot play one.
    func canJoin(_ device: SiloRemoteDevice) -> Bool {
        source?.channelId == nil || device.channels == true || isOurs(device)
    }

    /// Whether another room's playback keeps `device` out of this one.
    func playsSomethingElse(_ device: SiloRemoteDevice) -> Bool { device.sessionId != nil && !isOurs(device) }

    /// A room that hands over in a move still counts until it is done.
    private func isOurs(_ device: SiloRemoteDevice) -> Bool {
        if rooms.playing.contains(device.id) || rooms.wanted.contains(device.id) { return true }
        guard rooms.isMoving, let lastPlaying, let source = source(in: lastPlaying) else { return false }
        return lastPlaying.participants(source).contains { $0.id == device.id }
    }

    func title(_ device: SiloRemoteDevice) -> Text {
        device.id == snapshot?.selfId ? Text(.remoteDevicesThisDevice) : Text(verbatim: device.name)
    }

    /// The rooms that play `session` together, to name on a button.
    func roomNames(playing session: String?) -> String? {
        guard let session, let snapshot, let device = snapshot.devices.first(where: { $0.sessionId == session }) else { return nil }
        let names = snapshot.participants(device).map {
            $0.id == snapshot.selfId ? AppLanguage.string(.remoteDevicesThisDevice) : $0.name
        }
        guard names.count > 2 else { return names.formatted(.list(type: .and).locale(AppLanguage.formattingLocale)) }
        return names[0] + " +" + LocaleFormat.integer(names.count - 1)
    }

    /// Whether `session` plays in several rooms. A channel is always live then.
    func isShared(_ session: String?) -> Bool {
        session != nil && snapshot?.devices.contains { $0.sessionId == session && $0.groupId != nil } == true
    }

    /// - Returns: false when the room is the last one on and stays on.
    @discardableResult
    func toggle(_ room: String) -> Bool { change { $0.toggle(room, at: Date()) } }

    @discardableResult
    func play(in rooms: Set<String>) -> Bool { change { $0.set(rooms, at: Date()) } }

    func toggleAllTVs() {
        let tvs = Set(availableTVs.map(\.id)), leader = source?.id
        _ = change { $0.setAll(tvs, leader: leader, at: Date()); return true }
    }

    private func change(_ body: (inout SiloRemoteRooms) -> Bool) -> Bool {
        guard stopping == nil, source != nil, body(&rooms) else { return false }
        dismissFailure()
        syncGroup()
        sendRooms()
        return true
    }

    /// Turns the picker to what another room plays.
    func choose(_ device: SiloRemoteDevice) {
        guard let snapshot else { return }
        rooms.reset()
        lastPlaying = nil
        handover = nil
        selection = snapshot.selection(for: device)
        trackPlayback(snapshot)
    }

    private func select(in snapshot: SiloRemoteSnapshot, session: String?) {
        let current = source(in: snapshot)
        let sources = snapshot.sources
        func plays(_ session: String?) -> SiloRemoteDevice? {
            guard let session else { return nil }
            return snapshot.devices.first { $0.sessionId == session }
        }
        guard let device = plays(session) ?? plays(snapshot.local?.sessionId) ?? current ?? sources.first else { return }
        choose(device)
    }

    private func source(in snapshot: SiloRemoteSnapshot) -> SiloRemoteDevice? {
        guard let selected = snapshot.selectedDevice(selection, preferredSession: nil) else { return nil }
        return snapshot.sources.first { $0.id == selected.id || ($0.groupId != nil && $0.groupId == selected.groupId) }
    }

    /// Follows the selected playback into `result`.
    private func trackPlayback(_ result: SiloRemoteSnapshot) {
        // Every room but one stops for a moment, and comes back.
        guard selectedTuning == nil else { return }
        let source = source(in: result)
        if let source {
            let moves = handover?.sessionId == source.sessionId
            selection = result.selection(for: source, pending: moves ? handover : stopping)
            lastPlaying = result
        }
        rooms.update(playing: Set(source.map(result.participants)?.map(\.id) ?? []),
                     reachable: Set(result.devices.map(\.id)))
    }

    /// Sends what the wanted rooms still need. Whatever is held back or
    /// refused goes out with a later snapshot, or in a second.
    private func sendRooms() {
        if let api, stopping == nil, selectedTuning == nil, let snapshot, let source = source(in: snapshot) {
            for (id, change) in rooms.next() {
                let request = SiloRemoteOperation(
                    id: id, action: change.action.rawValue, sourceId: source.id, sessionId: source.sessionId,
                    targetIds: snapshot.devices.map(\.id).filter(change.rooms.contains))
                sent[id] = request
                if change.action == .move { handover = request }
                #if os(iOS)
                let leaving = change.action == .move ? [source] : change.action == .remove
                    ? snapshot.devices.filter { change.rooms.contains($0.id) } : []
                controlled[id] = leaving.lazy.compactMap(\.sessionId).compactMap { self.control?.engage(playing: $0) }.first
                #endif
                submit(request, via: api)
            }
        }
        trackProgress()
    }

    private func trackProgress() {
        guard !rooms.joining.isEmpty else {
            progressDelay?.cancel()
            progressDelay = nil
            showsProgress = false
            return
        }
        guard progressDelay == nil else { return }
        progressDelay = Task {
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { showsProgress = true }
        }
    }

    private func finishRooms(_ operation: SiloRemoteSnapshot.Operation, _ change: SiloRemoteRooms.Change,
                             in result: SiloRemoteSnapshot) {
        let before = rooms.problems
        let reason = SiloRemoteRooms.Problem(reason: operation.reason)
        let problem = reason == .didNotStart && change.action == .remove ? .failed : reason
        rooms.finished(operation.id, problem: problem) { room in
            guard operation.reason == "cancelled", let device = result.devices.first(where: { $0.id == room }) else { return false }
            return operation.skipped?.contains(device.name) != true
        }
        sent[operation.id] = nil
        reportProblems(since: before)
        #if os(iOS)
        if let left = controlled.removeValue(forKey: operation.id), operation.status == "completed", let control {
            let next = change.action == .move ? result.devices.first { change.rooms.contains($0.id) } : source(in: result)
            if let next, next.sessionId != nil { Task { await control.follow(next, from: left) } }
        }
        #endif
    }

    /// The picker says it in the row. With the picker closed it takes a
    /// message, which names the rooms.
    private func reportProblems(since before: [String: SiloRemoteRooms.Problem]) {
        guard isWatched else {
            owesProblems = true
            return
        }
        let new = rooms.problems.filter { before[$0.key] != $0.value }
        guard let snapshot, let kind = new.values.first else { return }
        let names = snapshot.devices.filter { new[$0.id] != nil }.map(\.name)
        let message = Self.message(for: kind, names)
        if panels.isEmpty {
            report(message)
        } else {
            AccessibilityNotification.Announcement(message).post()
        }
    }

    /// Someone looks at the app and would see a message.
    private var isWatched: Bool {
        #if os(iOS)
        guard sceneIsActive else { return false }
        #endif
        return lingering == nil
    }

    /// It may go before anyone could read it, as on the way through the app
    /// switcher.
    private func keepUnreadProblems() {
        if failure != nil, !rooms.problems.isEmpty { owesProblems = true }
        if let failure, failure.id == launchFailure { owedLaunchFailure = failure.message }
    }

    private func reportOwedProblems() {
        guard isWatched, snapshot != nil else { return }
        if owesTransportFailure { reportTransportFailure() }
        if let message = owedLaunchFailure {
            owedLaunchFailure = nil
            showLaunchFailure(message)
        }
        guard owesProblems else { return }
        owesProblems = false
        reportProblems(since: [:])
    }

    static func message(for problem: SiloRemoteRooms.Problem, _ names: [String]) -> String {
        let names = names.formatted(.list(type: .and).locale(AppLanguage.formattingLocale))
        return switch problem {
        case .didNotStart: AppLanguage.string(.remoteDevicesSkipped(names))
        case .declined: AppLanguage.string(.remoteDevicesDeclined(names))
        case .unsupported: AppLanguage.string(.remoteDevicesUnsupported(names))
        case .noStreams: AppLanguage.string(.remoteDevicesLimit)
        case .noChannel: AppLanguage.string(.tvPlayerChannelGoneTitle)
        case .failed: AppLanguage.string(.remoteDevicesFailed)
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
        if panels.isEmpty, showsChannel {
            channel.stream.notice = LiveTVMessage(title: LocalizedStringResource(String.LocalizationValue(message)))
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

    // MARK: Session

    /// Runs while the app is on screen. A room change that is still under way
    /// goes on after that, and the next run for the same profile takes it up.
    func run(router: AppRouter, audio: AudioPlaybackStore, prepare: @escaping () -> Void) async {
        visit += 1
        if lingering == nil { end() }
        let current = visit
        guard await client.http.waitForRequestDispatchOpen(),
              let owner = await client.tokenStore.captureOrdinaryRequestAuth(),
              let selection = await client.tokenStore.profileSelectionGeneration(matchingIdentityOf: owner),
              !Task.isCancelled, current == visit else { return }
        if lingering == nil || profile != selection {
            end()
            begin(owner: owner, profile: selection)
        }
        stopLingering()
        self.router = router
        self.audio = audio
        preparePresentation = prepare
        reportOwedProblems()
        guard let session else { return }
        await withTaskCancellationHandler {
            await session.value
        } onCancel: {
            Task { await self.leaveScreen(current) }
        }
    }

    private func begin(owner: CapturedOrdinaryRequestAuth, profile: UUID) {
        self.profile = profile
        #if os(iOS)
        permissionScope = [owner.account.serverId, owner.account.localAccountId ?? "", owner.profileId ?? ""].joined(separator: "/")
        permissions = savedPermissions.load(for: permissionScope)
        #endif
        if let kept, kept.profile == profile, kept.at.duration(to: .now) < .seconds(300) {
            rooms = kept.rooms
            rooms.resume(at: Date())
            selection = kept.selection
            handover = kept.handover
            asking = kept.asking
            owedLaunchFailure = kept.launchFailure
            owesProblems = !rooms.problems.isEmpty
            // Any that ended in the meantime is not in the first snapshot.
            underWay = Set(rooms.changes.keys)
            if let asking { underWay.insert(asking.request.id) }
        }
        kept = nil
        let epoch = generation
        session = Task {
            await poll(owner: owner, profile: profile, epoch: epoch)
            if epoch == generation { suspend() }
        }
    }

    /// The app left the screen, for another one or the lock screen. Or the
    /// viewer left the profile, which takes its wishes along.
    private func leaveScreen(_ left: Int) async {
        let isSameProfile = if let profile { await client.tokenStore.isCurrentProfileSelection(profile) } else { false }
        guard left == visit else { return }
        guard isSameProfile else { return end() }
        sayChannelLeft()
        keepUnreadProblems()
        guard isChangingRooms else { return suspend() }
        background = UIApplication.shared.beginBackgroundTask(withName: "SiloRemoteRooms") { [weak self] in
            MainActor.assumeIsolated { self?.suspend() }
        }
        lingering = Task {
            try? await Task.sleep(for: longestLinger)
            if !Task.isCancelled { suspend() }
        }
    }

    private var isChangingRooms: Bool { !rooms.isSettled || stopping != nil || asking != nil || tuning != nil }

    /// A channel that goes on as sound has left the list with the app, and
    /// nobody is to wait until the server notices.
    private func sayChannelLeft() {
        guard let api, channel.report(for: api.owner) != nil else { return }
        var request = SiloRemoteSync()
        request.features = SiloRemoteSync.features(channels: true)
        request.revision = snapshot?.revision ?? 0
        let task = UIApplication.shared.beginBackgroundTask(withName: "SiloRemoteChannel")
        Task { [request] in
            _ = try? await api.send("sync", request)
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// Done, or out of time. The rest waits for the app to come back.
    private func suspend() {
        if let profile, !rooms.isSettled || owesProblems || asking != nil || owedLaunchFailure != nil {
            kept = Kept(profile: profile, rooms: rooms, selection: selection, handover: handover,
                        asking: asking, launchFailure: owedLaunchFailure, at: .now)
        }
        end()
    }

    private func stopLingering() {
        lingering?.cancel()
        lingering = nil
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private struct Kept {
        let profile: UUID
        let rooms: SiloRemoteRooms
        let selection: SiloRemoteSnapshot.Selection?
        let handover: SiloRemoteOperation?
        let asking: Launch?
        let launchFailure: String?
        let at: ContinuousClock.Instant
    }

    private func poll(owner: CapturedOrdinaryRequestAuth, profile selection: UUID, epoch: UUID) async {
        var retry = 1
        var idlePolls = 0
        // A few quick trips first: the fastest tells the server's clock best.
        briskUntil = .now + .seconds(1.5)
        let service = SiloRemoteAPI(owner: owner, selection: selection, client: client)
        pacer = Task { [weak self] in
            while !Task.isCancelled, let pause = self?.pace() { try? await Task.sleep(for: pause, tolerance: .milliseconds(5)) }
            // Nobody looks at the limit from here on.
            self?.player?.limitReadAhead(to: nil)
        }
        while !Task.isCancelled, epoch == generation {
            do {
                if api == nil {
                    let capabilities = try await client.playbackCapabilities(auth: owner)
                    guard epoch == generation, !Task.isCancelled, capabilities.allowed,
                          ["remote_devices_v1", "playback_move_v1", "playback_group_v1"].allSatisfy(capabilities.features.contains)
                    else { return }
                    datesPositions = capabilities.features.contains("remote_sample_time_v1")
                    takesChannels = capabilities.features.contains("remote_channels_v1")
                    if takesChannels { channel.observe() }
                    #if os(iOS)
                    canLaunch = capabilities.features.contains("playback_launch_v1")
                    #endif
                    api = service
                }
                let isBrisk = ContinuousClock.now < briskUntil || clock.isStale(at: SiloRemoteClock.now)
                var request = playerOwner?.matches(owner) == true ? report() : channelReport(owner) ?? SiloRemoteSync()
                request.features = SiloRemoteSync.features(channels: takesChannels)
                request.revision = snapshot?.revision ?? 0
                request.waitMs = snapshot == nil || isBrisk ? 0 : transportSource?.groupId == nil ? 10_000 : 5_000
                let started = ContinuousClock.now
                let sent = SiloRemoteClock.now
                let task = Task { [request] in try await service.send("sync", request) }
                poll = task
                shortPollSent = request.waitMs == 0 ? started : nil
                pollsAgain = false
                let result = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: { task.cancel() }
                guard epoch == generation, !Task.isCancelled else { return }
                poll = nil
                shortPollSent = nil
                accept(result, sent: request.waitMs == 0 ? sent : nil)
                if lingering != nil, !isChangingRooms { return }
                retry = 1
                if pollsAgain { continue }
                if isBrisk {
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                // The server does not hold a poll while a command is unanswered,
                // or while it still sees this login's last poll as open. What
                // comes next, usually a start, must not wait for a long sleep.
                if result.revision == request.revision, started.duration(to: .now) < .milliseconds(250) {
                    idlePolls += 1
                    try await Task.sleep(for: .milliseconds(idlePolls < 20 ? 120 : 500))
                } else {
                    idlePolls = 0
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

    /// Internal for tests.
    func end() {
        generation = UUID()
        session?.cancel()
        session = nil
        stopLingering()
        if let joining, joining.channelId != nil {
            if channel.isOn(joining.playbackAttemptId) { channel.stream.stop() }
            self.joining = nil
        }
        if !changing.isEmpty { channel.abandonChange() }
        changing.removeAll()
        if let presentation, router?.presentedPlayer?.id == presentation {
            let mounted = mountedStart?.attemptId == joining?.playbackAttemptId ? player : nil
            joining = nil
            if let mounted {
                letGo(of: mounted)
                mounted.stopAndClose()
            }
            router?.presentedPlayer = nil
        }
        poll?.cancel()
        poll = nil
        shortPollSent = nil
        pollsAgain = false
        timeout?.cancel()
        inviteTimeout?.cancel()
        pacer?.cancel()
        pacer = nil
        reported = nil
        samples = SiloRemoteSamples()
        standing = nil
        joinedStandingStill = false
        cue = nil
        withdrawn = nil
        leader = nil
        line.reset()
        keepLine()
        player?.setRemoteGroupActive(false)
        clock = SiloRemoteClock()
        for task in handlers.values { task.cancel() }
        handlers.removeAll()
        receipts.removeAll()
        invite = nil
        #if os(iOS)
        permissions = []
        canLaunch = false
        #endif
        takesChannels = false
        channel.stream.share(nil)
        endRooms()
        underWay.removeAll()
        transport = nil
        queuedTransport.removeAll()
        joining = nil
        presentation = nil
        withheldFailure = nil
        accepted = nil
        yielded = nil
        awaitNext(nil)
        dismissFailure()
        owesTransportFailure = false
        isAwaited = false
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

    /// This screen as the server lists it with the channel that is on.
    private var channelSource: SiloRemoteDevice? {
        guard let device = snapshot?.local, device.channelId != nil, channel.isOn(device.sessionId),
              client.tokenStore.temporaryOwnerSnapshot == nil else { return nil }
        return device
    }

    /// Nothing while the app is off the screen, where no command could be met.
    private func channelReport(_ owner: CapturedOrdinaryRequestAuth) -> SiloRemoteSync? {
        takesChannels && lingering == nil ? channel.report(for: owner) : nil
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
        return device.id != snapshot?.selfId || transportSource != nil || channelSource != nil
    }

    /// The server runs one at a time and lets controls through while screens
    /// join.
    private func drainTransport() {
        queuedTransport.removeAll { !isCurrent($0) }
        guard let api, transport == nil, !queuedTransport.isEmpty, stopping == nil else { return }
        let next = queuedTransport.removeFirst()
        transport = next
        submit(next.request, via: api)
    }

    /// What waits for the player that was here. Controls for other rooms stay.
    private func dropOwnTransport() {
        queuedTransport.removeAll { $0.request.sourceId == snapshot?.selfId }
    }

    private func enqueue(_ request: SiloRemoteOperation, group: String?) {
        advanceSeeks()
        owesTransportFailure = false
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
        shareChannel()
        if let device = transportSource {
            // Rooms play together at normal speed. One that joins aims for
            // where this screen will be, so that starts now.
            let awaitsOthers = device.id == source?.id && !rooms.joining.isEmpty
            if awaitsOthers, device.groupId == nil, player?.effectivePlaybackSpeed != 1 { hurry() }
            player?.setRemoteGroupActive(device.groupId != nil || awaitsOthers)
        } else if snapshot?.local?.groupId == nil {
            player?.setRemoteGroupActive(false)
        }
    }

    /// A channel has no position to keep in step. Play and Pause are all that
    /// its rooms share.
    private func shareChannel() {
        let stream = channel.stream
        guard channelSource?.groupId != nil else {
            if stream.isShared { stream.share(nil) }
            return
        }
        guard !stream.isShared else { return }
        stream.share { [weak self] plays in
            guard let self, let device = channelSource else { return }
            enqueue(SiloRemoteOperation(action: plays ? "play" : "pause", sourceId: device.id, sessionId: device.sessionId),
                    group: device.groupId)
        }
    }

    func attach(_ model: PlayerViewModel, start: SiloRemoteStart?) {
        if player !== model {
            player?.setRemoteGroupActive(false)
            dropOwnTransport()
        }
        player = model
        playerOwner = client.tokenStore.ownerSnapshot
        mountedStart = start
        syncGroup()
        model.notifyRemoteSeek = { [weak self] in self?.reportNow() }
        model.followsGroup = { [weak self, weak model] in
            guard let self, let model, self.player === model else { return false }
            if self.cue != nil { return true }
            guard let own = self.transportSource else { return false }
            return own.groupId != nil && own.leader != true
        }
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
        reportNow()
    }

    func detach(_ model: PlayerViewModel) {
        guard player === model else { return }
        dropOwnTransport()
        player = nil
        playerOwner = nil
        mountedStart = nil
        model.setRemoteGroupActive(false)
        model.pendingGroupPlayIntent = nil
        model.pendingGroupSeek = nil
        model.notifyRemoteSeek = nil
        model.followsGroup = nil
        model.sendGroupTransport = nil
        if let joining { failLaunch(joining, closing: model) }
        reportNow()
    }

    func playerChanged(_ model: PlayerViewModel) {
        guard player === model else { return }
        syncGroup()
        drainTransport()
        settleHeldSeek()
        reportNow()
        guard let joining, mountedStart?.attemptId == joining.playbackAttemptId else { return }
        if model.error != nil {
            cancelLaunch(joining)
            report(AppLanguage.string(.remoteDevicesFailed))
        } else if model.remoteSessionReady, model.currentRemoteContentId == joining.contentId {
            // A cued start goes on once it plays, in step with the others.
            if cue?.command == joining.id {
                hurry()
            } else {
                finishLaunch(joining, session: model.currentRemoteSessionId)
            }
        }
    }

    /// A play, pause or seek, Stop everywhere, or a saved group's edit.
    func perform(_ action: String, from device: SiloRemoteDevice? = nil, targets: [String]? = nil,
                 position: Double? = nil, name: String? = nil, groupId: String? = nil) {
        guard let api, targets?.isEmpty != true else { return }
        let request = SiloRemoteOperation(action: action, sourceId: device?.id, sessionId: device?.sessionId,
                                          targetIds: targets, position: position, name: name, groupId: groupId)
        dismissFailure()
        switch action {
        case "play", "pause", "seek":
            enqueue(request, group: device?.groupId)
            return
        case "stop_all":
            // It also cancels every screen that is still joining.
            guard stopping == nil else { return }
            clearRooms()
            if selectedTuning != nil { dropTuning() }
            stopping = request
            stopsUntil = .now + .seconds(90)
            // They still play this, not something else.
            if let snapshot { trackPlayback(snapshot) }
        default:
            sent[request.id] = request
        }
        submit(request, via: api)
    }

    #if os(iOS)
    /// Phones and tablets that have the app open and play nothing.
    var launchTargets: [SiloRemoteDevice] {
        guard canLaunch, let snapshot else { return [] }
        return snapshot.devices.filter { $0.isIdle && $0.groupId == nil && !$0.isTV && $0.id != snapshot.selfId }
    }

    /// Those that take a channel.
    var channelTargets: [SiloRemoteDevice] { takesChannels ? launchTargets.filter { $0.channels == true } : [] }

    /// Starts `channel` on a phone or tablet, as ``launch(_:on:)`` does a title.
    func launch(_ channel: LiveTVChannel, on device: SiloRemoteDevice) {
        guard let api, takesChannels else { return }
        let request = SiloRemoteOperation(action: "launch", targetIds: [device.id], channelId: channel.id)
        dismissFailure()
        owedLaunchFailure = nil
        asking = (request, device, isTaken: false)
        submit(request, via: api)
    }

    /// Starts `title` on a phone or tablet that has the app open. Whoever
    /// holds it is asked first.
    func launch(_ title: SiloControlPlaybackRequest, on device: SiloRemoteDevice) {
        guard let api, let file = title.fileId else { return }
        func track(_ index: Int?, _ kind: String) -> String? {
            index.flatMap { $0 >= 0 ? "file:\(file):\(kind):\($0)" : nil }
        }
        var request = SiloRemoteOperation(
            action: "launch", targetIds: [device.id], position: title.startFromBeginning ? 0 : title.resumePosition ?? 0,
            contentId: title.contentId, fileId: String(file), audioTrackId: track(title.audioTrackIndex, "audio"),
            subtitlesOff: title.subtitleTrackIndex.flatMap { $0 < 0 ? true : nil }
        )
        dismissFailure()
        owedLaunchFailure = nil
        asking = (request, device, isTaken: false)
        let epoch = generation
        Task {
            // The film page counts subtitles by their stream in the file.
            let numbered = try? await SiloControlClient.rokuPlayback(title) {}
            guard epoch == generation, asking?.request.id == request.id else { return }
            request.subtitleTrackId = track(numbered?.subtitleTrackIndex, "subtitle")
            submit(request, via: api)
        }
    }

    /// The next request of that device is put to the viewer again.
    func askAgain(_ permission: SiloRemotePermission) {
        remember(permissions.filter { $0.id != permission.id })
    }

    private func remember(_ next: [SiloRemotePermission]) {
        permissions = next
        savedPermissions.save(next, for: permissionScope)
    }
    #endif

    /// The viewer may have locked this phone meanwhile, and hears of it on
    /// their return.
    private func reportLaunchFailure(_ problem: SiloRemoteRooms.Problem, on device: SiloRemoteDevice) {
        let message = Self.message(for: problem, [device.name])
        if isWatched { showLaunchFailure(message) } else { owedLaunchFailure = message }
    }

    private func showLaunchFailure(_ message: String) {
        report(message)
        launchFailure = failure?.id
    }

    private func finishLaunching(_ launch: Launch, _ operation: SiloRemoteSnapshot.Operation,
                                 in result: SiloRemoteSnapshot) {
        asking = nil
        if operation.status == "failed" {
            guard operation.reason != "cancelled" else { return }
            // Nothing here shows the phone that was asked, so it is named.
            return reportLaunchFailure(.init(reason: operation.reason), on: launch.device)
        }
        #if os(iOS)
        // It plays, so this phone can control it from here on, unless the other
        // one went on to something else.
        guard isWatched, !hasPlayer, panels.isEmpty, rooms.isSettled,
              let device = result.devices.first(where: { $0.id == launch.device.id }),
              device.contentId == launch.request.contentId, device.channelId == launch.request.channelId,
              let session = device.sessionId else { return }
        openPicker(session)
        #endif
    }

    // MARK: Changing channel

    /// How long quick steps wait for the next one. Every change is dark for a
    /// while in every room.
    private static let tuningSettle = Duration.milliseconds(400)

    /// Changes the channel in every room that plays with `session`.
    /// `continues`: the caller's last change is the one that is under way.
    /// - Returns: false when it plays by itself, and its own remote can do that.
    func tuneRooms(playing session: String?, to channel: LiveTVChannel, continues: Bool = false) -> Bool {
        guard takesChannels, let snapshot else { return false }
        let device = session.flatMap { session in snapshot.devices.first { $0.sessionId == session } }
        // Meanwhile a room has no session, or one the server has yet to hear of.
        if let tuning, device.map(tuning.concerns) ?? continues,
           let source = snapshot.devices.first(where: { $0.id == tuning.source }) {
            tune(channel, from: source)
            return true
        }
        guard let device, device.channelId != nil, device.groupId != nil else { return false }
        tune(channel, from: device)
        return true
    }

    /// `source` changes first, and the other rooms join it on what it plays then.
    func tune(_ next: LiveTVChannel, from source: SiloRemoteDevice) {
        // This screen, if it is one of them: it then changes in place, and the
        // picker over its player stays. The others stop and start again.
        let own = snapshot?.participants(source).first { $0.id == snapshot?.selfId }
        let source = own ?? source
        let rooms = snapshot?.participants(source) ?? [source]
        let earlier = tuning.flatMap { $0.concerns(source) ? $0 : nil }
        guard takesChannels, stopping == nil, let session = earlier?.session ?? source.sessionId else { return }
        dismissFailure()
        // Another playback's change goes its own way.
        if let tuning, earlier == nil, tuning.request == nil { sendTuning(tuning.id) }
        let change = Tuning(
            channel: next, rooms: Set(rooms.map(\.id)).union(earlier?.rooms ?? []),
            viewings: Set(rooms.compactMap(\.sessionId)).union(earlier?.viewings ?? []),
            channels: (earlier?.channels ?? []).union([next.id]), source: earlier?.source ?? source.id, session: session
        )
        tuning = change
        // The picker goes on with that screen. Any other room can have gone to
        // something else by the time it is done.
        if selectedTuning != nil, let snapshot, let source = snapshot.devices.first(where: { $0.id == change.source }) {
            selection = snapshot.selection(for: source)
        }
        tuningStep?.cancel()
        tuningStep = Task {
            try? await Task.sleep(for: Self.tuningSettle)
            if !Task.isCancelled { sendTuning(change.id) }
        }
    }

    private func sendTuning(_ id: UUID) {
        guard let api, var change = tuning, change.id == id else { return }
        let request = SiloRemoteOperation(action: "tune", sourceId: change.source, sessionId: change.session,
                                          channelId: change.channel.id)
        change.request = request
        tuning = change
        submit(request, via: api)
    }

    /// The source gets a new viewing with each channel, and that is the one to
    /// name next. Once it plays something else, nothing is left to change.
    private func followTuning(_ result: SiloRemoteSnapshot) {
        guard var change = tuning, let source = result.devices.first(where: { $0.id == change.source }) else { return }
        guard change.concerns(source) else { return dropTuning() }
        guard let session = source.sessionId else { return }
        change.viewings.insert(session)
        change.session = session
        tuning = change
    }

    /// The rooms were busy, or the source just got its new session.
    private func refuseTuning(_ error: Error) {
        guard let change = tuning else { return }
        guard Self.isConflict(error), ContinuousClock.now < change.until else {
            return endTuning(problem: Self.isMissing(error) ? .noChannel : .failed)
        }
        tuningStep = Task {
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { sendTuning(change.id) }
        }
    }

    private func dropTuning() {
        tuningStep?.cancel()
        tuning = nil
    }

    private func endTuning(problem: SiloRemoteRooms.Problem?, names: [String] = []) {
        dropTuning()
        if let snapshot { trackPlayback(snapshot) }
        guard let problem else { return }
        // Moving playback is no way out here, as it is when a room is added.
        let message = problem == .noStreams ? AppLanguage.string(.tvLiveRefusedLimitTitle) : Self.message(for: problem, names)
        // Told on the viewer's return, like a launch that failed.
        if isWatched { report(message) } else { owedLaunchFailure = message }
    }

    private func finishTuning(_ operation: SiloRemoteSnapshot.Operation) {
        let names = operation.skipped ?? []
        guard operation.status == "failed" else {
            // The rooms that could not come along.
            return endTuning(problem: names.isEmpty ? nil : .didNotStart, names: names)
        }
        let problem = SiloRemoteRooms.Problem(reason: operation.reason)
        endTuning(problem: operation.reason == "cancelled" ? nil : problem == .didNotStart ? .failed : problem)
    }

    private func clearRooms() {
        roomsRetry?.cancel()
        rooms.reset()
        sent.removeAll()
        #if os(iOS)
        controlled.removeAll()
        #endif
        trackProgress()
    }

    private func endRooms() {
        clearRooms()
        dropTuning()
        stopping = nil
        asking = nil
        owedLaunchFailure = nil
        handover = nil
        selection = nil
        lastPlaying = nil
        owesProblems = false
    }

    private func submit(_ request: SiloRemoteOperation, via api: SiloRemoteAPI) {
        let epoch = generation
        Task {
            do {
                let sent = SiloRemoteClock.now
                let result = try await api.send("operations", request)
                guard epoch == generation else { return }
                rooms.taken(request.id)
                accept(result, sent: sent)
                reportNow()
            } catch {
                guard epoch == generation else { return }
                if let refused = transport, refused.request.id == request.id {
                    transport = nil
                    // Whatever else was asked of that playback goes with it.
                    queuedTransport.removeAll {
                        $0.request.sourceId == request.sourceId || $0.group != nil && $0.group == refused.group
                    }
                    settleHeldSeek()
                    // A move that is past its offer has no use for it.
                    if !rooms.isMoving { reportTransportFailure() }
                    drainTransport()
                } else if stopping?.id == request.id {
                    if Self.isConflict(error), ContinuousClock.now < stopsUntil { return stopAgain(request) }
                    stopping = nil
                    report(AppLanguage.string(.remoteDevicesFailed))
                } else if rooms.changes[request.id] != nil {
                    refuseRooms(request, error)
                } else if tuning?.request?.id == request.id {
                    refuseTuning(error)
                } else if let asking, asking.request.id == request.id {
                    self.asking = nil
                    reportLaunchFailure(.didNotStart, on: asking.device)
                } else if sent.removeValue(forKey: request.id) != nil {
                    report(AppLanguage.string(.remoteDevicesFailed))
                } else {
                    return
                }
                reportNow()
            }
        }
    }

    /// Between a move's two rooms nothing plays that the server could stop.
    /// The room that takes over, or the old one if that fails, stops then.
    private func stopAgain(_ refused: SiloRemoteOperation) {
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard stopping?.id == refused.id, let api, let snapshot else { return }
                if let source = source(in: snapshot) {
                    let request = SiloRemoteOperation(action: refused.action, sourceId: source.id, sessionId: source.sessionId)
                    stopping = request
                    return submit(request, via: api)
                }
                guard ContinuousClock.now < stopsUntil,
                      snapshot.operations.contains(where: { $0.action == "move" && $0.status == "pending" }) else {
                    // Nothing plays any more.
                    stopping = nil
                    return
                }
            }
        }
    }

    private func refuseRooms(_ request: SiloRemoteOperation, _ error: Error) {
        let before = rooms.problems
        rooms.refused(request.id, conflict: Self.isConflict(error), at: Date())
        sent[request.id] = nil
        #if os(iOS)
        controlled[request.id] = nil
        #endif
        reportProblems(since: before)
        trackProgress()
        // The next snapshot asks again. Nothing may change to bring one.
        roomsRetry?.cancel()
        roomsRetry = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { sendRooms() }
        }
    }

    private static func isConflict(_ error: Error) -> Bool { status(of: error) == 409 }

    private static func isMissing(_ error: Error) -> Bool { status(of: error) == 404 }

    private static func status(of error: Error) -> Int? {
        switch error {
        case APIv2Error.problem(let problem): problem.status
        case APIv2Error.httpStatus(let status), APIError.httpError(statusCode: let status): status
        default: nil
        }
    }

    /// Only where the control is still on screen.
    private func reportTransportFailure() {
        guard isWatched else {
            owesTransportFailure = true
            return
        }
        owesTransportFailure = false
        guard !panels.isEmpty || router?.presentedPlayer != nil else { return }
        report(AppLanguage.string(.remoteDevicesFailed))
    }

    private func finish(_ operation: SiloRemoteSnapshot.Operation, in result: SiloRemoteSnapshot) {
        let failed = operation.status == "failed"
        guard failed || operation.status == "completed" else { return }
        if failed, operation.id == handover?.id { handover = nil }
        if operation.id == transport?.request.id {
            transport = nil
            if failed, operation.reason != "cancelled" { reportTransportFailure() }
        } else if operation.id == stopping?.id {
            stopping = nil
            if failed, operation.reason != "cancelled" { report(AppLanguage.string(.remoteDevicesFailed)) }
        } else if let change = rooms.changes[operation.id] {
            finishRooms(operation, change, in: result)
        } else if operation.id == tuning?.request?.id {
            finishTuning(operation)
        } else if let asking, asking.request.id == operation.id {
            finishLaunching(asking, operation, in: result)
        } else if sent.removeValue(forKey: operation.id) != nil, failed {
            report(AppLanguage.string(.remoteDevicesFailed))
        }
    }

    /// The server lists an operation for a while after it ended. A device
    /// that slept through that would wait for it forever.
    private func forgetOperations(missingFrom result: SiloRemoteSnapshot) {
        if result.operations.contains(where: { $0.id == asking?.request.id }) { asking?.isTaken = true }
        for id in underWay.subtracting(result.operations.map(\.id)) {
            // A launch the server never showed may not have reached it.
            let isLost = id == asking?.request.id && asking?.isTaken == false
            finish(.init(id: id, action: "", status: "failed", reason: isLost ? "timeout" : "cancelled"), in: result)
        }
        underWay = Set(result.operations.filter { $0.status == "pending" }.map(\.id))
    }

    /// Shows that this screen is on its way to the group's next episode,
    /// from its player closing until the new one opens.
    private func awaitNext(_ operation: String?) {
        followingExpiry?.cancel()
        awaitedNext = operation
        guard operation != nil else { return }
        followingExpiry = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { awaitedNext = nil }
        }
    }

    /// - Parameter sent: When it was asked for, if the server answered at once.
    private func accept(_ result: SiloRemoteSnapshot, sent: Double?) {
        if let snapshot {
            guard result.revision > snapshot.revision ||
                (result.revision == snapshot.revision && result.serverMs >= snapshot.serverMs) else { return }
            if snapshot.selfId != result.selfId {
                endRooms()
                transport = nil
                queuedTransport.removeAll()
                invite = nil
                accepted = nil
                yielded = nil
                receipts.removeAll()
            }
        }
        let received = SiloRemoteClock.now, server = Double(result.serverMs) / 1_000
        if let sent { clock.record(sent: sent, server: server, received: received) }
        // sync can be a long poll. Estimate only the return leg, never half
        // of the time the server spent waiting for something to change.
        let transit = !clock.isKnown ? 0 : min(1, max(0, received + clock.offset - server))
        advanceSeeks()
        anchor = .now - .seconds(transit)
        snapshot = result
        for operation in result.operations { rooms.taken(operation.id) }
        followTuning(result)
        trackPlayback(result)
        for operation in result.operations { finish(operation, in: result) }
        forgetOperations(missingFrom: result)
        reportOwedProblems()
        sendRooms()
        drainTransport()
        settleHeldSeek()
        syncGroup()
        shareLine(result)
        trackLeader(result)
        if let invite, !result.commands.contains(where: { $0.id == invite.id }) { self.invite = nil }
        if let joining, !result.commands.contains(where: { $0.id == joining.id }) {
            let opened = player != nil && mountedStart?.attemptId == joining.playbackAttemptId
            let release = cancelLaunch(joining)
            withdrawn = opened ? release : nil
        }
        // A newer change of channel or a Stop has replaced it. Nobody waits for
        // its answer, and what comes now says what to do with the channel.
        for id in changing where !result.commands.contains(where: { $0.id == id }) {
            changing.remove(id)
            handlers.removeValue(forKey: id)?.cancel()
        }
        if let granted = yielded, granted.restoring,
           !result.commands.contains(where: { $0.operationId == granted.operation }) { yielded = nil }
        if isAwaited, result.commands.isEmpty, ContinuousClock.now >= restorableUntil { isAwaited = false }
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
        requested(seek: true, from: device).flatMap { reached($0, on: device) } ?? position(device)
    }

    /// Where `seek` has taken `device` by now, as if it had landed at once.
    private func reached(_ seek: Transport, on device: SiloRemoteDevice) -> Double? {
        seek.reached.map { isPaused(device) ? $0.position : $0.position + $0.at.duration(to: .now) / .seconds(1) }
    }

    /// Brings pending seeks up to now. Called before their screen may turn out
    /// to play, or to stand still, from here on.
    private func advanceSeeks() {
        func advance(_ item: Transport) -> Transport {
            guard let device = snapshot?.devices.first(where: { $0.id == item.request.sourceId }),
                  let position = reached(item, on: device) else { return item }
            var item = item
            item.reached = (position, .now)
            return item
        }
        if transport?.reached != nil { transport = transport.map(advance) }
        if queuedTransport.contains(where: { $0.reached != nil }) { queuedTransport = queuedTransport.map(advance) }
    }

    // MARK: Playing in step

    private static let log = AetherPlaybackController.syncLog

    /// The server's clock, in seconds.
    private var serverNow: Double { SiloRemoteClock.now + clock.offset }

    private func hurry(for seconds: Double = 1.5) {
        stayBrisk(for: seconds)
        reportNow()
    }

    /// Tells and asks the server right away. A poll that it holds gives way.
    /// One that it answers at once already brings what others want from this
    /// screen, and on a slow connection none would ever arrive if each new one
    /// cancelled the last. Only one that seems lost is given up.
    private func reportNow() {
        if let shortPollSent, shortPollSent.duration(to: .now) < .seconds(3) {
            pollsAgain = true
        } else {
            poll?.cancel()
        }
    }

    private func stayBrisk(for seconds: Double) {
        briskUntil = max(briskUntil, .now + .seconds(seconds))
    }

    /// What to tell the others about where `player` is.
    private func sample(_ player: PlayerViewModel) -> (position: Double, at: Int64?) {
        let new = dated(player)
        guard let at = new.at else { return new }
        let told = samples.next(.init(position: new.position, at: at, isPlaying: countsAsPlaying(player)))
        return (told.position, told.at)
    }

    /// Where `player` is, and when that is by the server's clock.
    private func dated(_ player: PlayerViewModel) -> (position: Double, at: Int64?) {
        guard let reading = player.remoteReading, !player.isSeekPending else { return (max(0, player.progressReportPosition), stamp) }
        guard datesPositions, clock.isKnown else { return (max(0, reading.position), nil) }
        // The stamp is in whole milliseconds, so the position goes with that.
        let now = serverNow, at = (now * 1_000).rounded(.down)
        return (max(0, reading.position - (reading.isRolling ? now - at / 1_000 : 0)), Int64(at))
    }

    private func report() -> SiloRemoteSync {
        guard let player else { return SiloRemoteSync() }
        var sample = player.remotePlaybackSample
        if cue != nil {
            // It holds its first frame. Its start is not answered yet.
            sample.sessionId = nil
            sample.position = nil
            return sample
        }
        if sample.position != nil {
            (sample.position, sample.sampledAtMs) = self.sample(player)
            sample.paused = !countsAsPlaying(player)
            reported = (reportedValue(player), countsAsPlaying(player), .now)
        }
        return sample
    }

    private func reportedValue(_ player: PlayerViewModel) -> Double {
        let position = position(of: player)
        return countsAsPlaying(player) ? position - serverNow : position
    }

    private func position(of player: PlayerViewModel) -> Double {
        player.remoteReading?.position ?? player.progressReportPosition
    }

    /// How long the picture of `player` has not moved.
    private func standstill(of player: PlayerViewModel) -> Duration {
        let position = position(of: player)
        if let standing, abs(position - standing.position) < 0.02 { return standing.since.duration(to: .now) }
        standing = (position, .now)
        return .zero
    }

    /// What others are told. Nobody paused a player that loads, hangs or lost
    /// its sound to a call, so whoever takes its film over has to play. Only a
    /// screen on its own can hand it over. A group plays on without one in a
    /// call, whose reports can stop: the server would move it on as if it
    /// played, and pull the others back. Only a film that has ended stands
    /// still for good.
    private func countsAsPlaying(_ player: PlayerViewModel) -> Bool {
        let alone = transportSource?.groupId == nil
        return (player.isMeantToPlay || player.hasLostSound && alone) && !player.hasReachedEndOfFile
    }

    /// Says so when this screen is no longer where it told the others: a
    /// stall, a seek that took its time, or a correction.
    private func correctReport(tolerance: Double) {
        guard let player, let reported, snapshot?.commands.isEmpty == true else { return }
        // Without a reading, as in a reload, only the timeline is left. That is
        // good enough to say that playback stands still.
        let tolerance = player.remoteReading == nil ? max(tolerance, 0.25) : tolerance
        guard reported.isPlaying != countsAsPlaying(player) || abs(reportedValue(player) - reported.value) > tolerance else { return }
        let since = reported.at.duration(to: .now), stands = standstill(of: player)
        // Nobody follows it, so the usual poll will do until it moves.
        if stands >= longestLoad, transportSource?.groupId == nil { return }
        if stands < .seconds(3) {
            // Others go by it once a second report agrees.
            if since > .milliseconds(200) { hurry(for: 0.7) }
        } else if since > .milliseconds(player.isGettingReady && stands < longestLoad ? 300 : 700) {
            // Every half a second while it loads. After that just often
            // enough: they take a second of silence for playback.
            reportNow()
        }
    }

    private func trackLeader(_ result: SiloRemoteSnapshot) {
        let found: SiloRemoteDevice?
        if let cue, let joining {
            // Not in the group yet. Several rooms may play this title.
            found = result.leader(of: cue.screens, playing: joining)
                ?? result.joined(by: joining, at: cue.line + Double(result.serverMs) / 1_000)
            if let found { self.cue?.screens.formUnion(result.participants(found).map(\.id)) }
        } else if let own = transportSource, let group = own.groupId {
            // The lead can pass to this screen while it still waits on a frame.
            // It starts as the one that it waits for gets there.
            let awaited = own.leader == true && player?.isHeldForOthers == true ? leader?.id : nil
            found = result.devices.first {
                (own.leader == true ? $0.id == awaited : $0.leader == true) &&
                    $0.groupId == group && $0.fileId == own.fileId && $0.contentId == own.contentId
            }
        } else {
            found = nil
        }
        guard let found, let position = found.position else {
            if leader != nil { player?.setRemoteRate(1) }
            if leader != nil || cue == nil { line.reset() }
            leader = nil
            // Nobody to go by. The command still says where playback was.
            if let cue { line.add(cue.line, at: serverNow) }
            return
        }
        if leader?.id != found.id || leader?.session != found.sessionId || leader?.file != found.fileId {
            leader = (found.id, found.sessionId, found.fileId)
            line.reset()
            following.changedLeader()
            gapDueAt = serverNow + 5
            hurry()
        }
        if found.paused == true {
            line.reset()
        } else {
            // A leader that is loading ends that at any moment.
            if line.add(position - Double(result.serverMs) / 1_000, at: serverNow) { stayBrisk(for: 1.5) }
        }
    }

    /// One look at how this screen keeps up. Returns when to look again.
    private func pace() -> Duration {
        let rest = Duration.milliseconds(500), soon = Duration.milliseconds(60)
        player?.limitReadAhead(to: readAheadLimit)
        guard clock.isKnown, let player, playerOwner == client.tokenStore.ownerSnapshot else { return rest }
        if !countsAsPlaying(player) { standing = nil }
        if let cue, let joining, cue.command == joining.id { return paceCue(joining, player) ? soon : rest }
        guard let own = transportSource, anchor.duration(to: .now) < .seconds(15) else { return rest }
        guard own.groupId != nil else {
            // Alone, a room that joins has to know of a stall. The server does
            // not follow other speeds, which would take a report every moment.
            if player.effectivePlaybackSpeed == 1 { correctReport(tolerance: 0.25) }
            return standstill(of: player) > .zero ? .milliseconds(150) : rest
        }
        // Others follow this screen.
        guard own.leader != true || player.isHeldForOthers else {
            correctReport(tolerance: 0.01)
            return .milliseconds(150)
        }
        guard let leader, let lead = snapshot?.devices.first(where: { $0.id == leader.id }) else { return rest }
        // Only here is there someone to wait for. A Pause for the group comes
        // as a command. A leader that stands still without one, as in a call,
        // leaves this screen to play on like all the others. So does one that
        // still loads, once others follow this screen.
        if lead.paused != true, own.leader != true || line.isSteady { player.keepHold() }
        guard snapshot?.commands.isEmpty == true, transport == nil else { return soon }
        if player.isPlaying {
            joinedStandingStill = false
        } else if joinedStandingStill, lead.paused != true {
            // It paused with its leader, and goes on with it.
            player.noteViewerTransportCommand(play: true)
            player.holdRemote()
        } else {
            return rest
        }
        guard let screen = player.remoteScreen else { return soon }
        let step = following.step(line: line, screen: screen, duration: player.duration,
                                  correctsByRate: WatchPartyCorrection.correctsByRate, at: serverNow)
        perform(step, on: player)
        noteGap(player)
        // Others only show it. The leader's line is the one that counts.
        correctReport(tolerance: 0.25)
        return following.isSettled ? .milliseconds(250) : soon
    }

    /// For reading a real device's log: how well this screen keeps up.
    private func noteGap(_ player: PlayerViewModel) {
        guard let gapDueAt, serverNow >= gapDueAt, line.isSteady, let offset = line.offset,
              let reading = player.remoteReading, reading.isRolling else { return }
        self.gapDueAt = nil
        let gap = Int(((reading.position - serverNow - offset) * 1_000).rounded())
        Self.log.notice("in step gap_ms=\(gap, privacy: .public) speed=\(player.remoteScreen?.rate ?? 1, privacy: .public)")
    }

    private func perform(_ step: SiloRemoteFollowing.Step, on player: PlayerViewModel) {
        switch step {
        case .wait: return
        case .start(let position, let when): player.startRemote(at: position, in: when - serverNow)
        case .park(let position): player.parkRemote(at: position)
        case .rate(let rate):
            player.setRemoteRate(rate)
            return
        }
        gapDueAt = serverNow + 5
        hurry()
    }

    /// Holds a joining screen's first frame until the leader gets there.
    /// Returns false when there is nothing to do yet.
    private func paceCue(_ command: SiloRemoteCommand, _ player: PlayerViewModel) -> Bool {
        guard player.remoteSessionReady, player.currentRemoteContentId == command.contentId else { return false }
        let now = ContinuousClock.now
        if cue?.readyAt == nil {
            let aim = mountedStart?.aim, bitrate = player.deliveredBitrate
            // The server takes time of its own to convert a film, and near the
            // end the start is not where the aim put it.
            if let aim, player.playsOriginal, let frame = player.remoteReading?.position, frame < player.duration - 6,
               let took = aim.setup(until: frame, bitrate: bitrate, at: SiloRemoteClock.now) {
                Self.learnSetupTime(took)
            }
            cue?.readyAt = now
            following.cued(loadTime: aim?.loadTime(bitrate) ?? 0)
            player.holdRemote()
        }
        player.keepHold()
        guard player.isPlaying else {
            // A call came in, or something paused it here.
            finishLaunch(command, session: player.currentRemoteSessionId)
            return true
        }
        if following.hasStarted(at: serverNow), player.remoteReading?.isRolling == true {
            finishLaunch(command, session: player.currentRemoteSessionId)
            return true
        }
        let waited = (cue?.readyAt ?? now).duration(to: now)
        let source = snapshot?.devices.first { $0.id == leader?.id }
        if let source, source.paused == true, waited > .milliseconds(400) {
            // Nothing moves. Its frame is where they stopped.
            if let position = source.position, let reading = player.remoteReading, abs(position - reading.position) > 0.1 {
                player.parkRemote(at: position)
            }
            player.pauseRemote()
            joinedStandingStill = true
            finishLaunch(command, session: player.currentRemoteSessionId)
            return true
        }
        let screen = player.remoteScreen
        // A seek under way takes its time.
        if cue?.waitsSince == nil || leader != nil && screen?.isReady == false { cue?.waitsSince = now }
        if let screen {
            perform(following.step(line: line, screen: screen, duration: player.duration, correctsByRate: false, at: serverNow), on: player)
        }
        // Better roughly in step than stuck on a frame.
        if (cue?.waitsSince ?? now).duration(to: now) > .seconds(leader == nil ? 1.5 : longestCue) {
            player.startRemote(at: player.remoteReading?.position ?? 0, in: 0.2)
            finishLaunch(command, session: player.currentRemoteSessionId)
        }
        return true
    }

    private static let setupTimeKey = "silo.remote.setupTime"

    /// How long this device takes from a start to its first frame, apart from
    /// loading the film.
    static var setupTime: Double {
        let known = UserDefaults.standard.double(forKey: setupTimeKey)
        return known > 0 ? known : 2
    }

    private static func learnSetupTime(_ took: Double) {
        UserDefaults.standard.set(setupTime * 0.5 + min(5, max(0.5, took)) * 0.5, forKey: setupTimeKey)
    }

    /// Other screens may share this one's connection. So while they play
    /// together none reads far ahead: one with minutes in hand would keep the
    /// line from one that runs dry. For one that joins, it leaves even more.
    private func shareLine(_ result: SiloRemoteSnapshot) {
        guard let own = result.local, own.sessionId != nil else { return keepLine() }
        let others = result.participants(own).count - 1
        let addsOne = own.id == source?.id && !rooms.joining.isEmpty
        // Not for the one that joins: it needs all it can get.
        if addsOne || others > companions ?? others { leavesLineUntil = .now + joiningTime }
        companions = others
    }

    /// It plays nothing. What it plays next may be the one that joins.
    private func keepLine() {
        companions = nil
        leavesLineUntil = .now
    }

    /// In seconds. Nil reads on as usual.
    private var readAheadLimit: Double? {
        if ContinuousClock.now < leavesLineUntil { return Self.leastReadAhead }
        return (companions ?? 0) > 0 ? Self.sharedReadAhead : nil
    }

    /// A screen that joins others while they play loads ahead of them.
    private func cue(for command: SiloRemoteCommand, serverMs: Int64, screens: Set<String>) -> Cue? {
        guard command.action == "start" && command.operationAction == "add" ||
                command.action == "restore" && command.operationAction == "next",
              command.paused != true, let position = command.position, clock.isKnown else { return nil }
        return Cue(command: command.id, line: position - Double(serverMs) / 1_000, screens: screens)
    }

    private var idle: Bool { canReceive && joining == nil }

    private var canReceive: Bool {
        #if os(iOS)
        // Picture in Picture may keep sync running after the scene can show invitations.
        guard sceneIsActive else { return false }
        #endif
        return isFree
    }

    private var isFree: Bool {
        lingering == nil && router?.authState == .authenticated && router?.presentedPlayer == nil && player == nil &&
            audio?.player.hasActiveSession != true && channel.stream.channel == nil &&
            !WatchPartySession.shared.isEngaged &&
            client.tokenStore.temporaryOwnerSnapshot == nil
    }

    /// Under Control Center and the like nothing starts, and nobody could
    /// answer an invitation. A phone that could take it otherwise waits for its
    /// viewer, but leaves enough time to answer, or for the player to open.
    /// The background still refuses at once.
    /// - Returns: Whether the server still wants an answer.
    private func waitForViewer(_ command: SiloRemoteCommand, before deadline: ContinuousClock.Instant) async -> Bool {
        #if os(iOS)
        let limit = min(.now + longestAbsence, deadline - .seconds(20))
        while !sceneIsActive, !isInBackground, isFree, joining == nil, invite == nil, ContinuousClock.now < limit {
            try? await Task.sleep(for: .milliseconds(100))
            // Taken back, or replaced by a newer one.
            guard isWaiting(command, before: deadline) else { return false }
        }
        #endif
        return isWaiting(command, before: deadline)
    }

    /// The server still wants an answer to `command`.
    private func isWaiting(_ command: SiloRemoteCommand, before deadline: ContinuousClock.Instant) -> Bool {
        !Task.isCancelled && ContinuousClock.now < deadline && snapshot?.commands.contains { $0.id == command.id } == true
    }

    /// A room turned off and on again gets its next start while the player it
    /// just closed is still leaving the screen.
    private func waitForClosedPlayer() async {
        let started = ContinuousClock.now
        func isLeaving() -> Bool {
            if player != nil, router?.presentedPlayer == nil { return true }
            // One that closes while it opens is on screen without a player.
            return closedAt.map { $0.duration(to: .now) < .seconds(3) } == true && screen.isCovered(router, true)
        }
        while isLeaving(), started.duration(to: .now) < .seconds(3), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    #if os(iOS)
    func answer(_ command: SiloRemoteCommand, _ answer: SiloRemoteAnswer) {
        guard invite?.id == command.id else { return }
        invite = nil
        inviteTimeout?.cancel()
        let allowed = answer == .always || answer == .once
        if answer == .always || answer == .never, let device = command.requestedBy {
            remember(permissions.filter { $0.id != device }
                     + [.init(id: device, name: command.requestedByName ?? device, allowed: allowed)])
        }
        let ready = allowed && idle
        if ready { accepted = command.operationId }
        // The sender reads "declined" as somebody here saying no.
        deliver(.init(commandId: command.id, result: ready ? "ready" : allowed ? "failed" : "declined"))
    }
    #endif

    private func handle(_ command: SiloRemoteCommand, serverMs: Int64) {
        guard let api else { return }
        let epoch = generation
        let received = anchor
        let budget = command.expiresAtMs.map { (Double($0) - Double(serverMs)) / 1_000 } ?? 90
        let deadline = received + .seconds(max(0, min(90, budget)))
        handlers[command.id] = Task {
            if let executeAt = command.executeAtMs {
                // A timed start is handed to the player beforehand. A channel has none.
                let early = command.action == "play" && command.channelId == nil ? 0.35 : 0
                let wait = !clock.isKnown ? Double(executeAt - serverMs) / 1_000 : Double(executeAt) / 1_000 - serverNow
                if wait > early { try? await Task.sleep(for: .seconds(min(wait - early, 30)), tolerance: .zero) }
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
            var response = await apply(command, serverMs: serverMs, selection: api.selection, deadline: deadline)
            if response?.result == "failed", ["start", "restore"].contains(command.action), await failure(of: command) == nil {
                response = nil
            }
            guard epoch == generation, !Task.isCancelled else { return }
            handlers[command.id] = nil
            if let response { deliver(response) }
        }
    }

    private func apply(_ command: SiloRemoteCommand, serverMs: Int64, selection: UUID,
                       deadline: ContinuousClock.Instant) async -> SiloRemoteResponse? {
        let failed = SiloRemoteResponse(commandId: command.id, result: "failed")
        var screens = Set<String>()
        if ["offer", "start", "restore"].contains(command.action) {
            // Whom it joins shows best now. They may pause or seek before it starts.
            if let snapshot, let position = command.position, let source = snapshot.joined(by: command, at: position) {
                screens = Set(snapshot.participants(source).map(\.id))
            }
            await waitForClosedPlayer()
            // The server can have taken it back meanwhile.
            guard isWaiting(command, before: deadline) else { return nil }
        }
        if ["offer", "restore"].contains(command.action) {
            guard await waitForViewer(command, before: deadline) else { return nil }
        }
        // Another profile may be here since. Its viewer must not be asked.
        if command.action == "offer", Task.isCancelled { return nil }
        if let id = command.channelId, command.action != "offer" {
            return await applyChannel(command, channelId: id, selection: selection, deadline: deadline)
        }
        switch command.action {
        case "offer":
            guard idle, invite == nil else { return failed }
            #if os(tvOS)
            // Accepting would stop the source for a player that cannot open
            // over this page.
            guard !screen.isCovered(router, false) else { return failed }
            #else
            // Turning this device on in its own picker is the consent.
            if sent[command.operationId]?.targetIds?.contains(snapshot?.selfId ?? "") != true {
                switch permissions.first(where: { $0.id == command.requestedBy })?.allowed {
                case true?: break
                case false?: return .init(commandId: command.id, result: "declined")
                case nil:
                    invite = command
                    inviteTimeout = Task {
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        if !Task.isCancelled, invite?.id == command.id { invite = nil }
                    }
                    return nil
                }
            }
            #endif
            accepted = command.operationId
            return .init(commandId: command.id, result: "ready")
        case "start", "restore":
            // An added TV hears of it here first, and may be busy.
            let isDirect = command.action == "start" && accepted != command.operationId
            if isDirect, command.operationAction == "add" {
                guard acceptsDirectStarts, idle, invite == nil, !screen.isCovered(router, false) else {
                    return .init(commandId: command.id, result: "declined")
                }
                accepted = command.operationId
            }
            guard idle, var start = command.launch(selection: selection),
                  command.action == "start" ? accepted == command.operationId : yielded?.operation == command.operationId
            else { return failed }
            // The others may have left during a wait. Nobody has played on then,
            // and this screen starts where the command says.
            let othersPlay = screens.isEmpty || snapshot?.devices.contains {
                screens.contains($0.id) && $0.sessionId != nil && $0.contentId == command.contentId
            } == true
            let cue = othersPlay ? cue(for: command, serverMs: serverMs, screens: screens) : nil
            if let cue {
                start.paused = true
                start.aim = SiloRemoteAim(line: cue.line + clock.offset, setup: Self.setupTime,
                                          speed: BandwidthProbeScheduler.shared.freshEstimateKbps().map(Double.init))
            }
            accepted = nil
            yielded?.restoring = true
            // Leave the server time to restore the source before it gives up.
            let deadline = deadline - .seconds(5)
            joining = command
            withdrawn = nil
            self.cue = cue
            awaitNext(nil)
            preparePresentation()
            guard await waitForScreen() else {
                if joining?.id == command.id {
                    joining = nil
                    self.cue = nil
                }
                return failed
            }
            guard await client.tokenStore.isCurrentProfileSelection(selection), !Task.isCancelled,
                  joining?.id == command.id else { return nil }
            // An earlier player here may still have its stream. If that is not
            // known in time, the server says whether there is one to spare.
            _ = await releasing?.value
            guard joining?.id == command.id else { return nil }
            guard canReceive, ContinuousClock.now < deadline,
                  let id = router?.presentRemoteStart(command, start: start, position: command.position) else {
                failLaunch(command, closing: nil)
                report(AppLanguage.string(.remoteDevicesFailed))
                return nil
            }
            presentation = id
            timeout = Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, joining?.id == command.id else { return }
                cancelLaunch(command)
                report(AppLanguage.string(.remoteDevicesFailed))
            }
            return nil
        default: break
        }
        // This screen went on to the next episode by itself. Its new session
        // withdraws the command once the server hears of it.
        if command.action == "yield", command.operationAction == "next", let player,
           player.currentRemoteSessionId != command.sessionId { return nil }
        // The room was turned off while this screen still loaded. Its player
        // is closing, and the server waits to hear that the stream ended.
        if command.action == "stop", let withdrawn, player?.remoteSessionReady != true {
            guard await withdrawn.value, !Task.isCancelled else { return failed }
            self.withdrawn = nil
            return .init(commandId: command.id, result: "ended", position: command.position, sessionId: command.sessionId)
        }
        guard let player, playerOwner == client.tokenStore.ownerSnapshot,
              player.remoteSessionReady, let session = command.sessionId,
              session == player.currentRemoteSessionId else { return failed }
        if command.action == "yield" || command.action == "stop" {
            let position = player.progressReportPosition
            let outgoing = router?.presentedPlayer?.id
            closedAt = .now
            isAwaited = true
            player.stopAndClose()
            guard await confirmStop(player, session),
                  !Task.isCancelled, api?.selection == selection else { return failed }
            if let outgoing, router?.presentedPlayer?.id == outgoing { router?.presentedPlayer = nil }
            if command.action == "yield" {
                yielded = (command.operationId, false)
                // The other screen has 90 seconds to start.
                if command.operationAction == "move" { restorableUntil = .now + .seconds(100) }
                if command.operationAction == "next" { awaitNext(command.operationId) }
            }
            return .init(commandId: command.id, result: "ended", position: position, sessionId: session)
        }
        joinedStandingStill = false
        defer { hurry(for: 3) }
        let isGrouped = transportSource?.groupId != nil
        let when = Double(command.executeAtMs ?? 0) / 1_000
        var reached = player.remoteReading?.position ?? player.progressReportPosition
        do {
            switch command.action {
            case "play":
                // A replan that fails while this waits goes by it as well.
                player.noteViewerTransportCommand(play: true)
                // Every screen starts the same frame at the same instant.
                if isGrouped, when > 0, clock.isKnown, let position = command.position,
                   let started = await startTogether(position, when: when, on: player) {
                    reached = started
                } else {
                    // This Play came from the group. Everything a viewer
                    // presses in the meantime goes there.
                    applyingTransport = true
                    defer { applyingTransport = false }
                    try player.playRemote()
                }
            case "pause":
                player.pauseRemote()
                reached = player.remoteReading?.position ?? reached
            case "seek":
                guard let position = command.position, position.isFinite, position >= 0 else { return failed }
                performedSeek = command.operationId
                line.reset(planned: command.line)
                if leader != nil, player.isPlaying, clock.isKnown {
                    // A little further along, to be waiting for the leader.
                    let target = position + SiloRemoteFollowing.groupMargin(isFixed: player.remoteScreen?.isFixed == true)
                    following.parked(at: serverNow, isCached: player.remoteScreen?.hasCached(target) == true)
                    player.parkRemote(at: player.duration > 0 ? min(target, max(position, player.duration - 1)) : target)
                } else {
                    player.seekRemote(to: position)
                }
                // The engine is still on its way there, and the timeline may
                // already show a newer request.
                reached = player.duration > 0 ? min(position, player.duration) : position
            default: return failed
            }
            let at = stamp
            if let at { samples.sent(.init(position: reached, at: at, isPlaying: countsAsPlaying(player))) }
            return .init(commandId: command.id, result: "applied", position: reached, sampledAtMs: at, sessionId: session)
        } catch { return failed }
    }

    // MARK: A channel on this screen

    private func applyChannel(_ command: SiloRemoteCommand, channelId: String, selection: UUID,
                              deadline: ContinuousClock.Instant) async -> SiloRemoteResponse? {
        let failed = SiloRemoteResponse(commandId: command.id, result: "failed")
        if command.action == "start" || command.action == "restore" {
            return await startChannel(command, channelId: channelId, selection: selection, deadline: deadline)
        }
        guard let session = command.sessionId else { return failed }
        switch command.action {
        case "tune":
            guard let next = command.playbackAttemptId else { return failed }
            changing.insert(command.id)
            // Leaves the server time to hear of it.
            let (outcome, now) = await channel.change(from: session, to: channelId, as: next, until: deadline - .seconds(5)) { [weak self] in
                self?.canChangeChannel == true && self?.changing.contains(command.id) == true
            }
            guard changing.remove(command.id) != nil, outcome != .withdrawn else { return nil }
            guard case .failed(let reason) = outcome else {
                return .init(commandId: command.id, result: "started", sessionId: now)
            }
            return .init(commandId: command.id, result: "failed", sessionId: now, reason: reason)
        case "yield", "stop":
            // Nothing takes over from a screen that plays something else by now.
            if command.action == "yield", !channel.isOn(session) { return failed }
            closedAt = .now
            isAwaited = true
            guard await channel.stop(session, until: deadline), !Task.isCancelled, api?.selection == selection else { return nil }
            if command.action == "yield" {
                yielded = (command.operationId, false)
                if command.operationAction == "move" { restorableUntil = .now + .seconds(100) }
            }
            if command.operationAction == "tune" { awaitsTuneUntil = .now + .seconds(200) }
            return .init(commandId: command.id, result: "ended", sessionId: session)
        case "play", "pause":
            guard channel.isOn(session) else { return failed }
            channel.stream.apply(plays: command.action == "play")
            return .init(commandId: command.id, result: "applied", sessionId: session)
        default:
            return failed
        }
    }

    private var canChangeChannel: Bool {
        #if os(iOS)
        // As sound in the background it is no screen that could show another.
        guard !isInBackground else { return false }
        #endif
        return !WatchPartySession.shared.isEngaged && client.tokenStore.temporaryOwnerSnapshot == nil
    }

    private func startChannel(_ command: SiloRemoteCommand, channelId: String, selection: UUID,
                              deadline: ContinuousClock.Instant) async -> SiloRemoteResponse? {
        let failed = SiloRemoteResponse(commandId: command.id, result: "failed")
        if command.action == "start", accepted != command.operationId {
            // An added TV hears of it here first, and so does a room that comes
            // back from a change of channel.
            let isBack = command.operationAction == "tune" && (acceptsDirectStarts || ContinuousClock.now < awaitsTuneUntil)
            guard isBack || command.operationAction == "add" && acceptsDirectStarts else { return failed }
            guard idle, invite == nil, !screen.isCovered(router, false) else {
                // Only a room that is added is asked.
                return .init(commandId: command.id, result: isBack ? "failed" : "declined")
            }
            accepted = command.operationId
        }
        guard idle, let session = command.playbackAttemptId, UUID(uuidString: session) != nil,
              command.action == "start" ? accepted == command.operationId : yielded?.operation == command.operationId
        else { return failed }
        accepted = nil
        yielded?.restoring = true
        joining = command
        withdrawn = nil
        awaitNext(nil)
        preparePresentation()
        let isReady = await waitForScreen()
        guard joining?.id == command.id else { return nil }
        guard isReady else {
            joining = nil
            return failed
        }
        // An earlier player here may still have its stream.
        _ = await releasing?.value
        guard joining?.id == command.id, await client.tokenStore.isCurrentProfileSelection(selection),
              joining?.id == command.id else { return nil }
        // Leave the server time to restore the source before it gives up.
        let deadline = deadline - .seconds(5)
        let outcome = canReceive ? await channel.start(channelId, as: session, until: deadline) { [weak self] in
            guard let self, joining?.id == command.id else { return false }
            return channel.isOn(session) ? canChangeChannel : canReceive
        } : .failed(reason: nil)
        // Taken back meanwhile. Whoever did that has closed it.
        guard outcome != .withdrawn, joining?.id == command.id else { return nil }
        joining = nil
        guard case .failed(let reason) = outcome else {
            hurry(for: 3)
            return .init(commandId: command.id, result: "started", sessionId: session)
        }
        guard await channel.stop(session, until: deadline + .seconds(5)) else {
            withheldFailure = command.id
            return nil
        }
        report(Self.message(for: reason.map { .init(reason: $0) } ?? .failed, []))
        return .init(commandId: command.id, result: "failed", reason: reason)
    }

    /// The app left, or the server took the start back. If the server had seen
    /// it start, a stop for that viewing follows.
    private func cancelChannel(_ command: SiloRemoteCommand) -> Task<Bool, Never> {
        joining = nil
        handlers.removeValue(forKey: command.id)?.cancel()
        let epoch = generation, channel = channel, limit = longestRelease
        let release = Task { await channel.stop(command.playbackAttemptId ?? "", until: .now + limit) }
        handlers[command.id] = Task {
            let isOver = await release.value
            guard !Task.isCancelled, generation == epoch else { return }
            handlers[command.id] = nil
            guard snapshot?.commands.contains(where: { $0.id == command.id }) == true else { return }
            if isOver { deliver(.init(commandId: command.id, result: "failed")) } else { withheldFailure = command.id }
        }
        return release
    }

    /// Now by the server's clock, for a position that was just read.
    private var stamp: Int64? { datesPositions && clock.isKnown ? Int64((serverNow * 1_000).rounded(.down)) : nil }

    /// Starts `position` at `when` by the server's clock, or further along if
    /// that is over. Returns where the server should show this screen.
    private func startTogether(_ position: Double, when: Double, on player: PlayerViewModel) async -> Double? {
        func pause() -> String? {
            let request = transportSource.flatMap { requested(seek: false, from: $0) }?.request
            return request?.action == "pause" ? request?.id : nil
        }
        let earlier = pause()
        while serverNow < when - 0.1, player.remoteScreen?.isReady != true, !Task.isCancelled {
            // A viewer presses Pause here before it even starts. The group's
            // own Pause follows.
            if let pause = pause(), pause != earlier { return player.remoteReading?.position ?? player.progressReportPosition }
            try? await Task.sleep(for: .milliseconds(15))
        }
        guard let screen = player.remoteScreen, !screen.isRolling, !player.isInterrupted else { return nil }
        let offset = position - when, now = serverNow
        // Screens stop a few milliseconds apart. One that can only start the
        // frame it shows does so when that is due.
        let start = screen.isFixed ? screen.position - offset : max(when, now + screen.lead)
        if screen.isReady, start >= now + screen.lead, start < when + 1, screen.onHand.contains(start + offset) {
            player.startRemote(at: start + offset, in: start - now)
            following.started(at: start)
        } else if leader == nil {
            return nil
        } else {
            // The pacer brings it to the line the leader is about to be on.
            let target = following.cue(leader: now + offset, screen: screen)
            following.parked(at: serverNow, isCached: target.isCached)
            player.parkRemote(at: target.position)
        }
        line.reset()
        line.add(offset, at: serverNow)
        return max(0, serverNow + offset)
    }

    /// TVs say so with every sync, and phones ask their viewer first.
    private var acceptsDirectStarts: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    @discardableResult
    private func cancelLaunch(_ command: SiloRemoteCommand) -> Task<Bool, Never> {
        if command.channelId != nil { return cancelChannel(command) }
        let target = mountedStart?.attemptId == command.playbackAttemptId ? player : nil
        let id = presentation
        let release = failLaunch(command, closing: target)
        if let id, router?.presentedPlayer?.id == id {
            closedAt = .now
            target?.stopAndClose()
            router?.presentedPlayer = nil
        }
        return release
    }

    private func finishLaunch(_ command: SiloRemoteCommand, session: String?) {
        guard let session else { return }
        timeout?.cancel()
        joining = nil
        presentation = nil
        cue = nil
        let sample = player.map(sample)
        deliver(.init(commandId: command.id, result: "started", position: sample?.position, sampledAtMs: sample?.at, sessionId: session))
        hurry(for: 3)
    }

    /// Explicit failure allows restoration at the source. Finish the failed
    /// output's normal stop before the source can spend its stream slot.
    /// - Returns: Whether `model` has let go of its stream.
    @discardableResult
    private func failLaunch(_ command: SiloRemoteCommand, closing model: PlayerViewModel?) -> Task<Bool, Never> {
        timeout?.cancel()
        joining = nil
        presentation = nil
        cue = nil
        let epoch = generation
        let release = letGo(of: model)
        handlers[command.id] = Task {
            let failure = await failure(of: command)
            guard !Task.isCancelled, generation == epoch else { return }
            handlers[command.id] = nil
            guard snapshot?.commands.contains(where: { $0.id == command.id }) == true else { return }
            if let failure { deliver(failure) }
        }
        return release
    }

    /// The answer to every start or restore that failed, for whatever reason,
    /// once no player here holds a stream.
    private func failure(of command: SiloRemoteCommand) async -> SiloRemoteResponse? {
        guard let releasing, await releasing.value > .now else { return .init(commandId: command.id, result: "failed") }
        // A repeated command must not authorize restoration after an uncertain
        // stop. The server expires an unanswered start.
        withheldFailure = command.id
        return nil
    }

    /// Has the next start, and the next failure, wait for `model` to close.
    /// - Returns: Whether it has let go of its stream.
    @discardableResult
    private func letGo(of model: PlayerViewModel?) -> Task<Bool, Never> {
        let release = release(of: model), earlier = releasing
        releasing = Task {
            // The server gives up on a stream it hears nothing from.
            let own = await release.value ? ContinuousClock.now : .now + .seconds(90)
            return await max(own, earlier?.value ?? own)
        }
        return release
    }

    /// Whether the server confirms that `model` gave its stream back. False if
    /// it takes too long: the next start must not wait for that forever.
    private func release(of model: PlayerViewModel?) -> Task<Bool, Never> {
        guard let model else { return Task { true } }
        let (answers, answer) = AsyncStream<Bool>.makeStream(), wait = waitForRelease, limit = longestRelease
        Task {
            answer.yield(await wait(model))
            answer.finish()
        }
        Task {
            try? await Task.sleep(for: limit)
            answer.finish()
        }
        return Task { await answers.first { _ in true } ?? false }
    }

    private func deliver(_ response: SiloRemoteResponse) {
        guard let api else { return }
        if !receipts.contains(where: { $0.commandId == response.commandId }) {
            receipts.append(response)
            if receipts.count > 64 { receipts.removeFirst() }
        }
        let epoch = generation
        handlers[response.commandId] = Task {
            let sent = SiloRemoteClock.now
            let result = try? await api.send("responses", response)
            guard epoch == generation else { return }
            if let result { accept(result, sent: sent) }
            handlers[response.commandId] = nil
            reportNow()
        }
    }
}
#endif
