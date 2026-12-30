#if os(tvOS)
import Foundation

extension LiveTVStore {
    /// What is on the channels watched last. One the profile can't watch now is
    /// left out, and comes back when it can.
    func recentItems(besides channelID: String, limit: Int) async -> [LiveTVOnNowItem] {
        let ids = LiveTVRecentStore().load().filter { $0 != channelID }
        var found: [LiveTVOnNowItem] = []
        var rest = ids[...]
        while found.count < limit, !rest.isEmpty, !Task.isCancelled {
            let batch = Array(rest.prefix(limit - found.count))
            rest = rest.dropFirst(batch.count)
            let answers = await withTaskGroup(of: (Int, LiveTVOnNowItem?).self) { group in
                for (index, id) in batch.enumerated() {
                    group.addTask { (index, await self.readItem(id)) }
                }
                var answers: [Int: LiveTVOnNowItem] = [:]
                for await (index, item) in group { answers[index] = item }
                return answers
            }
            found += batch.indices.compactMap { answers[$0] }
        }
        return found
    }

    private func readItem(_ id: String) async -> LiveTVOnNowItem? {
        let page = try? await service.onNowPage(LiveTVOnNowQuery(limit: 1, channelId: id))
        return page?.items.first { $0.id == id && $0.channel.supportsPlayback }
    }

    /// The channel's own group around it. A scheduled channel has no group, so
    /// it goes by the first collection that holds it. Nil when it is alone.
    func neighbours(of channel: LiveTVChannel, reach: Int) async -> LiveTVPlayerRows.Neighbours? {
        let scope: LiveTVPlayerRows.Neighbours.Scope
        var query = LiveTVOnNowQuery(limit: 50)
        if let group = channel.group, !group.isEmpty {
            scope = .group(group)
            query.listing = LiveTVListing(group: group, around: channel.id)
        } else if let collection = collections.first(where: { $0.channelIds.contains(channel.id) }) {
            scope = .collection(id: collection.id, name: collection.name)
            query.collectionId = collection.id
            query.listing = LiveTVListing(around: channel.id)
        } else {
            return nil
        }
        guard let page = try? await service.onNowPage(query),
              let window = LiveTVPlayerRows.window(
                  of: page.items, around: channel.id, offset: page.position?.offset ?? 0, reach: reach
              ), window.items.count > 1 else { return nil }
        return .init(scope: scope, items: window.items, hasEarlier: window.hasEarlier)
    }

    /// Opens the lists in the part of the lineup a row of the player shows.
    func show(_ scope: LiveTVPlayerRows.Neighbours.Scope) {
        switch scope {
        case .group(let name): setFilter(.all, group: name)
        case .collection(let id, _): setFilter(.collection(id))
        }
    }
}
#endif
