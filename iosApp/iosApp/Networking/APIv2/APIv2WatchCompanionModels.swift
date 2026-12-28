import Foundation

/// What the server's Watch Companion offers this viewer
/// (`GET /api/v2/capabilities/watch-companion`).
struct WatchCompanionCapability: Equatable, Sendable {
    /// The last lines spoken can be read. Needs no AI provider.
    let justSaid: Bool
    /// The viewer may ask for AI recaps. A library can still have them off,
    /// which only a read of one of its titles tells.
    let recaps: Bool

    /// The operator left the feature off, or the server predates it.
    static let unavailable = WatchCompanionCapability(justSaid: false, recaps: false)
}

struct APIv2WatchCompanionCapability: Decodable {
    let state: String
    let justSaid: Bool
    let recaps: Bool

    var value: WatchCompanionCapability {
        guard state == "available" else { return .unavailable }
        return WatchCompanionCapability(justSaid: justSaid, recaps: recaps)
    }
}

/// Where a recap or its translation stands. A state this app doesn't know
/// reads as off, so it shows nothing rather than something wrong.
enum WatchRecapState: String, Decodable, Sendable {
    case notStarted = "not_started"
    case preparing, ready, empty, failed, off

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .off
    }
}

/// The recap a request asks for.
enum WatchRecapKind: String, Encodable, Sendable {
    case previously
    case lastSeason = "last_season"
    case soFar = "so_far"
    /// Translates one episode's stored events. It writes no recap.
    case episode
}

struct WatchRecapEpisode: Decodable, Equatable, Sendable {
    let id: String
    let season: Int
    let number: Int
    var title: String?
}

/// The subtitle line a sentence of a recap rests on.
struct WatchRecapLine: Decodable, Equatable, Sendable {
    let text: String
    let startSeconds: Double
}

extension WatchRecapLine {
    private enum CodingKeys: CodingKey { case text, startSeconds }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decode(String.self, forKey: .text)
        startSeconds = WatchCompanionNumber.position(try values.decode(Double.self, forKey: .startSeconds))
    }
}

/// Holds the numbers a server sends, and the player's position worked out from
/// them, to what the app can count with.
enum WatchCompanionNumber {
    /// A place in a video, up to the last one the server takes.
    static func position(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(seconds, 0), 1_000_000) : 0
    }

    /// How long to wait before asking again: one second to an hour.
    static func wait(_ seconds: Double) -> Double? {
        seconds.isFinite ? min(max(seconds, 1), 3_600) : nil
    }
}

/// One sentence of a recap. `line` is absent when it rests on an episode's
/// description, `episode` on a recap of the video playing.
struct WatchRecapSentence: Decodable, Equatable, Sendable {
    let text: String
    var episode: WatchRecapEpisode?
    var line: WatchRecapLine?
}

struct WatchRecapTranslation: Decodable, Equatable, Sendable {
    let state: WatchRecapState
    let language: String
}

struct WatchRecapSection: Decodable, Equatable, Sendable {
    struct Range: Decodable, Equatable, Sendable {
        let season: Int
        let firstEpisode: Int
        let lastEpisode: Int
    }

    let state: WatchRecapState
    var reason: String?
    var retryAfterSeconds: Int?
    var language: String?
    var translation: WatchRecapTranslation?
    var bullets: [WatchRecapSentence]?
    var range: Range?
    /// So far: the point `events` stand for, in whole seconds.
    var upToSeconds: Int?
    /// So far: false while an earlier stored point stands in.
    var exact: Bool?
    var events: [WatchRecapSentence]?

    var sentences: [WatchRecapSentence] { events ?? bullets ?? [] }
    /// So far: the video has no subtitles the server can read, so there never
    /// will be a recap of it.
    var hasNoSubtitles: Bool { state == .empty && reason == "no_subtitles" }
    /// Neither empty nor off: there is something to say about it.
    var isOffered: Bool { state != .empty && state != .off }
}

/// `GET /api/v2/watch/{id}/companion`. A read: it starts and spends nothing.
struct WatchCompanionRead: Decodable, Equatable, Sendable {
    /// Title page reads only: what Play starts for the profile.
    struct Target: Decodable, Equatable, Sendable {
        let contentId: String
        let fileId: String
        let resumeSeconds: Double
    }

    var target: Target?
    var earlierAvailable: Bool?
    let previously: WatchRecapSection
    let lastSeason: WatchRecapSection
    var soFar: WatchRecapSection?

    /// The library doesn't write recaps, or no provider can.
    var isOff: Bool { previously.state == .off && lastSeason.state == .off }
}

extension WatchCompanionRead.Target {
    private enum CodingKeys: CodingKey { case contentId, fileId, resumeSeconds }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try values.decode(String.self, forKey: .contentId)
        fileId = try values.decode(String.self, forKey: .fileId)
        resumeSeconds = WatchCompanionNumber.position(try values.decode(Double.self, forKey: .resumeSeconds))
    }
}

/// One earlier episode: its stored events, else its description.
struct WatchEarlierEpisode: Decodable, Equatable, Sendable, Identifiable {
    let episode: WatchRecapEpisode
    var events: [WatchRecapSentence]?
    var synopsis: String?
    var translation: WatchRecapTranslation?

    var id: String { episode.id }
    var sentences: [WatchRecapSentence] {
        let events = events ?? []
        return events.isEmpty ? synopsis.map { [WatchRecapSentence(text: $0)] } ?? [] : events
    }
}

struct WatchEarlierPage: Decodable, Sendable {
    struct Page: Decodable, Sendable {
        var nextCursor: String?
        var hasMore: Bool?
    }

    let items: [WatchEarlierEpisode]
    var page: Page?

    var nextCursor: String? { page?.hasMore == true ? page?.nextCursor : nil }
}

/// `GET /api/v2/watch/{id}/dialogue/lines`: the last lines spoken.
struct WatchDialogueLines: Decodable, Equatable, Sendable {
    enum State: String, Decodable, Sendable {
        case ready, preparing, failed
        case noSubtitles = "no_subtitles"

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
        }
    }

    let state: State
    let lines: [WatchRecapLine]
    var language: String?
    var fallback: Bool?
}

/// The answer to a request for a recap.
struct WatchRecapReceipt: Sendable {
    let section: WatchRecapSection
    /// How long the server asks to wait before reading again.
    let retryAfter: Double?
}

/// Why a Watch Companion request has no answer to show.
enum WatchCompanionError: Error, Equatable {
    /// Busy, rate limited or out of reach. Ask again after this many seconds.
    case busy(retryAfter: Double)
    /// The feature or the library's recaps were turned off.
    case off
    /// The viewer may no longer open the title or the file, or is no longer
    /// the one who asked.
    case denied
    /// The server refused the request's point or playback attempt.
    case refused

    /// The server took the title, or its recaps, away: nothing read before may
    /// stay on screen. Nil for a failure that says nothing about access.
    static func loss(_ error: Error) -> WatchCompanionError? {
        guard let error = error as? WatchCompanionError, error == .off || error == .denied else { return nil }
        return error
    }

    /// How many seconds to wait before a free read is sent again, a little more
    /// after each failure. Nil when the server would only say no again.
    static func wait(after error: Error, failures: Int, step: Double) -> Double? {
        let wait = min(Double(failures + 1) * step, 60)
        return switch error as? WatchCompanionError {
        case .busy(let seconds): max(wait, seconds)
        case .off, .denied, .refused: nil
        case nil: wait
        }
    }
}

struct APIv2WatchRecapRequest: Encodable {
    var fileId: String?
    let kind: WatchRecapKind
    var episodeId: String?
    var playbackAttemptId: String?
    var atSeconds: Int?
    let appLanguage: String
}
