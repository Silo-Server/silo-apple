import Foundation

/// Why a live channel is not playing: what a start was refused for, why the
/// server ended a session, or that nothing answered. The one place that reads
/// those codes. The server's own text is for logs and is never shown.
enum LiveTVTrouble: Equatable {
    /// `errors[0].code` of `tv_stream_limit_reached`.
    enum Limit: String {
        case source, server, account
        /// This account or server may not convert video.
        case conversionOff = "conversion_off"
        /// The server converts as many streams as it may.
        case conversionLimit = "conversion_limit"
        case unknown
    }

    case limit(Limit)
    case unsupported
    /// The server does not connect to the channel's source, by its settings.
    case sourceRefused
    /// The source sends a short clip in a loop instead of the channel.
    case repeatingClip
    /// The channel's source could not be reached, or did not start in time.
    case notAnswering
    /// The server gave no answer, or something in front of it answered.
    case unreachable
    case stoppedByAdmin
    /// No longer a channel this profile may watch.
    case noAccess
    /// Not in this profile's channels. Removed and withheld are not told apart.
    case gone
    case replaced
    case signedOut
    /// The session ended for a reason this app has no words for.
    case ended
    /// The start failed for a reason this app has no words for.
    case failed

    /// What a request to start or read a session failed for.
    init(_ error: Error) {
        switch error {
        case APIv2Error.problem(let problem):
            self.init(refusal: problem.identifier, code: problem.errors?.first?.code)
        case HTTPError.requestIdentityChanged, HTTPError.authorityChanged, is APIv2OwnerChangedBeforeDispatch:
            self = .signedOut
        case HTTPError.network, APIv2Error.httpStatus(500...), is CancellationError: self = .unreachable
        case let error as URLError where error.code != .badServerResponse && error.code != .badURL:
            self = .unreachable
        default: self = .failed
        }
    }

    /// The problem a start was refused with, whether its request was answered
    /// with it or the session it made ended with it.
    init(refusal type: String, code: String?) {
        switch type {
        case "tv_stream_limit_reached": self = .limit(code.flatMap(Limit.init) ?? .unknown)
        case "tv_unsupported_source": self = .unsupported
        case "tv_source_refused": self = .sourceRefused
        case "tv_stream_stopped": self = .stoppedByAdmin
        case "not_found": self = .gone
        case "dependency_unavailable": self = code == "repeating_clip" ? .repeatingClip : .notAnswering
        default: self = .failed
        }
    }

    /// `end_reason` of a session that is over. Nil for one the player starts
    /// again by itself while someone is watching.
    init?(endReason: String?) {
        switch endReason {
        case "expired", "ingest_ended", "upstream_lost", "server_stopping", "source_changed": return nil
        case "stopped_by_admin": self = .stoppedByAdmin
        case "access_changed": self = .noAccess
        case "signed_out", "profile_changed": self = .signedOut
        case "replaced": self = .replaced
        case "repeating_clip": self = .repeatingClip
        case "unsupported_source": self = .unsupported
        default: self = .ended
        }
    }

    /// A start this server has no words for, not one it refuses.
    static func isInvalidRequest(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.status == 422 && problem.identifier == "validation_failed"
    }

    /// Passes by itself, so the player goes on trying. Every other trouble
    /// leaves the next try to the viewer.
    var passes: Bool { self == .notAnswering || self == .unreachable }

    /// The server would have to convert the channel, and does not.
    var needsConversion: Bool {
        switch self {
        case .limit(.conversionOff), .limit(.conversionLimit), .unsupported: true
        default: false
        }
    }
}

/// What the player says in place of the picture, or over it as a notice.
struct LiveTVMessage: Equatable {
    var title: LocalizedStringResource
    /// Why, above `detail`, in the viewer's language or the server's words.
    var reason: String?
    var detail: LocalizedStringResource?
    /// Silo is working on it: show progress, and no button is needed.
    var busy = false
    /// Show "Try again".
    var canRetry = false

    static let tuning = Self(title: .tvPlayerTuning, busy: true)
    static let reconnecting = Self(title: .tvLiveReconnecting, busy: true)

    /// Silo stopped, and the next try is the viewer's.
    static func stopped(_ trouble: LiveTVTrouble) -> Self {
        switch trouble {
        case .limit(let limit): Self(title: limit.title, detail: limit.reason, canRetry: limit != .conversionOff)
        case .unsupported: Self(title: .tvLiveRefusedUnsupportedTitle, detail: .tvLiveRefusedUnsupportedBody)
        case .sourceRefused: Self(title: .tvLiveRefusedUnsupportedTitle, detail: .errorTvSourceRefused)
        case .repeatingClip:
            Self(title: .tvLiveRefusedRepeatingClipTitle, detail: .tvLiveEndedRepeatingClip, canRetry: true)
        case .notAnswering:
            Self(title: .tvLiveRefusedUnavailableTitle, detail: .tvLiveRefusedUnavailableGaveUp, canRetry: true)
        case .unreachable:
            Self(title: .tvLiveRefusedUnreachableTitle, detail: .tvLiveRefusedUnreachableGaveUp, canRetry: true)
        case .stoppedByAdmin: Self(title: .tvLiveEndedTitle, detail: .tvLiveEndedStoppedByAdmin, canRetry: true)
        case .noAccess: Self(title: .tvLiveEndedTitle, detail: .tvLiveEndedAccess)
        case .gone: Self(title: .tvPlayerChannelGoneTitle, detail: .tvPlayerChannelGoneBody)
        case .replaced: Self(title: .tvLiveEndedTitle, detail: .tvLiveEndedReplaced, canRetry: true)
        case .signedOut: Self(title: .tvLiveEndedTitle, detail: .tvLiveEndedSignedOut)
        case .ended: Self(title: .tvLiveEndedTitle, detail: .tvLiveEndedStopped, canRetry: true)
        case .failed: Self(title: .tvLiveRefusedErrorTitle, detail: .tvLiveRefusedErrorBody, canRetry: true)
        }
    }

    /// Silo tries again by itself. A picture that stopped is being brought
    /// back; a channel that never started says what it waits for.
    static func waiting(for trouble: LiveTVTrouble, hadPicture: Bool) -> Self {
        guard trouble == .notAnswering, !hadPicture else { return reconnecting }
        return Self(title: .tvLiveRefusedUnavailableTitle, detail: .tvLiveRefusedUnavailableBody, busy: true)
    }

    /// A change of channel was refused and the one before it plays on.
    static func refusedChange(to channel: LiveTVChannel, for trouble: LiveTVTrouble) -> Self {
        let why = stopped(trouble)
        // The text of a trouble that passes speaks of tries that are not made here.
        return Self(title: .tvLiveSwitchFailed(AppLanguage.isolated(channel.displayName)),
                    detail: trouble.passes ? why.title : why.detail)
    }
}

private extension LiveTVTrouble.Limit {
    var title: LocalizedStringResource {
        self == .conversionOff ? .tvLiveRefusedUnsupportedTitle : .tvLiveRefusedLimitTitle
    }

    var reason: LocalizedStringResource {
        switch self {
        case .source: .tvLiveRefusedLimitSource
        case .server: .tvLiveRefusedLimitServer
        case .account: .tvLiveRefusedLimitAccount
        case .conversionOff: .tvLiveRefusedLimitConversionOff
        case .conversionLimit: .tvLiveRefusedLimitConversionLimit
        case .unknown: .tvLiveRefusedLimitUnknown
        }
    }
}
