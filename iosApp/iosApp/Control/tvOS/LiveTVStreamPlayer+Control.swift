#if os(tvOS)
import Foundation

/// What a remote is told about the channel on this TV, and what it can ask.
extension LiveTVStreamPlayer {
    /// A remote's pick that came to nothing.
    struct ControlFailure: Equatable {
        /// `SiloControlChannelError`.
        let code: String
        let message: String
    }

    /// Nil while no channel is on. Its texts are in English (D44).
    func controlState(store: LiveTVStore) -> SiloControlPlaybackState? {
        guard let channel, let viewing else { return nil }
        let program = scheduled?.session.play?.program
            ?? store.nowAndNext(for: channel.id).now.flatMap { $0.hasListing ? $0.program : nil }
        let title = program.map(\.title).flatMap { $0.isEmpty ? nil : $0 }
        let failure = controlFailure
        var state = scheduled?.model.makeSiloControlPlaybackState(contentId: nil)
            ?? .placeholder(contentId: nil, title: "", isLoading: false)
        state.contentId = scheduled?.session.play?.contentId
        state.sessionId = viewing.id
        state.title = title ?? channel.name
        state.subtitle = channel.displayName
        state.isPlaying = isPlaying
        state.isLoading = failure == nil && !hasComeUp
        state.isBuffering = failure == nil && phase == .reconnecting && !isOpening
        state.error = failure?.message
        state.hasNextEpisode = false
        state.nextEpisodeTitle = nil
        state.contextActions = nil
        state.supportsPlaybackSpeed = false
        // Not among the commands a channel takes.
        state.supportsVideoGravity = false
        state.supportsSubtitleDelay = false
        state.supportsSubtitlePosition = false

        let range = controlRange
        if scheduled == nil {
            state.currentTime = rewind?.position ?? 0
            state.duration = range?.upperBound ?? 0
            state.volume = remoteVolume
            state.isMuted = remoteMuted
            state.audioTracks = audioTracks.map {
                SiloControlTrack(kind: "audio", trackId: Int64($0.id), title: $0.name, detail: $0.detail)
            }
            state.selectedAudioTrackId = audioTracks.first(where: \.isSelected).map { Int64($0.id) }
            if direct != nil, hasCaptions {
                state.subtitleTracks = [Self.captionTrack]
                state.selectedSubtitleTrackId = showsDirectCaptions ? Self.captionTrack.trackId : nil
            }
        }
        state.channel = SiloControlChannelState(
            id: channel.id,
            kind: channel.isLive ? SiloControlChannelState.Kind.live : SiloControlChannelState.Kind.scheduled,
            canPause: failure == nil,
            seekStart: range?.lowerBound,
            livePosition: range?.upperBound,
            requestId: viewing.requestID
        )
        return state
    }

    private static let captionTrack = SiloControlTrack(kind: "subtitle", trackId: 1, title: "Closed captions", detail: nil) // i18n-ignore: sent to the phone, English (D44)

    /// What can be sought through now, on the player's own time line.
    private var controlRange: ClosedRange<Double>? {
        guard canSeek else { return nil }
        if let model = scheduled?.model {
            guard let live = model.liveChannelPosition else { return nil }
            return 0...max(0, model.duration > 0 ? min(live, model.duration) : live)
        }
        return rewind.map { $0.earliest...max($0.earliest, $0.live) }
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

    func applyControl(_ command: SiloControlCommand) throws {
        // It has stopped for good. Only the viewer, or another launch, goes on.
        if controlFailure != nil, [.play, .pause, .playPause, .goLive].contains(command.name) {
            throw SiloControlPlayerError.channelControlUnavailable
        }
        switch command.name {
        case .play: setPaused(false)
        case .pause: setPaused(true)
        case .playPause: setPaused(!paused)
        case .goLive: goLiveAndPlay()
        case .stop: stop()
        case .seek:
            guard let seconds = command.seconds, seconds.isFinite, let range = controlRange else {
                throw SiloControlPlayerError.missingSeekPosition
            }
            let target = min(max(seconds, range.lowerBound), range.upperBound)
            if let model = scheduled?.model { model.seekTo(seconds: target) } else { seek(to: target) }
        case .selectAudioTrack where scheduled == nil:
            guard let id = command.trackId else { throw SiloControlPlayerError.missingTrackId }
            guard let direct, audioTracks.contains(where: { Int64($0.id) == id }) else {
                throw SiloControlPlayerError.trackNotFound
            }
            direct.selectAudio(Int(id))
        case .selectSubtitleTrack where scheduled == nil:
            guard direct != nil, hasCaptions, command.trackId == nil || command.trackId == Self.captionTrack.trackId else {
                throw SiloControlPlayerError.trackNotFound
            }
            if showsDirectCaptions != (command.trackId != nil) { toggleDirectCaptions() }
        case .setVolume where scheduled == nil:
            guard let volume = command.volume, volume.isFinite else { throw SiloControlPlayerError.missingValue }
            setRemoteVolume(volume)
        case .setMuted where scheduled == nil:
            guard let muted = command.enabled else { throw SiloControlPlayerError.missingEnabledValue }
            setRemoteMuted(muted)
        case .selectAudioTrack, .selectSubtitleTrack, .setQuality, .setVolume, .setMuted:
            guard let model = scheduled?.model else { throw SiloControlPlayerError.channelControlUnavailable }
            try model.applySiloControlCommand(command)
        case .setPlaybackSpeed, .setVideoGravity, .setSubtitleSyncMs, .setSubtitlePosition, .playNext, .contextAction:
            throw SiloControlPlayerError.channelControlUnavailable
        }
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
    /// The channel a phone names, if this TV can play it. `isWanted` is asked
    /// again before the lookup goes out under the login of that moment.
    func channelToPlay(_ id: String, while isWanted: () -> Bool) async -> LiveTVChannel? {
        let features = LiveTVFeatureStore.shared
        if !features.isResolved { await features.refresh() }
        guard isWanted(), !features.isKnownUnavailable, let channel = await findChannel(id),
              !channel.isUnplayable, !channel.isLive || usesLiveGuide else { return nil }
        return channel
    }
}

extension SiloControlPlaybackState {
    /// A TV with no title playing: idle, or loading `contentId`.
    @MainActor
    static func placeholder(contentId: String?, title: String, isLoading: Bool) -> SiloControlPlaybackState {
        SiloControlPlaybackState(
            contentId: contentId,
            sessionId: nil,
            title: title,
            subtitle: nil,
            isPlaying: false,
            isLoading: isLoading,
            isBuffering: false,
            currentTime: 0,
            duration: 0,
            audioTracks: [],
            subtitleTracks: [],
            selectedAudioTrackId: nil,
            selectedSubtitleTrackId: nil,
            qualityOptions: [],
            activeQualityId: ApplePlaybackQuality.autoId,
            isQualitySwitching: false,
            playbackSpeed: PlayerSettings.shared.playbackSpeed,
            videoGravity: PlayerSettings.shared.videoGravity.rawValue,
            hdrEnabled: PlayerSettings.shared.hdrEnabled,
            supportsVideoGravity: false,
            volume: 1.0,
            isMuted: false,
            hasNextEpisode: false,
            nextEpisodeTitle: nil,
            error: nil
        )
    }
}
#endif
