#if os(iOS) || os(tvOS)
import Foundation

/// How a channel that a remote or the server asked for turned out.
extension LiveTVStreamPlayer {
    /// A remote's pick that came to nothing.
    struct ControlFailure: Equatable {
        /// `SiloControlChannelError`.
        let code: String
        let message: String
    }

    /// What ended a remote's launch: also a live channel's first refusal that
    /// the player itself would go on trying after.
    var launchFailure: ControlFailure? {
        if scheduled == nil, case .waiting(let trouble) = live.state, !live.hadPicture { return ControlFailure(trouble) }
        return controlFailure
    }

    /// The viewer has what is on: the channel's picture, or its card for when
    /// nothing is scheduled. A launch is answered by this, and the state that
    /// says so goes by it too. Behind a dialog or a film that still closes,
    /// nobody sees the channel yet.
    var hasComeUp: Bool { controlFailure == nil && !isOpening && isOnScreen }

    /// No picture yet, and one is still to come. So it is in a gap of seconds
    /// before the next program.
    var isOpening: Bool {
        if let session = scheduled?.session {
            switch session.phase {
            case .startFailed(transient: true, _): return true
            case .nothingPlaying: return session.isShortGap
            default: break
            }
        }
        switch phase {
        case .tuning: return true
        // One that is opened again has no picture of its own yet either.
        case .reconnecting: return scheduled.map { $0.session.phase == .unreachable } ?? !loadPlayed
        // So it is for a pause before the first picture.
        case .playing: return scheduled == nil && !loadShown
        case .idle, .failed: return false
        }
    }

    /// Why the channel does not play, when nothing but the viewer changes that.
    /// A scheduled channel with no program on now is no failure.
    var controlFailure: ControlFailure? {
        if let session = scheduled?.session {
            switch session.phase {
            case .channelGone:
                return ControlFailure(.gone)
            case .startFailed where session.failedForStreamLimit:
                return ControlFailure(.limit(.account))
            case .startFailed(transient: false, _):
                return ControlFailure(code: SiloControlChannelError.unavailable, message: Self.english(status?.title))
            default:
                return nil
            }
        }
        guard case .stopped(let trouble) = live.state else { return nil }
        return ControlFailure(trouble)
    }

    fileprivate nonisolated static func english(_ text: LocalizedStringResource?) -> String {
        AppLanguage.inEnglish { AppLanguage.string(text ?? .tvLiveRefusedErrorTitle) }
    }
}

extension LiveTVStreamPlayer.ControlFailure {
    init(_ trouble: LiveTVTrouble) {
        // A channel this server or account may not convert has no stream to wait for.
        if case .limit(let limit) = trouble, limit != .conversionOff {
            code = SiloControlChannelError.streamLimit
        } else {
            code = SiloControlChannelError.unavailable
        }
        message = LiveTVStreamPlayer.english(LiveTVMessage.stopped(trouble).title)
    }
}

extension LiveTVStore {
    /// The channel a remote or the server names, if this screen can play it.
    /// `isWanted` is asked again before the lookup goes out under the login of
    /// that moment.
    func channelToPlay(_ id: String, while isWanted: () -> Bool) async -> LiveTVChannel? {
        let features = LiveTVFeatureStore.shared
        if !features.isResolved { await features.refresh() }
        guard isWanted(), !features.isKnownUnavailable, let channel = await findChannel(id),
              !channel.isUnplayable, !channel.isLive || usesLiveGuide else { return nil }
        return channel
    }
}
#endif
