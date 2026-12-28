#if DEBUG && (os(iOS) || os(tvOS))
import Foundation

/// Runs one command. Each waits for what it caused, so its reply says what
/// happened and a script needs no sleeps between commands.
@MainActor
struct AgentCommands {
    let root: AgentAutomation.Root
    let automation: AgentAutomation

    private var router: AppRouter { root.router }

    func run(_ request: AgentRequest) async throws -> SettingJSONValue {
        let args = AgentArguments(request.args)
        switch request.command {
        case "state": return AgentState.snapshot(root, player: automation.player)
        case "wait": return try await wait(args)
        case "login": return try await login(args)
        case "profiles": return try await profiles()
        case "profile": return try await openProfile(args)
        case "dismiss": return dismissPrompts()
        case "open": return try await open(args)
        case "back": return try await goBack()
        case "find": return try await find(args)
        case "episodes": return try await episodes(args)
        case "libraries": return try await libraries()
        case "versions": return try await versions(args)
        case "play": return try await play(args)
        case "settings": return try await AgentSettings.list(prefix: args.string("prefix"))
        case "get": return try await AgentSettings.get(args.required("key"))
        case "set":
            return try await AgentSettings.set(args.required("key"), to: args.value("value"), scope: args.string("scope"),
                                               profile: args.string("profile"))
        case "reset":
            return try await AgentSettings.reset(args.required("key"), scope: args.string("scope"), profile: args.string("profile"))
        default: return try await controlPlayer(request.command, args)
        }
    }

    // MARK: Session

    private func login(_ args: AgentArguments) async throws -> SettingJSONValue {
        guard router.authState != .authenticated else {
            throw AgentError("already_signed_in", "Silo is signed in. `state` shows where, `profile` changes the profile.")
        }
        try await DebugSignIn.run(server: args.required("server"), username: args.required("username"),
                                  password: args.required("password"), router: router)
        return try await settledState()
    }

    private func profiles() async throws -> SettingJSONValue {
        let open = AuthService.shared.profileId
        return .array(try await StartupContentPrefetcher.fetchProfiles().map {
            ["id": .string($0.id), "name": .string($0.name), "pin": .bool($0.hasPin), "open": .bool($0.id == open)]
        })
    }

    private func openProfile(_ args: AgentArguments) async throws -> SettingJSONValue {
        let wanted = try args.required("profile")
        _ = try await AgentAutomation.wait(.seconds(15)) { !root.isSplashVisible() }
        guard router.authState == .authenticated || router.authState == .needsProfile else {
            throw AgentError("not_signed_in", "Sign in first: the session is \(router.authState.diagnosticsState).")
        }
        let profiles = try await StartupContentPrefetcher.fetchProfiles()
        guard let profile = profiles.first(where: { $0.id == wanted })
            ?? profiles.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw AgentError("profile_not_found", "No profile \"\(wanted)\". Available: \(profiles.map(\.name).joined(separator: ", ")).")
        }
        if router.authState == .authenticated {
            if AuthService.shared.profileId == profile.id { return AgentState.snapshot(root, player: automation.player) }
            guard !profile.hasPin || args.string("pin") != nil else { throw Self.pinNeeded(profile) }
            // The way a person switches: close the old profile first.
            try await closePlayback()
            router.switchProfile()
            guard try await AgentAutomation.wait(.seconds(15), until: { router.authState == .needsProfile }) else {
                throw AgentError("timeout", "The open profile did not close.")
            }
        }
        guard !profile.hasPin || args.string("pin") != nil else { throw Self.pinNeeded(profile) }
        try await DebugSignIn.open(profile, pin: args.string("pin"), router: router)
        let state = try await settledState()
        guard AuthService.shared.profileId == profile.id else {
            throw AgentError("profile_changed", "\(profile.name) opened, but another profile replaced it.")
        }
        return state
    }

    private static func pinNeeded(_ profile: UserProfile) -> AgentError {
        AgentError("pin_required", "\(profile.name) has a PIN. Pass it with --pin.")
    }

    /// Closes the prompts a launch can put over the app. Never sends a report.
    private func dismissPrompts() -> SettingJSONValue {
        root.diagnostics.declinePrompt()
        root.diagnostics.notice = nil
        return AgentState.snapshot(root, player: automation.player)
    }

    private func requireSession() async throws {
        _ = try await AgentAutomation.wait(.seconds(15)) { !root.isSplashVisible() }
        guard router.authState == .authenticated else {
            throw AgentError("not_signed_in", "The session is \(router.authState.diagnosticsState). Use `login` or `profile` first.")
        }
    }

    /// Navigation animates for a moment; a state read earlier would describe
    /// the page being left.
    private func settledState() async throws -> SettingJSONValue {
        try await Task.sleep(for: .milliseconds(600))
        return AgentState.snapshot(root, player: automation.player)
    }

    // MARK: Navigation

    private func open(_ args: AgentArguments) async throws -> SettingJSONValue {
        let screen = try args.required("screen")
        let id = args.string("id")
        func needed() throws -> String {
            guard let id else { throw AgentError("invalid_argument", "`open \(screen)` needs an ID or a name.") }
            return id
        }
        try await requireSession()

        let destination: AgentAutomation.ShellRequest
        switch screen {
        case "home": destination = .tab(.home)
        case "recommendations": destination = .tab(.recommendations)
        case "calendar": destination = .tab(.calendar)
        case "downloads":
            #if os(tvOS)
            throw AgentError("unsupported", "Apple TV has no downloads.")
            #else
            guard DownloadManager.shared.showsDownloads else { throw AgentError("unsupported", "Downloads are off for this profile.") }
            destination = .tab(.downloads)
            #endif
        case "library": destination = .library(try await library(needed()))
        case "search":
            try await clearScreen()
            router.requestSearch(query: id ?? "")
            return try await settledState()
        case "settings":
            if let id {
                guard Self.settingsPages.contains(id) else {
                    throw AgentError("invalid_argument", "No settings page \"\(id)\". Available: \(Self.settingsPages.joined(separator: ", ")).")
                }
                automation.settingsPage = id
            }
            destination = .route(.settings)
        case "item": destination = .route(.itemDetail(contentId: try needed()))
        case "person": destination = .route(.personDetail(personId: try needed()))
        case "collection": destination = .route(.collectionDetail(collectionId: try needed()))
        case "collections": destination = .route(.collections)
        case "favorites": destination = .route(.favorites)
        case "watchlist": destination = .route(.watchlist)
        case "history": destination = .route(.history)
        case "requests": destination = .route(.requestsHub)
        case "accounts": destination = .route(.accounts)
        case "watch-party": destination = .route(.watchParty)
        default: throw AgentError("invalid_argument", "No screen \"\(screen)\". See `silo-app --help`.")
        }

        try await clearScreen()
        #if os(iOS)
        // Only a library needs state the tab view owns.
        switch destination {
        case .tab(let tab):
            router.popToRoot(for: .app(tab))
            router.switchTab(to: tab)
        case .route(let route): router.navigate(to: route)
        case .library: automation.shellRequest = destination
        }
        #else
        automation.shellRequest = destination
        #endif
        guard try await AgentAutomation.wait(.seconds(5), until: { automation.shellRequest == nil }) else {
            automation.shellRequest = nil
            throw AgentError("timeout", "The app's main screen is not showing, so nothing opened.")
        }
        return try await settledState()
    }

    #if os(tvOS)
    private static let settingsPages = TVSettingsCategory.allCases.map(\.rawValue)
    #else
    private static let settingsPages = AppleSettingsCategory.allCases.map(\.rawValue)
    #endif

    private func library(_ wanted: String) async throws -> Library {
        let all = try await StartupContentPrefetcher.fetchUserLibraries().libraries
        guard let library = all.first(where: { String($0.id) == wanted })
            ?? all.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) else {
            throw AgentError("library_not_found", "No library \"\(wanted)\". Available: \(all.map(\.name).joined(separator: ", ")).")
        }
        return library
    }

    /// Back to the page under any player, sheet and pushed pages.
    private func clearScreen() async throws {
        try await closePlayback()
        var isClosing = false
        #if os(iOS)
        if router.presentedItemDetail != nil {
            router.dismissItemDetail()
            isClosing = true
        }
        #endif
        if !router.path.isEmpty {
            router.popToRoot()
            isClosing = true
        }
        // A sheet or stack still on its way out swallows the next page.
        if isClosing { try await Task.sleep(for: .milliseconds(700)) }
    }

    private func closePlayback() async throws {
        if root.audio.isShowingFullPlayer { root.audio.dismissFullPlayer() }
        guard let player = openPlayer else {
            router.presentedPlayer = nil
            return
        }
        player.stopAndClose()
        let closed = try await AgentAutomation.wait(.seconds(10)) { !AgentState.isPlayerOpen(router) }
        guard closed else { throw AgentError("timeout", "The open player did not close.") }
        await player.waitForCleanupCompletion()
    }

    private func goBack() async throws -> SettingJSONValue {
        if AgentState.isPlayerOpen(router) || root.audio.isShowingFullPlayer {
            try await closePlayback()
        } else {
            #if os(iOS)
            if router.presentedItemDetail == nil {
                router.goBack()
            } else if router.itemDetailPath.isEmpty {
                router.dismissItemDetail()
            } else {
                router.goBackInItemDetail()
            }
            #else
            router.goBack()
            #endif
        }
        return try await settledState()
    }

    // MARK: Catalog

    private func find(_ args: AgentArguments) async throws -> SettingJSONValue {
        try await requireSession()
        let query = APIv2CatalogQuery.search(try args.required("query"), type: args.string("type"), limit: args.int("limit") ?? 20)
        return .array(try await SiloAPI.shared.catalogPage(query).response.items.map {
            .compact(["id": .string($0.contentId), "type": .string($0.type), "title": .string($0.title), "year": .number($0.year),
                      "series": .text($0.seriesTitle), "season": .number($0.seasonNumber), "episode": .number($0.episodeNumber)])
        })
    }

    private func episodes(_ args: AgentArguments) async throws -> SettingJSONValue {
        try await requireSession()
        let series = try args.required("id")
        let seasons = try await SiloAPI.shared.seasons(seriesId: series).seasons
        guard let season = args.int("season") ?? seasons.map(\.seasonNumber).filter({ $0 > 0 }).min() ?? seasons.first?.seasonNumber else {
            throw AgentError("not_found", "This series has no seasons.")
        }
        let episodes = try await SiloAPI.shared.episodes(seriesId: series, seasonNumber: season).episodes
        return ["seasons": .array(seasons.map { .int($0.seasonNumber) }), "season": .int(season),
                "episodes": .array(episodes.map {
                    .compact(["id": .string($0.contentId), "episode": .int($0.episodeNumber), "title": .text($0.title)])
                })]
    }

    private func libraries() async throws -> SettingJSONValue {
        try await requireSession()
        return .array(try await StartupContentPrefetcher.fetchUserLibraries().libraries.map {
            ["id": .int($0.id), "name": .string($0.name), "type": .string($0.type)]
        })
    }

    private func versions(_ args: AgentArguments) async throws -> SettingJSONValue {
        try await requireSession()
        let detail = try await SiloAPI.shared.itemDetail(contentId: args.required("id"))
        return .compact([
            "id": .string(detail.contentId), "type": .string(detail.type), "title": .string(detail.title),
            "resumeAt": .seconds(detail.userData?.positionSeconds),
            // A book's versions are items of their own; `play` takes their IDs.
            "editions": detail.book.map { book -> SettingJSONValue in
                .array(book.editions.map { edition -> SettingJSONValue in
                    .compact([
                        "id": .string(edition.contentId), "format": .text(edition.format?.rawValue),
                        "narrators": .text(edition.narrators.map(\.name).joined(separator: ", ")),
                        "duration": .seconds(edition.durationSeconds), "resumeAt": .seconds(edition.positionSeconds),
                    ])
                })
            },
            "versions": .array((detail.versions ?? []).map { version in
                .compact([
                    "file": .int(version.fileId), "edition": .string(version.editionDisplayLabel), "resolution": .text(version.resolution),
                    "video": .text(version.codecVideo), "hdr": version.hdr.map { .bool($0) }, "container": .text(version.container),
                    "bitrateKbps": .number(version.bitrate), "duration": .seconds(version.duration),
                    "audio": .array(Self.audioTracks(version).map(\.json)),
                    "subtitles": .array(Self.subtitleTracks(version).map(\.json)),
                ])
            }),
        ])
    }

    /// Audio is chosen by its place in the file's list, as on the title page.
    static func audioTracks(_ version: FileVersion) -> [AgentTrack] {
        (version.audioTracks ?? []).enumerated().map { place, track in
            AgentTrack(id: place, language: track.language, title: track.title ?? track.embeddedTitle, codec: track.codec,
                       flags: track.isDefault == true ? ["default"] : [])
        }
    }

    static func subtitleTracks(_ version: FileVersion) -> [AgentTrack] {
        (version.subtitleTracks ?? []).filter { !$0.hasUnsupportedFormat }.map { track in
            let flags = [track.forced == true ? "forced" : nil, track.hearingImpaired == true ? "sdh" : nil,
                         track.external == true ? "external" : nil, track.isDefault == true ? "default" : nil]
            return AgentTrack(id: track.selectionIndex, language: track.language, title: track.title ?? track.embeddedTitle,
                              codec: track.codec, flags: flags.compactMap { $0 })
        }
    }

    // MARK: Playback

    private func play(_ args: AgentArguments) async throws -> SettingJSONValue {
        try await requireSession()
        let id = try args.required("id")
        #if os(iOS)
        if router.isRemotePlaybackEngaged?() == true {
            throw AgentError("remote_engaged", "This phone is controlling a TV, so Play would start there. Disconnect it first.")
        }
        #endif
        guard !WatchPartySession.shared.isEngaged else {
            throw AgentError("watch_party", "Leave the Watch Party first.")
        }
        let detail = try await SiloAPI.shared.itemDetail(contentId: id)
        if detail.isBookPage {
            guard let editionId = detail.audiobookToPlay else {
                throw AgentError("not_playable", "This book has no audiobook to play.")
            }
            try await clearScreen()
            return try await playAudiobook(editionId, args)
        }
        guard !SiloMediaType.isSeries(detail.type) else {
            throw AgentError("not_playable", "This is a series. `episodes \(id)` lists what can play.")
        }

        // Tracks belong to a file. Without one to name, the server picks the
        // file and the tracks are chosen once it plays.
        let versions = detail.versions ?? []
        var version = versions.count == 1 ? versions[0] : nil
        if let file = args.int("file") {
            guard let chosen = versions.first(where: { $0.fileId == file }) else {
                let files = versions.map { "\($0.fileId) (\($0.editionDisplayLabel) \($0.resolution ?? ""))" }
                throw AgentError("version_not_found", "No file \(file). Available: \(files.joined(separator: ", ")).")
            }
            version = chosen
        }
        var audio = args.string("audio"), subtitles = args.string("subtitles")
        var audioIndex: Int?, subtitleIndex: Int?
        if let version {
            if let selector = audio {
                audioIndex = try AgentTrackSelector.track(selector, in: Self.audioTracks(version)).id
                audio = nil
            }
            if subtitles == "off" {
                subtitleIndex = -1
                subtitles = nil
            } else if let selector = subtitles,
                      let index = try AgentTrackSelector.track(selector, in: Self.subtitleTracks(version)).id {
                subtitleIndex = index
                subtitles = nil
            }
        }

        try await closePlayback()
        let previous = automation.player
        router.presentPlayer(contentId: id, fileId: version?.fileId, pinsVersion: args.int("file") != nil,
                             audioTrackIndex: audioIndex, subtitleTrackIndex: subtitleIndex,
                             startFromBeginning: args.flag("restart"), resumePosition: args.double("at"))
        let limit = args.timeout(45)
        let started = try await AgentAutomation.wait(limit) {
            guard let player = automation.player, player !== previous else { return false }
            return try hasStarted(player)
        }
        guard started, let player = automation.player else {
            throw AgentError("timeout", "Playback did not start within \(limit.components.seconds) seconds.")
        }
        // A TV can hold the first frame while its display changes mode.
        _ = try await AgentAutomation.wait(.seconds(10)) { try hasStarted(player) && player.isPlaying }
        // Quality first: without a pinned file it can move to another one,
        // which has tracks of its own.
        if let quality = args.string("quality") { try await selectQuality(quality, on: player) }
        if let audio { try await selectAudio(audio, on: player) }
        if let subtitles { try await selectSubtitles(subtitles, on: player) }
        return AgentState.playing(player) ?? .null
    }

    /// Playing, or standing on a first frame. An error ends the wait.
    private func hasStarted(_ player: PlayerViewModel) throws -> Bool {
        if let error = player.error { throw AgentError("playback_failed", error) }
        return !player.isAwaitingFirstFrame && !player.isLoading && !player.isBuffering && player.duration > 0
    }

    private func controlPlayer(_ command: String, _ args: AgentArguments) async throws -> SettingJSONValue {
        guard Self.playerCommands.contains(command) else {
            throw AgentError("unknown_command", "This build has no command \"\(command)\".")
        }
        guard let player = openPlayer else {
            guard root.audio.player.hasActiveSession else {
                throw AgentError("no_player", "Nothing is playing. Start with `play <id>`.")
            }
            return try await controlAudiobook(command, args)
        }
        switch command {
        case "tracks":
            let state = player.makeSiloControlPlaybackState(contentId: nil)
            return ["audio": .array(AgentState.audioTracks(player).map(\.json)),
                    "subtitles": .array(AgentState.subtitleTracks(player).map(\.json)),
                    "qualities": .array(state.qualityOptions.map { ["id": .string($0.id), "label": .string($0.label)] })]
        case "pause":
            try send(.pause, to: player)
            try await expect("pause") { !player.isPlaying }
        case "resume":
            try send(.play, to: player)
            try await expect("play", within: 20) { try hasStarted(player) && player.isPlaying }
        case "seek":
            let target = try args.requiredDouble("seconds")
            try send(.seek(seconds: target), to: player)
            try await expect("seek", within: 20) {
                _ = try hasStarted(player)
                return !player.isBuffering && abs(player.currentTime - min(target, player.duration)) < 5
            }
        case "audio": try await selectAudio(args.required("track"), on: player)
        case "sub": try await selectSubtitles(args.required("track"), on: player)
        case "quality": try await selectQuality(args.required("quality"), on: player)
        case "speed": try send(.setPlaybackSpeed(args.requiredDouble("speed")), to: player)
        case "volume": try send(.setVolume(args.requiredDouble("volume")), to: player)
        case "mute": try send(.setMuted(!args.flag("off")), to: player)
        case "aspect": try send(.setVideoGravity(args.required("aspect")), to: player)
        case "sub-delay": try send(.setSubtitleSyncMs(args.requiredInt("milliseconds")), to: player)
        case "sub-position": try send(.setSubtitlePosition(args.required("position")), to: player)
        case "controls":
            if args.flag("off") { player.dismissControls() } else { player.revealControls() }
        case "skip", "next": try await jump(command, on: player)
        case "stop":
            try await closePlayback()
            return AgentState.snapshot(root, player: automation.player)
        default: break
        }
        return AgentState.playing(player) ?? .null
    }

    private static let playerCommands: Set<String> = [
        "tracks", "pause", "resume", "seek", "audio", "sub", "quality", "speed", "volume", "mute", "aspect",
        "sub-delay", "sub-position", "controls", "skip", "next", "stop",
    ]

    /// The commands a phone's Remote Control sends, with the same refusals.
    private func send(_ command: SiloControlCommand, to player: PlayerViewModel) throws {
        do {
            try player.applySiloControlCommand(command)
        } catch {
            throw AgentError("refused", error.localizedDescription)
        }
    }

    func expect(_ action: String, within seconds: Int = 10, _ condition: () throws -> Bool) async throws {
        // A switch shows its choice at once and starts loading a moment later,
        // so the effect has to last before it counts.
        var since: ContinuousClock.Instant?
        let settled = try await AgentAutomation.wait(.seconds(seconds)) {
            guard try condition() else {
                since = nil
                return false
            }
            let start = since ?? .now
            since = start
            return ContinuousClock.now - start >= .milliseconds(300)
        }
        guard settled else {
            throw AgentError("timeout", "The player accepted \(action), but it had not taken effect after \(seconds) seconds.")
        }
    }

    private func selectAudio(_ selector: String, on player: PlayerViewModel) async throws {
        let track = try AgentTrackSelector.track(selector, in: AgentState.audioTracks(player))
        guard let id = track.id.map(Int64.init) else { return }
        try send(.selectAudioTrack(id), to: player)
        try await expect("the audio track", within: 20) {
            try hasStarted(player) && player.selectedAudioId == id
        }
    }

    private func selectSubtitles(_ selector: String, on player: PlayerViewModel) async throws {
        var id: Int64?
        if selector != "off" {
            id = try AgentTrackSelector.track(selector, in: AgentState.subtitleTracks(player)).id.map(Int64.init)
        }
        try send(.selectSubtitleTrack(id), to: player)
        try await expect("the subtitle track", within: 20) {
            try hasStarted(player) && player.selectedSubtitleId == id
        }
    }

    private func selectQuality(_ wanted: String, on player: PlayerViewModel) async throws {
        // The choices arrive a moment after the first frame.
        var options: [SiloControlOption] = []
        _ = try await AgentAutomation.wait(.seconds(10)) {
            options = player.makeSiloControlPlaybackState(contentId: nil).qualityOptions
            return !options.isEmpty
        }
        guard let option = options.first(where: { $0.id.caseInsensitiveCompare(wanted) == .orderedSame })
            ?? options.first(where: { $0.label.localizedCaseInsensitiveContains(wanted) }) else {
            throw AgentError("quality_not_found", "No quality \"\(wanted)\". Available: \(options.isEmpty ? "none for this title" : options.map(\.id).joined(separator: ", ")).")
        }
        try send(.setQuality(option.id), to: player)
        try await expect("the quality", within: 30) {
            try hasStarted(player) && !player.isQualitySwitching
        }
        if let error = player.qualitySwitchError { throw AgentError("playback_failed", error) }
    }

    /// `skip` takes the intro, recap or credits button on screen; `next` goes
    /// to the next episode.
    private func jump(_ command: String, on player: PlayerViewModel) async throws {
        if command == "next" {
            let before = AgentState.playing(player)?.objectValue?["contentId"]
            try send(.playNext, to: player)
            try await expect("the next episode", within: 45) {
                guard AgentState.playing(player)?.objectValue?["contentId"] != before else { return false }
                return try hasStarted(player)
            }
            return
        }
        // The button times out, sooner than a command reaches a real device.
        // It returns while the controls are up, as it does for a viewer.
        if skipAction(on: player) == nil {
            player.revealControls()
            _ = try await AgentAutomation.wait(.seconds(2)) { skipAction(on: player) != nil }
        }
        guard let action = skipAction(on: player) else {
            throw AgentError("not_offered", "There is no intro, recap or credits to skip here.")
        }
        let before = player.currentTime
        try send(SiloControlCommand(name: .contextAction, value: action.id), to: player)
        try await expect(action.name) { player.currentTime > before + 1 && !player.isBuffering }
    }

    // MARK: Waiting

    private func wait(_ args: AgentArguments) async throws -> SettingJSONValue {
        let goal = try args.required("for")
        let limit = args.timeout(30)
        let position = goal == "position" ? try args.requiredDouble("value") : 0
        let reached: () throws -> Bool = switch goal {
        case "ready": { router.authState == .authenticated && AgentState.isInFront && !root.isSplashVisible() }
        case "launched": { router.authState != .loading && AgentState.isInFront && !root.isSplashVisible() }
        case "playing", "paused", "ended": { try phase() == goal }
        case "position": { (openPlayer?.currentTime ?? root.audio.player.currentTime) >= position }
        case "stopped": { openPlayer == nil && !root.audio.player.hasActiveSession }
        case "skip": { try phase() != "none" && openPlayer.flatMap(skipAction) != nil }
        default: throw AgentError("invalid_argument", "Cannot wait for \"\(goal)\". Use launched, ready, playing, paused, ended, position, skip or stopped.")
        }
        guard try await AgentAutomation.wait(limit, until: reached) else {
            throw AgentError("timeout", "Not \(goal) after \(limit.components.seconds) seconds.")
        }
        return AgentState.snapshot(root, player: automation.player)
    }

    private var openPlayer: PlayerViewModel? {
        automation.player.flatMap { $0.needsReplacementForPresentation ? nil : $0 }
    }

    /// Fails at once on a playback error, which no amount of waiting fixes.
    private func phase() throws -> String {
        guard let player = openPlayer else { return try audiobookPhase() }
        if let error = player.error { throw AgentError("playback_failed", error) }
        return AgentState.phase(player)
    }

    private func skipAction(on player: PlayerViewModel) -> SiloControlContextAction? {
        player.makeSiloControlPlaybackState(contentId: nil).contextActions?.first { $0.name.hasPrefix("skip_") }
    }
}

/// A command's arguments. The script sends most as text.
struct AgentArguments {
    private let values: [String: SettingJSONValue]
    init(_ values: [String: SettingJSONValue]) { self.values = values }

    func string(_ name: String) -> String? {
        switch values[name] {
        case .string(let text): text.isEmpty ? nil : text
        case .int(let number): String(number)
        default: nil
        }
    }

    func double(_ name: String) -> Double? {
        let number = values[name]?.doubleValue ?? string(name).flatMap(Double.init)
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    func int(_ name: String) -> Int? { double(name).flatMap { Int(exactly: $0) } }
    func flag(_ name: String) -> Bool { values[name]?.boolValue == true }

    func value(_ name: String) throws -> SettingJSONValue {
        guard let value = values[name] else { throw Self.missing(name) }
        return value
    }

    func required(_ name: String) throws -> String {
        guard let value = string(name) else { throw Self.missing(name) }
        return value
    }

    func requiredDouble(_ name: String) throws -> Double {
        guard let value = double(name) else { throw Self.missing(name) }
        return value
    }

    /// `Int(exactly:)` refuses what `Int(_:)` would crash on.
    func requiredInt(_ name: String) throws -> Int {
        guard let value = int(name) else { throw Self.missing(name) }
        return value
    }

    /// Up to ten minutes.
    func timeout(_ standard: Double) -> Duration {
        .milliseconds(Int(min(max(double("timeout") ?? standard, 0), 600) * 1_000))
    }

    private static func missing(_ name: String) -> AgentError { AgentError("invalid_argument", "Missing or invalid `\(name)`.") }
}
#endif
