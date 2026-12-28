#if DEBUG && (os(iOS) || os(tvOS))
import UIKit

/// What the app is showing and playing, as the `state` command reports it.
@MainActor
enum AgentState {
    static var app: [String: SettingJSONValue] {
        let info = Bundle.main.infoDictionary
        return SettingJSONValue.compact([
            "bundle": .text(Bundle.main.bundleIdentifier),
            "version": .text(info?["CFBundleShortVersionString"] as? String),
            "build": .text(info?["CFBundleVersion"] as? String),
            "platform": .string(UIDevice.current.systemName),
        ]).objectValue ?? [:]
    }

    static func snapshot(_ root: AgentAutomation.Root, player: PlayerViewModel?) -> SettingJSONValue {
        .compact([
            "session": session(root.router),
            "screen": screen(root),
            "covering": covering(root),
            "player": player.flatMap { playing($0) },
            "audiobook": audiobook(root.audio),
        ])
    }

    private static func session(_ router: AppRouter) -> SettingJSONValue {
        let server = ServerRegistry.shared.activeServer
        let id = AuthService.shared.profileId
        let cached = ResponseCache.shared.get(CacheKey.profiles, as: [UserProfile].self)
        return .compact([
            "state": .string(router.authState.diagnosticsState), "server": .text(server?.url),
            "profileId": .text(id), "profile": .text(cached?.first { $0.id == id }?.name),
        ])
    }

    // MARK: Screen

    private static func screen(_ root: AgentAutomation.Root) -> SettingJSONValue {
        let router = root.router
        var screen: [String: SettingJSONValue?] = [
            "splash": .bool(root.isSplashVisible()),
            "scene": .string(sceneState),
            "routes": .array(router.visiblePushedRoutes.map(describe)),
            "playerOpen": .bool(isPlayerOpen(router)),
        ]
        #if os(tvOS)
        screen["tab"] = .text(router.tvShellPlace.map(describe))
        #else
        screen["tab"] = .string(router.activeDestinationID.name)
        screen["sheet"] = router.presentedItemDetail == nil ? nil : .array(router.visibleItemDetailRoutes.map(describe))
        #endif
        return .compact(screen)
    }

    /// A cover, or on Apple TV a page pushed from the title.
    static func isPlayerOpen(_ router: AppRouter) -> Bool {
        router.presentedPlayer != nil || router.visiblePushedRoutes.last?.diagnosticsTarget == "player"
    }

    /// A system prompt or Control Center over the app counts: it still runs.
    static var isInFront: Bool { UIApplication.shared.applicationState != .background }

    private static var sceneState: String {
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    private static func describe(_ route: Route) -> SettingJSONValue {
        let id: String? = switch route {
        case .itemDetail(let id, _, _, _, _), .player(let id, _, _, _, _), .playerWithFile(let id, _, _, _, _, _, _, _): id
        case .personDetail(let id), .collectionDetail(let id, _), .libraryCollection(_, let id, _, _, _), .boxSet(let id, _): id
        default: nil
        }
        return .compact(["name": .string(route.diagnosticsTarget), "id": .text(id)])
    }

    #if os(tvOS)
    private static func describe(_ place: TVShellPlace) -> String {
        if let personal = place.personalRoot { return String(describing: personal) }
        return place.root.name
    }
    #endif

    // MARK: Covering the screen

    /// Anything in front of the page a tap or Select would reach instead.
    private static func covering(_ root: AgentAutomation.Root) -> SettingJSONValue? {
        var covers: [SettingJSONValue] = []
        if root.diagnostics.prompt != nil, !AgentAutomation.skipsPrompts { covers.append("diagnostics_prompt") }
        if root.router.pendingRemoval != nil { covers.append("sign_out_confirmation") }
        if root.router.pendingSoloPlayback != nil { covers.append("leave_watch_party_confirmation") }
        // The system owns its prompts, such as the one for notifications, and
        // tells the app only that something is in front of it.
        if UIApplication.shared.applicationState == .inactive { covers.append("system") }
        for case let alert as UIAlertController in presented {
            covers.append(.compact([
                "alert": .text(alert.title), "message": .text(alert.message),
                "actions": .array(alert.actions.compactMap { .text($0.title) }),
            ]))
        }
        return covers.isEmpty ? nil : .array(covers)
    }

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    private static var presented: [UIViewController] {
        Array(sequence(first: window?.rootViewController) { $0?.presentedViewController }.compactMap { $0 }.dropFirst())
    }

    // MARK: Playback

    static func playing(_ player: PlayerViewModel) -> SettingJSONValue? {
        guard !player.needsReplacementForPresentation else { return nil }
        let state = player.makeSiloControlPlaybackState(contentId: nil)
        return .compact([
            "state": .string(phase(player)),
            "contentId": .text(state.contentId), "fileId": .number(player.agentFileId), "sessionId": .text(state.sessionId),
            "title": .string(state.title), "subtitle": .text(state.subtitle),
            "position": .seconds(state.currentTime), "duration": .seconds(state.duration),
            "delivery": .string(player.activeRouteLabel),
            "audio": audioTracks(player).first { $0.id == state.selectedAudioTrackId.map(Int.init) }?.json,
            "subtitles": subtitleTracks(player).first { $0.id == state.selectedSubtitleTrackId.map(Int.init) }?.json ?? "off",
            "quality": .string(state.activeQualityId), "speed": .double(state.playbackSpeed),
            "aspect": .string(state.videoGravity), "volume": .double(state.volume), "muted": .bool(state.isMuted),
            "controlsVisible": .bool(player.showControls),
            "nextEpisode": .text(state.nextEpisodeTitle),
            "actions": state.contextActions.flatMap { $0.isEmpty ? nil : .array($0.map { .string($0.name) }) },
            "error": .text(state.error),
        ])
    }

    static func phase(_ player: PlayerViewModel) -> String {
        if player.error != nil { return "error" }
        if player.hasReachedEndOfFile { return "ended" }
        if player.isAwaitingFirstFrame || player.isLoading { return "loading" }
        if player.isBuffering { return "buffering" }
        return player.isPlaying ? "playing" : "paused"
    }

    static func audioTracks(_ player: PlayerViewModel) -> [AgentTrack] { player.audioTracks.map(track) }
    static func subtitleTracks(_ player: PlayerViewModel) -> [AgentTrack] {
        player.subtitleTracks.filter { !$0.hasUnsupportedFormat }.map(track)
    }

    private static func track(_ track: PlayerTrack) -> AgentTrack {
        let flags = [track.isForced ? "forced" : nil, track.isHearingImpaired ? "sdh" : nil,
                     track.isExternal ? "external" : nil, track.isDefault ? "default" : nil]
        return AgentTrack(id: Int(track.trackId), language: track.normalizedLanguageCode, title: track.normalizedTitle,
                          codec: track.codec, flags: flags.compactMap { $0 })
    }

    static func audiobook(_ store: AudioPlaybackStore) -> SettingJSONValue? {
        let player = store.player
        guard player.hasActiveSession || player.isLoading else { return nil }
        return .compact(["title": .string(player.title), "playing": .bool(player.isPlaying), "loading": .bool(player.isLoading),
                         "position": .seconds(player.currentTime), "duration": .seconds(player.duration),
                         "speed": .double(player.playbackRate), "open": .bool(store.isShowingFullPlayer)])
    }
}
#endif
