import Foundation

/// A move owns only its initial start. Recovery and later titles must mint
/// new attempts, and a profile change invalidates an unpresented offer.
struct SiloRemoteStart: Equatable, Sendable {
    let attemptId: String
    let selection: UUID
    let paused: Bool
    let subtitleIndex: Int?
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

    var isTV: Bool { ["tvos", "android_tv", "roku"].contains(platform) }
    var isIdle: Bool { sessionId == nil && contentId == nil }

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
        let destinations: Set<String>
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
        return Selection(id: device.id, contentId: device.contentId, fileId: device.fileId, destinations: destinations)
    }

    func selectedDevice(_ selection: Selection?, preferredSession: String?) -> SiloRemoteDevice? {
        if let selection, let current = devices.first(where: { $0.id == selection.id }),
           !current.isIdle || current.groupId != nil { return current }
        if selection == nil, let preferredSession { return devices.first { $0.sessionId == preferredSession } }
        let active = sources
        guard active.count == 1, let candidate = active.first else { return nil }
        guard let selection else { return candidate }
        guard selection.destinations.contains(candidate.id),
              let content = selection.contentId, candidate.contentId == content,
              let file = selection.fileId, candidate.fileId == file else { return nil }
        return candidate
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
    var paused: Bool?
    var audioTrackId: String?
    var subtitleTrackId: String?
    var subtitlesOff: Bool?
    var revision: Int64 = 0
    var waitMs = 0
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
}

struct SiloRemoteResponse: Encodable, Sendable {
    let commandId: String
    let result: String
    var position: Double?
    var sessionId: String?
}

/// Paces the seeks that keep a follower on the group's leader. A seek lands
/// late by the time it takes, so the next aims ahead by what the last one
/// missed by. Each miss doubles the wait before the next seek, and repeated
/// misses widen the drift that is left alone, with one retry a minute: a
/// screen a little apart beats one that keeps stalling.
///
/// Watch Party's catch-up types cap that lead at 2 seconds for its host,
/// which a seek on a slow connection already exceeds.
struct SiloRemoteCatchup: Equatable {
    /// Two screens may sit this far apart. A seek costs more than the gap.
    static let band: Double = 1
    static let maxLead: Double = 15
    static let retry: TimeInterval = 60

    private enum Phase: Equatable { case settled, seeking, landed(Date) }

    private var phase = Phase.settled
    /// The time a seek takes, apart for one that has to rebuild the stream.
    private var lead = 0.0
    private var rebuildLead = 0.0
    private var rebuilds = false
    private var aimed = 0.0
    private var misses = 0
    private var soughtAt = Date.distantPast
    private var nextAt = Date.distantPast

    /// One step for a player that is ready, which means an earlier correction
    /// has landed. Returns where to seek, or nil to leave the drift. Paused
    /// screens aim at the leader itself, which does not move meanwhile.
    mutating func step(local: Double, leader: Double, paused: Bool, duration: Double, at now: Date,
                       reachable: (Double) -> Bool) -> Double? {
        let drift = leader - local
        guard drift.isFinite else { return nil }
        switch phase {
        case .settled: break
        case .seeking:
            phase = .landed(now)
            return nil
        case .landed(let at):
            // Let playback run on from the seek before measuring it.
            guard paused || now.timeIntervalSince(at) >= 1 else { return nil }
            phase = .settled
            misses = abs(drift) <= Self.band ? 0 : misses + 1
            if !paused {
                let took = min(Self.maxLead, max(0, aimed + drift))
                if rebuilds { rebuildLead = took } else { lead = took }
            }
        }
        let isRetry = now.timeIntervalSince(soughtAt) >= Self.retry
        let tolerated = isRetry ? Self.band : min(5, Self.band + Double(max(0, misses - 1)))
        guard abs(drift) > tolerated, isRetry || now >= nextAt else { return nil }

        let backoff = pow(2, Double(misses))
        let wait: TimeInterval
        rebuilds = !reachable(leader)
        if rebuilds {
            aimed = rebuildLead
            wait = min(60, 10 * backoff)
        } else {
            // Past the buffer the seek would rebuild the stream after all.
            aimed = reachable(leader + lead) ? lead : 0
            wait = min(16, 2 * backoff)
        }
        if paused { aimed = 0 }
        phase = .seeking
        soughtAt = now
        nextAt = now.addingTimeInterval(wait)
        // Aiming past the end would finish the title here before the leader.
        return duration > 0 ? min(leader + aimed, max(leader, duration - 1)) : leader + aimed
    }

    /// The whole group seeks, which replaces a correction in flight and ends
    /// the backoff. What the last seeks took still aims the next.
    mutating func groupSeeks() {
        phase = .settled
        misses = 0
        soughtAt = .distantPast
        nextAt = .distantPast
    }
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
                let result = try await client.playbackRequest(
                    method: "POST", suffix: "/remote/\(endpoint)", body: body, auth: auth, timeout: .extended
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
