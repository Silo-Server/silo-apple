import Foundation

/// A move owns only its initial start. Recovery and later titles must mint
/// new attempts, and a profile change invalidates an unpresented offer.
struct SiloRemoteStart: Equatable, Sendable {
    let attemptId: String
    let selection: UUID
    var paused: Bool
    let subtitleIndex: Int?
    /// Set for a screen that joins others while they play. It loads ahead of
    /// them and holds its first frame.
    var aim: SiloRemoteAim?
}

struct SiloRemoteDevice: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let platform: String
    let sessionId: String?
    let contentId: String?
    let fileId: String?
    let position: Double?
    let paused: Bool?
    let groupId: String?
    let leader: Bool?
    /// Set while it plays a TV channel. Then `sessionId` is the viewing, and
    /// there is no title, file or position.
    var channelId: String?
    var channelName: String?
    var channelNumber: String?
    /// It takes channels. Older apps do not.
    var channels: Bool?

    var isTV: Bool { ["tvos", "android_tv", "roku"].contains(platform) }
    var isIdle: Bool { sessionId == nil && contentId == nil }
    var symbol: String {
        if isTV { return "tv" }
        return name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
    }

    func plays(_ command: SiloRemoteCommand) -> Bool {
        sessionId != nil && contentId == command.contentId && fileId == command.fileId && channelId == command.channelId
    }

    /// As the guide has it: "5 News".
    var channelTitle: String? {
        guard channelId != nil else { return nil }
        let title = [channelNumber, channelName].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
        return title.isEmpty ? nil : title
    }

    func projected(after elapsed: TimeInterval) -> Double {
        (position ?? 0) + (paused == true || sessionId == nil ? 0 : max(0, elapsed))
    }
}

struct SiloRemoteSnapshot: Decodable, Sendable {
    struct Group: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let deviceIds: [String]
    }

    struct Operation: Decodable, Identifiable, Sendable {
        let id: String
        let action: String
        let status: String
        let reason: String?
        /// Names of the devices that did not join. Others may have.
        var skipped: [String]? = nil
    }

    let selfId: String
    let revision: Int64
    let serverMs: Int64
    let devices: [SiloRemoteDevice]
    let groups: [Group]
    let commands: [SiloRemoteCommand]
    let operations: [Operation]

    var local: SiloRemoteDevice? { devices.first { $0.id == selfId } }

    var sources: [SiloRemoteDevice] {
        devices.filter { $0.sessionId != nil && ($0.groupId == nil || $0.leader == true) }
    }

    // Keep the last playing roster through the gap between yield and start.
    // A two-screen group loses its group ID when one screen leaves.
    struct Selection: Equatable {
        let id: String
        let contentId: String?
        let fileId: String?
        var channelId: String?
        let destinations: Set<String>

        func isPlayed(by device: SiloRemoteDevice) -> Bool {
            guard channelId != nil || contentId != nil && fileId != nil else { return false }
            return device.channelId == channelId && device.contentId == contentId && device.fileId == fileId
        }
    }

    func selection(for device: SiloRemoteDevice, pending: SiloRemoteOperation? = nil) -> Selection {
        let destinations: Set<String>
        if let pending, pending.action == "move", pending.sessionId == device.sessionId {
            destinations = Set(pending.targetIds ?? [])
        } else if pending?.action == "stop_all", participants(device).contains(where: { $0.id == pending?.sourceId }) {
            destinations = []
        } else {
            let possible = device.groupId == nil ? devices.filter(\.isIdle) : participants(device)
            destinations = Set(possible.map(\.id))
        }
        return Selection(id: device.id, contentId: device.contentId, fileId: device.fileId, channelId: device.channelId,
                         destinations: destinations)
    }

    func selectedDevice(_ selection: Selection?, preferredSession: String?) -> SiloRemoteDevice? {
        if let selection, let current = devices.first(where: { $0.id == selection.id }),
           !current.isIdle || current.groupId != nil { return current }
        if selection == nil, let preferredSession { return devices.first { $0.sessionId == preferredSession } }
        var active = sources
        if let selection {
            // Other screens may play something else in the meantime.
            active.removeAll { !selection.destinations.contains($0.id) || !selection.isPlayed(by: $0) }
        }
        return active.count == 1 ? active.first : nil
    }

    /// The screen a start goes by: the leader of the group it joins. The
    /// command does not name that, and another one can play the same file. The
    /// server wrote both in the same moment, so the right one is where the
    /// command is.
    /// - Parameter position: What the command says, moved on to this snapshot.
    func joined(by command: SiloRemoteCommand, at position: Double) -> SiloRemoteDevice? {
        func away(_ device: SiloRemoteDevice) -> Double { abs((device.position ?? .infinity) - position) }
        let playing = sources.filter {
            $0.id != selfId && $0.plays(command) && ($0.paused == true) == (command.paused == true)
        }
        // A start that took long to get here is no longer where they are, but
        // never by more than it lasts. Further off, its source has left, and
        // whoever plays this title has nothing to do with it.
        guard playing.count > 1 else { return playing.first { away($0) < 90 } }
        let near = playing.filter { away($0) < 5 }
        let named = near.filter { participants($0).contains { $0.name == command.sourceName } }
        return (named.isEmpty ? near : named).min { away($0) < away($1) }
    }

    /// The leader of the group that most of `screens` play `command` in now.
    func leader(of screens: Set<String>, playing command: SiloRemoteCommand) -> SiloRemoteDevice? {
        func members(_ source: SiloRemoteDevice) -> Int { participants(source).count { screens.contains($0.id) } }
        return sources.filter { $0.id != selfId && $0.plays(command) && members($0) > 0 }.max { members($0) < members($1) }
    }

    /// The members to save for `group`, as its editor opened it, with `rooms`
    /// chosen. Saving replaces them all, and the server lists no device for one
    /// that is asleep. The editor cannot show it, so it stays unless it was
    /// turned off before it fell asleep.
    func members(_ rooms: Set<String>, editing group: Group?) -> [String] {
        let awake = devices.map(\.id)
        let turnedOff = Set(group?.deviceIds ?? []).subtracting(rooms)
        let asleep = (groups.first { $0.id == group?.id }?.deviceIds ?? [])
            .filter { !awake.contains($0) && !turnedOff.contains($0) }
        return awake.filter(rooms.contains) + asleep
    }

    /// Tells two rooms of the same name apart.
    func suffix(_ device: SiloRemoteDevice) -> String? {
        guard device.id != selfId, devices.contains(where: { $0.name == device.name && $0.id != device.id }) else { return nil }
        return String(device.id.suffix(4))
    }

    func participants(_ source: SiloRemoteDevice) -> [SiloRemoteDevice] {
        devices.filter { $0.id == source.id || (source.groupId != nil && $0.groupId == source.groupId) }
    }
}

struct SiloRemoteCommand: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let operationId: String
    let operationAction: String?
    let action: String
    let playbackAttemptId: String?
    let sessionId: String?
    let contentId: String?
    let fileId: String?
    let position: Double?
    let paused: Bool?
    let audioTrackId: String?
    let subtitleTrackId: String?
    let subtitlesOff: Bool?
    let executeAtMs: Int64?
    let expiresAtMs: Int64?
    let sourceName: String?
    /// The device whose viewer asks for this, for as long as it stays signed
    /// in. Not its ID in the roster. An older server does not say.
    var requestedBy: String?
    var requestedByName: String?
    /// It is about a TV channel. `playbackAttemptId` is then the viewing that
    /// starts, and `sessionId` the one that is on.
    var channelId: String?

    /// Where this sends every screen, as its position minus the server's clock.
    var line: Double? {
        guard let position, let executeAtMs else { return nil }
        return position - Double(executeAtMs) / 1_000
    }

    /// Track ordinals only have meaning on the file that issued them.
    func track(_ id: String?, kind: String) -> Int? {
        guard let fileId, let id else { return nil }
        let prefix = "file:\(fileId):\(kind):"
        guard id.hasPrefix(prefix), let index = Int(id.dropFirst(prefix.count)), index >= 0 else { return nil }
        return index
    }

    func launch(selection: UUID) -> SiloRemoteStart? {
        guard action == "start" || action == "restore",
              let playbackAttemptId, UUID(uuidString: playbackAttemptId) != nil,
              let fileId, let file = Int(fileId), file > 0,
              let contentId, !contentId.isEmpty, let position, position.isFinite, position >= 0,
              audioTrackId == nil || track(audioTrackId, kind: "audio") != nil,
              subtitleTrackId == nil || track(subtitleTrackId, kind: "subtitle") != nil else { return nil }
        return SiloRemoteStart(
            attemptId: playbackAttemptId, selection: selection, paused: paused == true,
            subtitleIndex: subtitlesOff == true ? -1 : track(subtitleTrackId, kind: "subtitle")
        )
    }
}

/// What Remote calls this device. Without an entitlement `UIDevice.name` is
/// "Apple TV" on every TV, but Bonjour registers this app's service under the
/// name its owner gave the TV.
enum SiloRemoteRoomName {
    private static let key = "silo.remote.roomName"

    static var current: String { resolve(device: AppleDeviceIdentity.current.name, stored: stored) }

    /// The last name Bonjour gave out, for the time before it answers again.
    private static var stored: String? { UserDefaults.standard.string(forKey: key) }

    static func registered(_ name: String) {
        let next = keep(stored, registered: name)
        if next != stored { UserDefaults.standard.set(next, forKey: key) }
    }

    static func resolve(device: String, stored: String?) -> String {
        guard device == "Apple TV", let stored, !stored.isEmpty else { return device }
        return stored
    }

    /// Advertising again can collide with this TV's own last registration,
    /// which Bonjour settles with a number. That is not a new name.
    static func keep(_ stored: String?, registered: String) -> String? {
        let name = registered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return stored }
        if let stored, name.hasPrefix(stored), name.dropFirst(stored.count).wholeMatch(of: /\ \(\d+\)/) != nil { return stored }
        return String(name.prefix(80))
    }
}

struct SiloRemoteSync: Encodable, Sendable {
    var name = SiloRemoteRoomName.current
    var platform = AppleDeviceIdentity.current.platform.lowercased()
    var sessionId: String?
    var contentId: String?
    var position: Double?
    /// When `position` was read, by the server's clock in milliseconds. Only
    /// for a server that asks for it.
    var sampledAtMs: Int64?
    var paused: Bool?
    var audioTrackId: String?
    var subtitleTrackId: String?
    var subtitlesOff: Bool?
    /// The channel that plays, without a title, position or tracks.
    var channelId: String?
    /// The last snapshot this device has. It tells the server which commands
    /// got here, which settles one whose answer was lost.
    var revision: Int64 = 0
    var waitMs = 0
    var features: [String]?

    /// What this device can do. A server without `channels` must not hear of them.
    static func features(channels: Bool) -> [String]? {
        #if os(tvOS)
        // An added TV gets its start at once and refuses that if it has to.
        return ["direct_start"] + (channels ? ["channels"] : [])
        #else
        return channels ? ["channels"] : nil
        #endif
    }
}

struct SiloRemoteOperation: Encodable, Identifiable, Sendable {
    var id = UUID().uuidString.lowercased()
    let action: String
    var sourceId: String?
    var sessionId: String?
    var targetIds: [String]?
    var position: Double?
    var name: String?
    var groupId: String?
    /// The channel a launch starts, or the one a tune changes every room to.
    var channelId: String?
    /// What a launch starts. Every other action is about something that plays.
    var contentId: String?
    var fileId: String?
    var audioTrackId: String?
    var subtitleTrackId: String?
    var subtitlesOff: Bool?
}

struct SiloRemoteResponse: Encodable, Sendable {
    let commandId: String
    let result: String
    var position: Double?
    var sampledAtMs: Int64?
    var sessionId: String?
    /// Why a channel did not start: `stream_limit_reached` or `channel_unavailable`.
    var reason: String?
}

/// Capture the selected profile once and fence every response. Request bodies
/// remain byte-for-byte identical across transient transport failures.
struct SiloRemoteAPI: Sendable {
    let owner: CapturedOrdinaryRequestAuth
    let selection: UUID
    var client: APIv2Client = SiloAPI.shared.apiV2Client

    func send(_ endpoint: String, _ request: some Encodable & Sendable) async throws -> SiloRemoteSnapshot {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(request)
        for attempt in 0...2 {
            try Task.checkCancellation()
            guard let auth = await client.tokenStore.currentOrdinaryRequestAuth(matchingIdentityOf: owner),
                  await client.tokenStore.isCurrentProfileSelection(selection) else {
                throw HTTPError.requestIdentityChanged
            }
            do {
                // A poll waits 10 seconds at most. The longer limit would leave
                // a room deaf for over a minute on a connection that has died.
                let result = try await client.playbackRequest(
                    method: "POST", suffix: "/remote/\(endpoint)", body: body, auth: auth,
                    timeout: endpoint == "sync" ? .standard : .extended
                )
                guard result.statusCode == 200 else { throw APIError.httpError(statusCode: result.statusCode) }
                try Task.checkCancellation()
                guard await client.tokenStore.isCurrentProfileSelection(selection) else {
                    throw HTTPError.requestIdentityChanged
                }
                return try HTTPClient.makeJSONDecoder().decode(SiloRemoteSnapshot.self, from: result.data)
            } catch {
                switch error {
                case APIv2Error.problem(let problem) where problem.status < 500: throw error
                case APIv2Error.httpStatus(let code) where code < 500: throw error
                case APIError.httpError(let code) where code < 500: throw error
                case is DecodingError, HTTPError.requestIdentityChanged: throw error
                default: break
                }
                guard endpoint != "sync", attempt < 2 else { throw error }
                try await Task.sleep(for: .milliseconds(250 << attempt))
            }
        }
        throw CancellationError()
    }
}
