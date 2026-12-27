import Foundation

/// Rejoining exchanges this code for fresh room proof after an explicit action.
struct WatchPartyRecentRoom: Codable, Equatable, Sendable {
    let roomId: String
    let code: String
    var selectedTitle: String?
}

struct WatchPartySelectedItem: Equatable, Sendable {
    let contentId: String
    let type: String
    let title: String
    let subtitle: String?
    /// D44: the subtitle a suggestion sends to the server, which stays English.
    /// `subtitle` is the lobby's own wording.
    let suggestionSubtitle: String?
    /// Episodes arrive with their landscape still here; the session swaps in
    /// the season or series poster so the lobby's 2:3 slot gets portrait art.
    var posterUrl: String?
    var posterThumbhash: String?
    var posterIsEpisodeStill: Bool?
    let backdropUrl: String?
    let backdropThumbhash: String?
    let backdropIsEpisodeStill: Bool?
    /// Artwork already on screen, shown while `backdropUrl` loads: on Apple
    /// TV 4K the room's file is larger than the one a page drew before. A
    /// preview names its series' backdrop here, never an episode's still.
    private(set) var standInBackdropUrl: String?
    var episodeWatchState: EpisodeWatchState?
    let year: Int?
    let runtimeMinutes: Int?
    let contentRating: String?
    /// Outlined quality chips for the hero facts line ("4K", "HDR").
    let qualityChips: [String]
    let overview: String?

    init(_ item: APIv2CatalogRead.CatalogItemDetail) {
        contentId = item.contentId
        type = item.type
        title = item.title
        if let season = item.seasonNumber, let episode = item.episodeNumber {
            let code = { Self.episodeCode(season: Int(season), episode: Int(episode), labels: item.episodeLabels, airDate: item.airDate) }
            subtitle = [item.seriesTitle.map { AppLanguage.isolated($0) }, code()].compactMap { $0 }.joined(separator: " · ")
            // Sent to the party in English (D44).
            suggestionSubtitle = [item.seriesTitle, AppLanguage.inEnglish(code)].compactMap { $0 }.joined(separator: " · ")
        } else {
            subtitle = item.seriesTitle
            suggestionSubtitle = item.seriesTitle
        }
        if let showPoster = item.episodeShowPoster {
            posterUrl = showPoster.url
            posterThumbhash = showPoster.thumbhash
            posterIsEpisodeStill = false
        } else {
            posterUrl = item.posterUrl
            posterThumbhash = item.posterThumbhash
            posterIsEpisodeStill = item.posterIsEpisodeStill
        }
        backdropUrl = item.backdropUrl
        backdropThumbhash = item.backdropThumbhash
        backdropIsEpisodeStill = item.backdropIsEpisodeStill
        episodeWatchState = SiloMediaType.isEpisode(item.type) ? EpisodeWatchState(
            played: item.userData?.played ?? item.userState?.played ?? false,
            isInProgress: item.userData?.isInProgress,
            positionSeconds: item.userData?.positionSeconds
        ) : nil
        year = item.year.flatMap { Int(exactly: $0) }
        runtimeMinutes = item.runtime.flatMap { Int(exactly: $0) }
        contentRating = item.contentRating?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        var chips: [String] = []
        if let resolution = item.effectiveVersionResolution?.lowercased() {
            if resolution.contains("2160") || resolution.contains("4k") { chips.append("4K") }
            else if resolution.contains("1080") { chips.append("1080p") }
            else if resolution.contains("720") { chips.append("720p") }
        }
        if item.effectiveVersionHdr == true { chips.append("HDR") }
        qualityChips = chips
        overview = item.overview
    }

    /// What the caller already knows about a title it is about to select.
    /// The lobby lays out from this while the room and catalog reads run.
    init(previewContentId contentId: String, type: String, title: String, subtitle: String? = nil,
         suggestionSubtitle: String? = nil, posterUrl: String?, posterThumbhash: String? = nil, backdropUrl: String?, backdropThumbhash: String? = nil,
         year: Int? = nil, runtimeMinutes: Int? = nil, overview: String? = nil,
         posterIsEpisodeStill: Bool? = nil, backdropIsEpisodeStill: Bool? = nil,
         standInBackdropUrl: String? = nil, episodeWatchState: EpisodeWatchState? = nil) {
        self.contentId = contentId
        self.type = type
        self.title = title
        self.subtitle = subtitle
        self.suggestionSubtitle = suggestionSubtitle
        self.posterUrl = posterUrl
        self.posterThumbhash = posterThumbhash
        self.posterIsEpisodeStill = posterIsEpisodeStill
        self.backdropUrl = backdropUrl
        self.backdropThumbhash = backdropThumbhash
        self.backdropIsEpisodeStill = backdropIsEpisodeStill
        self.standInBackdropUrl = standInBackdropUrl
        self.episodeWatchState = SiloMediaType.isEpisode(type) ? (episodeWatchState ?? EpisodeWatchState(played: false)) : nil
        self.year = year
        self.runtimeMinutes = runtimeMinutes
        contentRating = nil
        qualityChips = []
        self.overview = overview
    }

    mutating func keepBackdrop(of preview: WatchPartySelectedItem) {
        guard preview.contentId == contentId else { return }
        // Spoiler protection blurs what `backdropIsEpisodeStill` describes, so
        // an episode's still can't stand in for artwork that isn't one.
        let isProtectedAlike = episodeWatchState == nil || preview.backdropIsEpisodeStill == backdropIsEpisodeStill
        standInBackdropUrl = isProtectedAlike ? preview.backdropUrl : preview.standInBackdropUrl
    }

    func hidesPoster(with spoilers: EpisodeSpoilerSettings) -> Bool {
        episodeWatchState.map { spoilers.hidesImage(for: $0, isEpisodeStill: posterIsEpisodeStill) } ?? false
    }

    func hidesBackdrop(with spoilers: EpisodeSpoilerSettings) -> Bool {
        let provenance = backdropUrl?.isEmpty == false ? backdropIsEpisodeStill : posterIsEpisodeStill
        return episodeWatchState.map { spoilers.hidesImage(for: $0, isEpisodeStill: provenance) } ?? false
    }

    func visibleOverview(with spoilers: EpisodeSpoilerSettings) -> String? {
        if let episodeWatchState, spoilers.hidesOverview(for: episodeWatchState) { return nil }
        return overview
    }

    mutating func recordPlaybackProgress(_ positionSeconds: Double) {
        guard positionSeconds.isFinite, positionSeconds > 0, var state = episodeWatchState else { return }
        state.isInProgress = true
        state.positionSeconds = max(state.positionSeconds ?? 0, positionSeconds)
        episodeWatchState = state
    }


    /// "2024 · 2h 46m" style facts for the hero.
    var factsLine: [String] {
        var facts: [String] = []
        if let year, year > 0 { facts.append(LocaleFormat.integer(year)) }
        if let runtime = MediaTextFormatting.runtime(minutes: runtimeMinutes) { facts.append(runtime) }
        return facts
    }
}

extension WatchPartySelectedItem {
    /// "S1:E2" ("S1·E4–E5" for a multi-episode video), or the air date for a
    /// date-labeled series (sports).
    fileprivate static func episodeCode(season: Int, episode: Int, end: Int? = nil, labels: String?, airDate: String?) -> String {
        EpisodeLabel.text(season: season, episode: episode, end: end, style: .watchParty, labels: labels, airDate: airDate)
    }

    init(previewing detail: ItemDetail) {
        self.init(previewContentId: detail.contentId, type: detail.type, title: detail.title,
                  posterUrl: detail.posterUrl, posterThumbhash: detail.posterThumbhash,
                  backdropUrl: detail.backdropUrl, backdropThumbhash: detail.backdropThumbhash,
                  year: detail.year, runtimeMinutes: detail.runtime, overview: detail.overview,
                  posterIsEpisodeStill: detail.posterIsEpisodeStill,
                  backdropIsEpisodeStill: detail.backdropIsEpisodeStill,
                  episodeWatchState: EpisodeWatchState(detail.userData, playedOverride: detail.userData?.played ?? detail.userState?.played))
    }

    /// Shaped like the loaded episode: series and code as the subtitle, and
    /// the season's poster (else the series') in the portrait slot.
    init(previewing episode: EpisodeListItem, series: ItemDetail, seasons: [Season]) {
        let season = seasons.first { $0.seasonNumber == episode.seasonNumber }
        let seasonPoster = season?.posterUrl?.nilIfEmpty
        let code = {
            Self.episodeCode(season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                             labels: series.episodeLabels, airDate: episode.airDate)
        }
        self.init(previewContentId: episode.contentId, type: "episode",
                  title: episode.title ?? AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode.episodeNumber))),
                  subtitle: "\(AppLanguage.isolated(series.title)) · " + code(),
                  // Sent to the party in English (D44).
                  suggestionSubtitle: "\(series.title) · " + AppLanguage.inEnglish(code),
                  posterUrl: seasonPoster ?? series.posterUrl,
                  posterThumbhash: seasonPoster != nil ? season?.posterThumbhash : series.posterThumbhash,
                  backdropUrl: series.backdropUrl, backdropThumbhash: series.backdropThumbhash,
                  runtimeMinutes: episode.runtime, overview: episode.overview,
                  posterIsEpisodeStill: false, backdropIsEpisodeStill: false,
                  episodeWatchState: EpisodeWatchState(episode.userData))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// How a member's seat reads in the lobby and during playback.
enum WatchPartySeatState: Equatable, Sendable {
    case ready, notReady, away, watching, syncing, buffering, joining
}

/// The one action the lobby foregrounds for this member right now.
enum WatchPartyPrimaryAction: Equatable, Sendable {
    /// Host in host-pick mode with nothing staged.
    case chooseTitle
    /// Host may start now. `title` names the vote winner when relevant.
    case start(title: String?)
    /// Host in vote mode before any suggestion has a vote.
    case waitingForVotes
    /// Guest lobby readiness toggle.
    case ready(isReady: Bool)
    /// The room is playing; this device can rejoin the player.
    case returnToPlayback
    /// The room is playing but this device's player reached the end; the
    /// host brings everyone back to the lobby.
    case returnToLobby
    case none
}

/// A fresh picker is authoritative for both shelves. A server without
/// shared history cannot confirm disappearance of a shared card.
struct WatchPartyVisibilityChange: Equatable {
    let id: String
    let personal: Bool
    let hidden: Bool

    var message: WatchPartyClientMessage {
        WatchPartyClientMessage(type: personal ? "hide_personal" : "hide_together", contentId: id, hidden: hidden)
    }

    func matches(_ picker: WatchPartyPicker) -> Bool {
        if personal { return (picker.hiddenPersonal?.contains(id) == true) == hidden }
        guard let shared = picker.sharedHistory else { return false }
        return shared.contains(where: { $0.id == id }) != hidden
    }
}

/// The initial read owns the request from before the socket write. Signals
/// during the write or a read schedule one follow-up if that read is stale.
struct WatchPartyPickerRead {
    enum Next { case confirmed, retry, waiting }

    let requestId: String
    let scope: WatchPartyMemberHistory.Scope
    let change: WatchPartyVisibilityChange
    private(set) var isChecking = true
    private var checkAgain = false

    init(requestId: String, scope: WatchPartyMemberHistory.Scope, change: WatchPartyVisibilityChange) {
        self.requestId = requestId
        self.scope = scope
        self.change = change
    }

    /// True only when the caller should start a new reader.
    mutating func requestRetry(in current: WatchPartyMemberHistory.Scope?, after completed: String?) -> Bool {
        guard current == scope, completed == nil || completed == requestId else { return false }
        guard !isChecking else {
            checkAgain = true
            return false
        }
        isChecking = true
        return true
    }

    mutating func didRead(_ picker: WatchPartyPicker?) -> Next {
        if let picker, change.matches(picker) { return .confirmed }
        if checkAgain {
            checkAgain = false
            return .retry
        }
        isChecking = false
        return .waiting
    }
}

/// A cancellation and the next staged lobby can arrive in either
/// order. A receipt timeout says nothing about when the lobby will arrive.
struct WatchPartyTitleChange {
    enum State { case awaitingResult, awaitingLobby, ready, cancelled }

    let requestId: String
    let roomId: String
    let transitionId: String
    let revision: Int64
    let contentId: String
    private(set) var state = State.awaitingResult

    mutating func update(_ room: WatchPartyRoom, outcome: WatchPartyControlReceipt.Outcome? = nil) {
        guard state != .cancelled, room.roomId == roomId, room.selfCanManageRoom,
              room.selectionMode == .hostPick, room.selectedContentId == contentId else {
            state = .cancelled
            return
        }
        switch outcome {
        case .dropped, .rejected:
            state = .cancelled
            return
        case .accepted, .unconfirmed:
            state = .awaitingLobby
        case nil: break
        }
        if room.phase == .lobby, !room.preparationPending, room.selectionRevision - 1 == revision {
            if state == .awaitingLobby { state = .ready }
        } else if room.phase != .playing || room.selectionRevision != revision || room.upNext?.transitionId != transitionId {
            state = .cancelled
        }
    }
}

/// Each picker screen owns one read. A returned season can keep its result
/// while a confirmation reads a single episode in the same room.
struct WatchPartyMemberHistory {
    struct Scope: Equatable {
        let engagement: UUID
        let owner: CredentialOwnerSnapshot
        let selection: UUID
        let roomId: String
    }

    struct Query: Equatable {
        let scope: Scope
        let contentIds: [String]
    }

    private var query: Query?
    private var pending: UUID?
    private var result: WatchPartyMemberState?
    var isLoading: Bool { pending != nil }

    func value(for current: Query?) -> WatchPartyMemberState? {
        current == query ? result : nil
    }

    mutating func begin(_ next: Query?) -> UUID {
        let id = UUID()
        if query != next { result = nil }
        query = next
        pending = next == nil ? nil : id
        return id
    }

    mutating func finish(_ value: WatchPartyMemberState?, request: UUID, current: Query?) {
        guard pending == request else { return }
        pending = nil
        result = current == query ? value : nil
    }
}

enum WatchPartyLobbyPolicy {
    /// Revoke any displayed grant, including a play/pause grant from an older client.
    static func toggledGuestPolicy(for room: WatchPartyRoom) -> WatchPartyGuestControlPolicy {
        room.guestControlPolicy == .hostOnly && !room.guestsCanSeek ? .guestPlayPause : .hostOnly
    }

    static func canResume(_ type: String) -> Bool {
        SiloMediaType.isMovieLibrary(type) || SiloMediaType.isEpisode(type)
    }

    /// Include the deployment path: two Silo servers may share a public origin.
    static func sameServer(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = authority(lhs), let right = authority(rhs) else { return false }
        return left == right
    }

    private static func authority(_ value: String) -> String? {
        guard let url = URLComponents(string: value),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(scheme)://\(host):\(port)/\(path)"
    }

    /// A server's path prefix in `/a/b` form (empty at the root), ready for
    /// an API or web path to be appended.
    static func basePath(_ percentEncodedPath: String) -> String {
        percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/").reduce("") { $0 + "/" + $1 }
    }

    static func inviteURL(path: String, serverURL: String) -> URL? {
        guard var invitation = URLComponents(string: path) else { return nil }
        if invitation.scheme == nil && invitation.host == nil {
            guard let server = URLComponents(string: serverURL), invitation.path == "/rooms/join" else { return nil }
            invitation.scheme = server.scheme
            invitation.host = server.host
            invitation.port = server.port
            invitation.percentEncodedPath = basePath(server.percentEncodedPath) + "/rooms/join"
        }
        guard let url = invitation.url, let parsed = WatchPartyInvitation(url: url),
              sameServer(parsed.serverURL, serverURL) else { return nil }
        return url
    }

    static func memberStateIDs(_ ids: [String], maximum: Int) -> [String] {
        guard maximum > 0 else { return [] }
        let limit = min(200, maximum)
        var seen = Set<String>()
        var result: [String] = []
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            result.append(id)
            if result.count == limit { break }
        }
        return result
    }

    static func voteWinner(_ suggestions: [WatchPartySuggestion]) -> WatchPartySuggestion? {
        suggestions.filter { $0.voteCount > 0 }.sorted {
            if $0.voteCount != $1.voteCount { return $0.voteCount > $1.voteCount }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }.first
    }

    static func canRemove(_ suggestion: WatchPartySuggestion, room: WatchPartyRoom?) -> Bool {
        guard let room, room.roomId == suggestion.roomId, room.phase != .ended else { return false }
        if room.selfCanManageRoom { return true }
        guard let member = room.members.first(where: \.isSelf) else { return false }
        return member.userId == suggestion.suggesterUserId && member.profileId == suggestion.suggesterProfileId
    }

    // MARK: - Lobby presentation

    /// The host starts playback, so the host never has to mark ready.
    static func seatState(_ member: WatchPartyMember, phase: WatchPartyPhase) -> WatchPartySeatState {
        if !member.connected { return .away }
        if phase == .lobby { return member.isHost || member.lobbyReady ? .ready : .notReady }
        if member.isBuffering { return .buffering }
        if member.isSyncing { return .syncing }
        return member.isReady ? .watching : .joining
    }

    /// Short trailing summary for the seats row: "2 of 3 ready".
    static func presenceSummary(members: [WatchPartyMember], phase: WatchPartyPhase) -> String {
        let here = members.filter(\.connected)
        if here.count <= 1 {
            return AppLanguage.string(here.count == 1 ? .watchPartyPresenceOnlyYou : .watchPartyPresenceNobody)
        }
        if phase == .lobby {
            let ready = here.filter { seatState($0, phase: phase) == .ready }.count
            return AppLanguage.string(.watchPartyPresenceReady(LocaleFormat.integer(ready), here.count))
        }
        let watching = here.filter { seatState($0, phase: phase) == .watching }.count
        return AppLanguage.string(.watchPartyPresenceWatching(LocaleFormat.integer(watching), here.count))
    }

    /// Connected guests who have not marked ready, for the host's advisory hint.
    static func waitingNames(members: [WatchPartyMember]) -> [String] {
        members.filter { $0.connected && !$0.isHost && !$0.lobbyReady }.map(\.displayName)
    }

    /// `playbackEnded` is this device's player parked at the end of the title.
    static func primaryAction(room: WatchPartyRoom, capabilities: WatchPartyCapabilities?,
                              canStart: Bool, winnerTitle: String?, selectionUnavailable: Bool = false,
                              playbackEnded: Bool = false) -> WatchPartyPrimaryAction {
        switch room.phase {
        case .playing:
            // A finished player has nothing to return to.
            if playbackEnded { return room.selfCanManageRoom && capabilities?.stopPlayback == true ? .returnToLobby : .none }
            return selectionUnavailable && !room.selfCanManageRoom ? .none : .returnToPlayback
        case .lobby: break
        default: return .none
        }
        // A guest who cannot see the title has nothing to ready up for.
        if selectionUnavailable, !room.selfCanManageRoom { return .none }
        if room.selfCanManageRoom {
            if room.selectionMode == .vote { return canStart ? .start(title: winnerTitle) : .waitingForVotes }
            if room.selectedContentId?.isEmpty ?? true { return .chooseTitle }
            return canStart ? .start(title: nil) : .chooseTitle
        }
        if capabilities?.lobbyReady == true, let member = room.members.first(where: \.isSelf) {
            return .ready(isReady: member.lobbyReady)
        }
        return .none
    }
}

extension WatchPartySuggestion {
    /// Suggestions carry no watch state or artwork provenance, so an
    /// episode's poster is treated as an untouched episode's still.
    func hidesPoster(with spoilers: EpisodeSpoilerSettings) -> Bool {
        SiloMediaType.isEpisode(contentType) && spoilers.hidesImage(for: EpisodeWatchState(played: false))
    }
}
