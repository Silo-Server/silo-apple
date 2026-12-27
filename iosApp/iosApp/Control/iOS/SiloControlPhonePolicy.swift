#if os(iOS)
import Foundation

/// What the phone does when the TV closes its session.
enum SiloControlCloseResponse: Equatable {
    /// Connect again quietly, as after a dropped link.
    case reconnect
    /// End the session. With `forgetTarget`, no later foreground probe
    /// silently reattaches to that TV.
    case letGo(forgetTarget: Bool)
}

enum SiloControlClosePolicy {
    /// A TV without `multi_controller` closes only to hand the slot to
    /// another phone or because someone pressed Disconnect, so the phone
    /// lets go and forgets it, as it always has. A TV that keeps several
    /// controllers says why: a deliberate disconnect (or no reason) still
    /// forgets the TV, a timeout reconnects, and the rest end the session
    /// but let a later foreground find the TV again.
    static func response(reason: String?, tvKeepsOtherControllers: Bool) -> SiloControlCloseResponse {
        guard tvKeepsOtherControllers else { return .letGo(forgetTarget: true) }
        switch reason {
        case SiloControlCloseReason.timeout:
            return .reconnect
        case nil, SiloControlCloseReason.tvDisconnected:
            return .letGo(forgetTarget: true)
        default:
            return .letGo(forgetTarget: false)
        }
    }
}

/// A launch the TV refused because another profile's title is playing,
/// waiting for the user to agree to replace it.
struct SiloControlPendingReplace: Equatable {
    let request: SiloControlPlaybackRequest
    let nowPlaying: SiloControlNowPlayingSummary?
    /// Nil when the phone no longer knows which TV it is talking to.
    let tvName: String?
    /// The TV's own wording, used when it sent no summary.
    let fallbackMessage: String

    var message: String {
        guard let nowPlaying else { return fallbackMessage }
        let what = [nowPlaying.subtitle, nowPlaying.title]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")
        switch (nowPlaying.profileName, tvName) {
        case let (who?, tv?): return AppLanguage.string(.castReplaceProfileWatching(who, what, tv))
        case let (nil, tv?): return AppLanguage.string(.castReplaceSomeoneWatching(what, tv))
        case let (who?, nil): return AppLanguage.string(.remoteReplaceProfileWatchingTheTv(who, what))
        case (nil, nil): return AppLanguage.string(.remoteReplaceSomeoneWatchingTheTv(what))
        }
    }
}

/// The handoff offer's display-only `title`, in the wording silo-android
/// sends so every TV shows the same thing: an episode as "Series · S1 · E2",
/// anything else by its own title. An episode of a date-labeled series
/// (sports) is "Series · Nov 20, 2026", the date in English like all sent
/// text (D44).
enum SiloControlOfferTitle {
    static func make(
        type: String, title: String, seriesTitle: String?, seasonNumber: Int?, episodeNumber: Int?,
        episodeLabels: String? = nil, airDate: String? = nil
    ) -> String? {
        func blank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if SiloMediaType.isEpisode(type), let series = seriesTitle, !blank(series) {
            if let date = AppLanguage.inEnglish({ EpisodeLabel.airDate(labels: episodeLabels, airDate: airDate) }) {
                return [series, date].joined(separator: " · ")
            }
            return [series, seasonNumber.map { "S\($0)" }, episodeNumber.map { "E\($0)" }]
                .compactMap { $0 }
                .joined(separator: " · ")
        }
        return blank(title) ? nil : title
    }

    static func make(for detail: ItemDetail) -> String? {
        make(type: detail.type, title: detail.title, seriesTitle: detail.seriesTitle,
             seasonNumber: detail.seasonNumber, episodeNumber: detail.episodeNumber,
             episodeLabels: detail.episodeLabels, airDate: detail.airDate)
    }
}

/// The track indexes a Roku takes in `launch` (silo-roku
/// `docs/silocontrol.md` section 7.2). The Apple and Android TVs convert the
/// phones' own values in their players; a Roku can't tell those apart, so the
/// phone sends it the server's ordinals: audio as the position in the
/// version's audio tracks (already what the phone sends) and subtitles as the
/// combined index `/api/v2/playback/start` takes, external tracks first, and
/// negative for none.
enum SiloControlRokuLaunch {
    /// `request` with its subtitle index converted from the FFmpeg stream
    /// index the detail screen picks to the combined ordinal in `version`,
    /// the version `request.fileId` names. A pick that can't be converted is
    /// dropped, so the Roku applies the profile's preference rather than
    /// another track.
    static func playback(_ request: SiloControlPlaybackRequest, version: FileVersion?) -> SiloControlPlaybackRequest {
        var subtitle = request.subtitleTrackIndex
        if let ffmpegIndex = subtitle, ffmpegIndex >= 0 {
            subtitle = version.flatMap {
                ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(ffmpegStreamIndex: ffmpegIndex, in: $0)
                    ?? ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(externalSelectionIndex: ffmpegIndex, in: $0)
            }
        }
        return SiloControlPlaybackRequest(
            contentId: request.contentId,
            fileId: request.fileId,
            audioTrackIndex: request.audioTrackIndex,
            subtitleTrackIndex: subtitle,
            startFromBeginning: request.startFromBeginning,
            resumePosition: request.resumePosition,
            pinsVersion: request.pinsVersion
        )
    }
}

/// One resolved remote-artwork slot paired with the episode watch state and
/// provenance needed to enforce `EpisodeSpoilerPreferences`.
struct SiloControlArtworkSlot: Equatable, Sendable {
    let url: String
    let isEpisode: Bool
    let watchState: EpisodeWatchState?
    let isEpisodeStill: Bool?

    func hidesSpoiler(with settings: EpisodeSpoilerSettings) -> Bool {
        guard isEpisode, let watchState else { return false }
        return settings.hidesImage(for: watchState, isEpisodeStill: isEpisodeStill)
    }

    /// Portrait art for an episode: the series poster, never its 16:9 still.
    var isEpisodePoster: Bool { isEpisode && isEpisodeStill == false }
}

/// Resolved foreground/background artwork and natural display aspect ratio for
/// the full-screen TV remote, combining any in-flight `SiloControlPendingLaunch`
/// with the asynchronously resolved `SiloControlArtworkResolver` slots.
/// Episodes show the series poster over the blurred series backdrop, and fall
/// back to the backdrop, then the still. Other items keep their own poster and
/// fall back to the backdrop.
struct SiloControlRemoteArtworkSelection: Equatable, Sendable {
    let background: SiloControlArtworkSlot?
    let foreground: SiloControlArtworkSlot?
    let foregroundAspectRatio: Double

    private enum Source {
        case pending
        case artwork
    }

    static func resolve(
        pending: SiloControlPendingLaunch?,
        resolvedPoster: SiloControlArtworkSlot?,
        resolvedBackdrop: SiloControlArtworkSlot?,
        resolvedTilePoster: SiloControlArtworkSlot?,
        resolvedAspectRatio: Double,
        resolvedMatchesContent: Bool
    ) -> SiloControlRemoteArtworkSelection {
        let artworkPoster = resolvedMatchesContent ? resolvedPoster : nil
        let artworkBackdrop = resolvedMatchesContent ? resolvedBackdrop : nil

        let poster: (slot: SiloControlArtworkSlot, source: Source)? =
            if let pendingPoster = pending?.posterSlot {
                (pendingPoster, .pending)
            } else if let artworkPoster {
                (artworkPoster, .artwork)
            } else {
                nil
            }

        let backdrop: (slot: SiloControlArtworkSlot, source: Source)? =
            if let pendingBackdrop = pending?.backdropSlot {
                if pendingBackdrop.isEpisode,
                   pendingBackdrop.isEpisodeStill != false,
                   let artworkBackdrop,
                   artworkBackdrop.isEpisodeStill == false {
                    (artworkBackdrop, .artwork)
                } else {
                    (pendingBackdrop, .pending)
                }
            } else if let artworkBackdrop {
                (artworkBackdrop, .artwork)
            } else {
                nil
            }

        let background = backdrop?.slot ?? poster?.slot
        let episodePoster = [pending?.tilePosterSlot, resolvedMatchesContent ? resolvedTilePoster : nil]
            .compactMap { $0 }
            .first(where: \.isEpisodePoster)
        if let episodePoster {
            return SiloControlRemoteArtworkSelection(
                background: background ?? episodePoster,
                foreground: episodePoster,
                foregroundAspectRatio: 2.0 / 3.0
            )
        }

        let selectedForeground: (slot: SiloControlArtworkSlot, source: Source, isBackdrop: Bool)?
        if backdrop?.slot.isEpisode == true || poster?.slot.isEpisode == true {
            if let backdrop {
                selectedForeground = (backdrop.slot, backdrop.source, true)
            } else if let poster {
                selectedForeground = (poster.slot, poster.source, false)
            } else {
                selectedForeground = nil
            }
        } else if let poster {
            selectedForeground = (poster.slot, poster.source, false)
        } else if let backdrop {
            selectedForeground = (backdrop.slot, backdrop.source, true)
        } else {
            selectedForeground = nil
        }

        let aspectRatio: Double
        if let selectedForeground {
            switch selectedForeground.source {
            case .pending:
                if let pendingRatio = pending?.posterAspectRatio {
                    aspectRatio = pendingRatio
                } else if selectedForeground.isBackdrop || selectedForeground.slot.isEpisode {
                    aspectRatio = 16.0 / 9.0
                } else {
                    aspectRatio = 2.0 / 3.0
                }
            case .artwork:
                aspectRatio = resolvedAspectRatio
            }
        } else if let pending {
            if let pendingRatio = pending.posterAspectRatio {
                aspectRatio = pendingRatio
            } else if resolvedMatchesContent {
                aspectRatio = resolvedAspectRatio
            } else {
                aspectRatio = 2.0 / 3.0
            }
        } else {
            aspectRatio = resolvedMatchesContent ? resolvedAspectRatio : (2.0 / 3.0)
        }

        return SiloControlRemoteArtworkSelection(
            background: background,
            foreground: selectedForeground?.slot,
            foregroundAspectRatio: aspectRatio
        )
    }
}

/// A title on its way to the TV, from the moment the user taps Play (or Next)
/// until the TV reports the item playing or fails. Drives immediate loading
/// and switching feedback on the phone remote and mini-bar without letting
/// stale ticks from an outgoing title overwrite it.
struct SiloControlPendingLaunch: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case connecting
        case preparing
        case starting
    }

    let id: UUID
    var contentId: String?
    var title: String?
    var subtitle: String?
    var posterSlot: SiloControlArtworkSlot?
    var backdropSlot: SiloControlArtworkSlot?
    var tilePosterSlot: SiloControlArtworkSlot?
    var posterURL: String? { posterSlot?.url }
    var backdropURL: String? { backdropSlot?.url }
    var tilePosterURL: String? { tilePosterSlot?.url }
    var posterAspectRatio: Double?
    /// True when the TV was already playing another title (or advancing via
    /// Next Episode), so the UI announces a switch rather than a fresh start.
    let isSwitching: Bool
    /// The `contentId` on screen before this launch started, used to ignore
    /// stale ticks from the outgoing title while the switch is in flight.
    let replacingContentId: String?
    var replacingSessionId: String?
    var phase: Phase
    /// True once the TV has emitted a loading state for the incoming title,
    /// distinguishing a same-title reload from stale pre-launch ticks.
    var hasSeenTargetLoading: Bool = false

    init(
        id: UUID = UUID(),
        contentId: String?,
        title: String? = nil,
        subtitle: String? = nil,
        posterSlot: SiloControlArtworkSlot? = nil,
        backdropSlot: SiloControlArtworkSlot? = nil,
        tilePosterSlot: SiloControlArtworkSlot? = nil,
        posterAspectRatio: Double? = nil,
        isSwitching: Bool,
        replacingContentId: String?,
        phase: Phase,
        hasSeenTargetLoading: Bool = false
    ) {
        self.id = id
        self.contentId = contentId
        self.title = title
        self.subtitle = subtitle
        self.posterSlot = posterSlot
        self.backdropSlot = backdropSlot
        self.tilePosterSlot = tilePosterSlot
        self.posterAspectRatio = posterAspectRatio
        self.isSwitching = isSwitching
        self.replacingContentId = replacingContentId
        self.phase = phase
        self.hasSeenTargetLoading = hasSeenTargetLoading
    }

    /// Display metadata extracted from a cached or freshly fetched `ItemDetail`
    /// so the remote immediately shows the incoming item's real title and art.
    struct MetadataSeed: Equatable, Sendable {
        let title: String?
        let subtitle: String?
        let posterSlot: SiloControlArtworkSlot?
        let backdropSlot: SiloControlArtworkSlot?
        let tilePosterSlot: SiloControlArtworkSlot?
        let posterAspectRatio: Double

        static func aspectRatio(for detail: ItemDetail, seriesBackdropURL: String? = nil) -> Double {
            func nonEmpty(_ text: String?) -> Bool {
                text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            let isEpisode = SiloMediaType.isEpisode(detail.type)
            let hasPoster = nonEmpty(detail.posterUrl)
            let hasBackdrop = nonEmpty(detail.backdropUrl)
                || (isEpisode && (nonEmpty(detail.seriesBackdropUrl) || nonEmpty(seriesBackdropURL)))
            if isEpisode {
                return (hasPoster || hasBackdrop) ? 16.0 / 9.0 : 2.0 / 3.0
            }
            if hasPoster {
                return SiloMediaType.isAudiobook(detail.type) ? 1.0 : 2.0 / 3.0
            }
            if hasBackdrop {
                return 16.0 / 9.0
            }
            return 2.0 / 3.0
        }

        static func from(
            _ detail: ItemDetail,
            seriesPosterURL: String? = nil,
            seriesBackdropURL: String? = nil
        ) -> MetadataSeed {
            func clean(_ text: String?) -> String? {
                guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else { return nil }
                return trimmed
            }

            let isEpisode = SiloMediaType.isEpisode(detail.type)
            let watchState: EpisodeWatchState? = isEpisode
                ? EpisodeWatchState(detail.userData, playedOverride: detail.userData?.played ?? detail.userState?.played)
                : nil
            let subtitle: String?
            if isEpisode {
                let tag: String?
                if let date = EpisodeLabel.airDate(labels: detail.episodeLabels, airDate: detail.airDate) {
                    tag = date
                } else {
                    let parts = [
                        detail.seasonNumber.map { "S\($0)" },
                        detail.episodeNumber.map { "E\($0)" },
                    ].compactMap { $0 }
                    tag = parts.isEmpty ? nil : parts.joined(separator: " · ")
                }
                let line = [clean(detail.seriesTitle), tag].compactMap { $0 }.joined(separator: " · ")
                subtitle = line.isEmpty ? nil : line
            } else {
                subtitle = nil
            }

            let posterSlot = clean(detail.posterUrl).map {
                SiloControlArtworkSlot(
                    url: $0,
                    isEpisode: isEpisode,
                    watchState: watchState,
                    isEpisodeStill: isEpisode ? detail.posterIsEpisodeStill : false
                )
            }
            let backdropSlot: SiloControlArtworkSlot?
            if isEpisode {
                // Prefer non-still season/series backdrop artwork (matching
                // Continue Watching and Next Up) before falling back to a still
                // or legacy backdrop.
                if let url = clean(detail.backdropUrl), detail.backdropIsEpisodeStill == false {
                    backdropSlot = SiloControlArtworkSlot(
                        url: url,
                        isEpisode: true,
                        watchState: watchState,
                        isEpisodeStill: false
                    )
                } else if let url = clean(detail.seriesBackdropUrl) ?? clean(seriesBackdropURL) {
                    backdropSlot = SiloControlArtworkSlot(
                        url: url,
                        isEpisode: true,
                        watchState: watchState,
                        isEpisodeStill: false
                    )
                } else if let url = clean(detail.backdropUrl) {
                    backdropSlot = SiloControlArtworkSlot(
                        url: url,
                        isEpisode: true,
                        watchState: watchState,
                        isEpisodeStill: detail.backdropIsEpisodeStill
                    )
                } else {
                    backdropSlot = nil
                }
            } else {
                backdropSlot = clean(detail.backdropUrl).map {
                    SiloControlArtworkSlot(
                        url: $0,
                        isEpisode: false,
                        watchState: nil,
                        isEpisodeStill: false
                    )
                }
            }
            let resolvedSeriesPoster = clean(seriesPosterURL) ?? clean(detail.seriesPosterUrl)
            let tilePosterSlot: SiloControlArtworkSlot?
            if isEpisode, let seriesPoster = resolvedSeriesPoster {
                tilePosterSlot = SiloControlArtworkSlot(
                    url: seriesPoster,
                    isEpisode: true,
                    watchState: watchState,
                    isEpisodeStill: false
                )
            } else {
                tilePosterSlot = posterSlot
            }

            return MetadataSeed(
                title: clean(detail.title),
                subtitle: subtitle,
                posterSlot: posterSlot,
                backdropSlot: backdropSlot,
                tilePosterSlot: tilePosterSlot,
                posterAspectRatio: aspectRatio(for: detail, seriesBackdropURL: seriesBackdropURL)
            )
        }
    }

    mutating func apply(_ seed: MetadataSeed) {
        if let title = seed.title { self.title = title }
        if let subtitle = seed.subtitle { self.subtitle = subtitle }
        if let posterSlot = seed.posterSlot { self.posterSlot = posterSlot }
        if let backdropSlot = seed.backdropSlot { self.backdropSlot = backdropSlot }
        if let tilePosterSlot = seed.tilePosterSlot { self.tilePosterSlot = tilePosterSlot }
        self.posterAspectRatio = seed.posterAspectRatio
    }
}

/// Pure reconciliation between an in-flight phone launch and inbound TV
/// `SiloControlPlaybackState` snapshots.
enum SiloControlLaunchTransition {
    /// Returns the updated pending launch to keep showing, or `nil` once the
    /// TV has started playing the target item (or surfaced an error for it).
    static func reconcile(
        _ pending: SiloControlPendingLaunch,
        with state: SiloControlPlaybackState
    ) -> SiloControlPendingLaunch? {
        // Before `.launch` (or `.playNext`) has been sent, every inbound state
        // belongs to the outgoing session or an idle TV.
        guard pending.phase == .starting else { return pending }

        let stateError = state.error?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasError = stateError?.isEmpty == false

        // Known target item (`.launch`).
        if let targetId = pending.contentId, !targetId.isEmpty {
            guard state.contentId == targetId else {
                return pending
            }
            if hasError { return nil }

            let isSameItemReload = pending.replacingContentId == targetId
            var updated = pending
            adoptDisplayMetadata(from: state, into: &updated)

            if state.isLoading && !state.isPlaying {
                updated.hasSeenTargetLoading = true
                return updated
            }
            if isSameItemReload, let outgoing = pending.replacingSessionId,
               let incoming = state.sessionId, incoming != outgoing { return nil }
            if isSameItemReload && !updated.hasSeenTargetLoading {
                // Ignore stale pre-launch ticks from the title being restarted
                // until the TV acknowledges the reload with a loading frame.
                return updated
            }
            // The TV is presenting the target item (playing or settled paused).
            return nil
        }

        // Unknown target item (`.playNext`): wait until the TV leaves the
        // outgoing episode.
        if let incomingId = state.contentId, !incomingId.isEmpty,
           incomingId != pending.replacingContentId {
            if hasError { return nil }
            var updated = pending
            updated.contentId = incomingId
            adoptDisplayMetadata(from: state, into: &updated)
            if state.isLoading && !state.isPlaying {
                updated.hasSeenTargetLoading = true
                return updated
            }
            return nil
        }
        if hasError { return nil }
        return pending
    }

    private static func adoptDisplayMetadata(
        from state: SiloControlPlaybackState,
        into pending: inout SiloControlPendingLaunch
    ) {
        let trimmedTitle = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty, trimmedTitle != "Loading", trimmedTitle != "Ready" {
            pending.title = trimmedTitle
        }
        if let subtitle = state.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !subtitle.isEmpty {
            pending.subtitle = subtitle
        }
    }
}

/// Resume tokens the TVs issued this phone, held in memory only. A token
/// lets a later connection to the same TV reuse the profile it already
/// holds for this phone without a new approval, as after a Wi-Fi change.
struct SiloControlResumeTokens {
    private struct Entry {
        let serverId: String
        let profileId: String
        let token: String
    }

    private var entries: [String: Entry] = [:]

    func token(tvId: String, serverId: String, profileId: String) -> String? {
        guard let entry = entries[tvId],
              ServerRegistry.serverIdsMatch(entry.serverId, serverId),
              entry.profileId == profileId else { return nil }
        return entry.token
    }

    mutating func store(_ token: String?, tvId: String, serverId: String, profileId: String) {
        guard let token, !token.isEmpty else { return }
        entries[tvId] = Entry(serverId: serverId, profileId: profileId, token: token)
    }
}

extension SiloControlContextAction {
    /// Nil for an action this build does not know.
    var label: LocalizedStringResource? {
        switch name {
        case "skip_intro": .introSkipPillSkip
        case "skip_recap": .markerSkipRecap
        case "skip_credits": .markerSkipCredits
        case "keep_watching": .upNextKeepWatching
        case "play_next": .upNextPlayNow
        default: nil
        }
    }
}

/// Receipt ids belong to one connection. A late refusal can undo only the
/// matching request, and a consumed pill stays gone through queued TV ticks.
struct SiloControlCommandTracker {
    struct Pending {
        let id: String
        let name: SiloControlCommand.Name
        let action: String?
        let launchId: UUID?
    }

    private var pending: [Pending] = []
    private var consumed = Set<String>()
    private var offered: [SiloControlContextAction]?
    private var revision: Int64?

    mutating func accept(revision incoming: Int64?) -> Bool {
        guard let incoming else { return true }
        if let revision, incoming <= revision { return false }
        revision = incoming
        return true
    }

    mutating func consume(action: String) -> Bool {
        consumed.insert(action).inserted
    }

    var availableActions: [SiloControlContextAction]? {
        offered?.filter { !consumed.contains($0.id) }
    }

    /// Keeps one of each action this build knows. A TV offers two at a time,
    /// and the remote draws a button for each.
    mutating func reconcile(_ inbound: [SiloControlContextAction]?) -> [SiloControlContextAction]? {
        let actions = inbound?.reduce(into: [SiloControlContextAction]()) { kept, action in
            guard action.label != nil, !kept.contains(where: { $0.id == action.id || $0.name == action.name }) else { return }
            kept.append(action)
        }
        offered = actions
        consumed.formIntersection(actions?.map(\.id) ?? [])
        pending.removeAll { item in
            guard let action = item.action, item.launchId == nil else { return false }
            return !consumed.contains(action)
        }
        return availableActions
    }

    mutating func resetPlayback() {
        pending.removeAll()
        consumed.removeAll()
        offered = nil
    }

    mutating func tag(_ command: inout SiloControlCommand, session: String?, launchId: UUID? = nil) {
        let id = UUID().uuidString
        command.commandId = id
        command.sessionId = session
        let name = command.name
        let action = name == .contextAction ? command.value : nil
        pending.removeAll { prior in
            if name == .play || name == .pause { return prior.name == .play || prior.name == .pause }
            return prior.name == name && prior.action == action
        }
        pending.append(Pending(id: id, name: name, action: action, launchId: launchId))
    }

    mutating func take(_ id: String, accepted: Bool = true) -> Pending? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        let command = pending.remove(at: index)
        if !accepted, let action = command.action { consumed.remove(action) }
        return command
    }
}
#endif
