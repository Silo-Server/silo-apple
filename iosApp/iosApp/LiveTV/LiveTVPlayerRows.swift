#if os(tvOS)
import Foundation

/// The channels a profile watched last, newest first, kept on this Apple TV.
/// Only ids are kept: what a channel is called and shows is read again.
struct LiveTVRecentStore {
    static let key = "liveTV.recentChannels.v1"
    static let limit = 20
    var defaults = SharedDefaults.shared
    /// The server and the profile. Nil when nobody is signed in, and while a
    /// phone's profile is on loan: its channels are not this TV's history.
    var owner: () -> String? = {
        guard TokenStore.shared.temporaryOwnerSnapshot == nil else { return nil }
        guard let server = ServerRegistry.shared.activeServerId,
              let profile = ServerRegistry.shared.activeProfileId, !profile.isEmpty else { return nil }
        return "\(server)|\(profile)"
    }

    private var all: [String: [String]] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
    }

    func load() -> [String] { owner().flatMap { all[$0] } ?? [] }

    func note(_ channelID: String) {
        guard let owner = owner() else { return }
        var all = all
        all[owner] = Self.adding(channelID, to: all[owner] ?? [])
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.key) }
    }

    func remove(_ channelID: String) {
        guard let owner = owner() else { return }
        var all = all
        all[owner]?.removeAll { $0 == channelID }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.key) }
    }

    static func adding(_ channelID: String, to list: [String]) -> [String] {
        Array(([channelID] + list.filter { $0 != channelID }).prefix(limit))
    }
}

/// The two rows of channels under the player's buttons.
@MainActor
@Observable
final class LiveTVPlayerRows {
    /// How many recent channels the row shows, and how many stand on either
    /// side of the current one in its group.
    static let recentShown = 7
    static let reach = 10
    /// What was read stays good until the first program in it ends, and at
    /// most this long.
    private static let freshness: TimeInterval = 10 * 60
    /// How soon a read that failed is tried again.
    private static let retry: TimeInterval = 15

    /// The group or collection the channel belongs to.
    struct Neighbours: Equatable {
        enum Scope: Equatable {
            case group(String)
            case collection(id: String, name: String)

            var name: String {
                switch self {
                case .group(let name), .collection(_, let name): name
                }
            }
        }

        let scope: Scope
        var items: [LiveTVOnNowItem]
        let hasEarlier: Bool
    }

    private(set) var recent: [LiveTVOnNowItem] = []
    private(set) var neighbours: Neighbours?
    /// The program on now with its description, which lists leave out.
    private(set) var program: LiveTVProgram?
    @ObservationIgnored private var readFor: (channel: String, until: Date)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// What was on a recent channel, good until that program ends.
    @ObservationIgnored var known: [String: LiveTVOnNowItem] = [:]
    /// The rows are from an earlier lineup, and only an answer keeps a channel in them.
    @ObservationIgnored private var isOutdated = false
    /// The groups of a lineup, for the list's side menu.
    @ObservationIgnored var groups: (revision: String?, groups: [LiveTVGroup])?

    func reset() {
        task?.cancel()
        task = nil
        readFor = nil
        recent = []
        neighbours = nil
        program = nil
        known = [:]
        groups = nil
        isOutdated = false
    }

    /// Another channel was watched, so the row of recent ones is out of date.
    func historyChanged() { readFor = nil }

    /// What was read can hold channels the profile no longer has.
    func lineupChanged() {
        known = [:]
        readFor = nil
        isOutdated = true
    }

    /// Reads what the program is about, unless its id says it is known.
    func readProgram(_ id: String?, store: LiveTVStore) async {
        guard let id, program?.id != id else { return }
        guard let answer = try? await store.program(id), !Task.isCancelled else { return }
        program = answer
    }

    /// Reads both rows for the channel that is on, when they are out of date.
    func refresh(for channel: LiveTVChannel?, store: LiveTVStore) {
        guard let channel else { return }
        if let readFor, readFor.channel == channel.id, store.serverNow < readFor.until { return }
        if readFor?.channel != channel.id, neighbours?.items.contains(where: { $0.id == channel.id }) != true {
            neighbours = nil
        }
        recent.removeAll { $0.id == channel.id }
        // Only an answer makes it last.
        readFor = (channel.id, store.serverNow.addingTimeInterval(Self.retry))
        task?.cancel()
        task = Task {
            // A star the viewer just set outlives an answer from before it.
            let sequence = store.beginRead()
            defer { store.endRead(sequence) }
            async let recent = store.recentItems(besides: channel.id, limit: Self.recentShown)
            async let neighbours = store.neighbours(of: channel, reach: Self.reach)
            let answer = await (recent, neighbours)
            guard !Task.isCancelled else { return }
            // What a failed read leaves out stays as it was, unless the profile
            // may have lost it.
            if answer.0.isWhole || !answer.0.items.isEmpty || isOutdated { self.recent = answer.0.items }
            if answer.1.isWhole || isOutdated { self.neighbours = answer.1.found }
            isOutdated = false
            store.overlayFavorites(readStarted: sequence)
            guard answer.0.isWhole, answer.1.isWhole, readFor?.channel == channel.id else { return }
            let now = store.serverNow
            let ends = (answer.0.items + (answer.1.found?.items ?? [])).compactMap { $0.now?.program.endAt }.filter { $0 > now }
            readFor = (channel.id, min(ends.min() ?? .distantFuture, now.addingTimeInterval(Self.freshness)))
        }
    }

    /// What the rows know of a channel.
    func item(_ id: String) -> LiveTVOnNowItem? {
        recent.first { $0.id == id } ?? neighbours?.items.first { $0.id == id }
    }

    func mark(_ id: String, favorite: Bool) {
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index].channel.favorite = favorite }
        if let index = neighbours?.items.firstIndex(where: { $0.id == id }) { neighbours?.items[index].channel.favorite = favorite }
        known[id]?.channel.favorite = favorite
    }

    /// The next one takes its place at the end of the row.
    func removeRecent(_ id: String, store: LiveTVStore) {
        LiveTVRecentStore().remove(id)
        recent.removeAll { $0.id == id }
        readFor = nil
        refresh(for: store.stream.channel, store: store)
    }

    /// The part of `items` around `id`, and whether more come before it.
    nonisolated static func window(
        of items: [LiveTVOnNowItem], around id: String, offset: Int, reach: Int
    ) -> (items: [LiveTVOnNowItem], hasEarlier: Bool)? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let from = max(0, index - reach)
        return (Array(items[from...min(items.count - 1, index + reach)]), offset + from > 0)
    }
}
#endif
