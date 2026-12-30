#if os(tvOS)
import Foundation

/// The channels a profile watched last, newest first, kept on this Apple TV.
/// Only ids are kept: what a channel is called and shows is read again.
struct LiveTVRecentStore {
    static let key = "liveTV.recentChannels.v1"
    static let limit = 20
    var defaults = SharedDefaults.shared
    /// The server and the profile. Nil when nobody is signed in.
    var owner: () -> String? = {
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
    /// What was read stays good this long, unless a program ends sooner.
    private static let freshness: TimeInterval = 60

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
        let items: [LiveTVOnNowItem]
        let hasEarlier: Bool
    }

    private(set) var recent: [LiveTVOnNowItem] = []
    private(set) var neighbours: Neighbours?
    /// The program on now with its description, which lists leave out.
    private(set) var program: LiveTVProgram?
    @ObservationIgnored private var readFor: (channel: String, at: Date)?
    @ObservationIgnored private var task: Task<Void, Never>?

    func reset() {
        task?.cancel()
        task = nil
        readFor = nil
        recent = []
        neighbours = nil
        program = nil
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
        if let readFor, readFor.channel == channel.id, Date().timeIntervalSince(readFor.at) < Self.freshness { return }
        if readFor?.channel != channel.id, neighbours?.items.contains(where: { $0.id == channel.id }) != true {
            neighbours = nil
        }
        recent.removeAll { $0.id == channel.id }
        readFor = (channel.id, Date())
        task?.cancel()
        task = Task {
            async let recent = store.recentItems(besides: channel.id, limit: Self.recentShown)
            async let neighbours = store.neighbours(of: channel, reach: Self.reach)
            let answer = await (recent, neighbours)
            guard !Task.isCancelled else { return }
            self.recent = answer.0
            self.neighbours = answer.1
        }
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
