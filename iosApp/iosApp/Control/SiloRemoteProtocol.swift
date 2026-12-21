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

struct SiloRemoteSync: Encodable, Sendable {
    var name = AppleDeviceIdentity.current.name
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
