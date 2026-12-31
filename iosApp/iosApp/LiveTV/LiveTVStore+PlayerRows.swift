#if os(tvOS)
import Foundation

extension LiveTVStore {
    /// What is on the channels watched last. One the profile can't watch now is
    /// left out, and comes back when it can. Not whole when a read failed.
    func recentItems(besides channelID: String, limit: Int) async -> (items: [LiveTVOnNowItem], isWhole: Bool) {
        var isWhole = true
        let saved = LiveTVRecentStore().load()
        stream.rows.known = stream.rows.known.filter { saved.contains($0.key) }
        let ids = saved.filter { $0 != channelID }
        var found: [LiveTVOnNowItem] = []
        var rest = ids[...]
        while found.count < limit, !rest.isEmpty, !Task.isCancelled {
            let batch = Array(rest.prefix(limit - found.count))
            rest = rest.dropFirst(batch.count)
            let answers = await withTaskGroup(of: (Int, LiveTVOnNowItem?, Bool).self) { group in
                for (index, id) in batch.enumerated() {
                    group.addTask {
                        do { return (index, try await self.readItem(id), true) } catch { return (index, nil, false) }
                    }
                }
                var answers: [Int: LiveTVOnNowItem] = [:]
                for await (index, item, isRead) in group {
                    answers[index] = item
                    if !isRead { isWhole = false }
                }
                return answers
            }
            found += batch.indices.compactMap { answers[$0] }
        }
        return (found, isWhole)
    }

    private func readItem(_ id: String) async throws -> LiveTVOnNowItem? {
        if let item = stream.rows.known[id], let program = item.now?.program, program.startAt <= serverNow, serverNow < program.endAt {
            return item
        }
        // The guide may just have read it.
        if let item = currentItem(for: id, at: serverNow, lineup: lineupRevision), !item.channel.isUnplayable, item.now?.program.hasListing == true {
            return item
        }
        // An answer from before a change of the lineup is not kept.
        let revision = lineupRevision
        do {
            let page = try await service.onNowPage(LiveTVOnNowQuery(limit: 1, channelId: id))
            let item = page.items.first { $0.id == id && !$0.channel.isUnplayable }
            if revision == lineupRevision { stream.rows.known[id] = item }
            return item
        } catch where LiveTVRefusal(error) == .notFound {
            // An answer too: the profile can't watch it now.
            if revision == lineupRevision { stream.rows.known[id] = nil }
            return nil
        }
    }

    /// The channel's own group around it. A scheduled channel has no group, so
    /// it goes by the first collection that holds it. None when it is alone.
    func neighbours(
        of channel: LiveTVChannel, reach: Int
    ) async -> (found: LiveTVPlayerRows.Neighbours?, isWhole: Bool) {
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
            return (nil, true)
        }
        guard let page = try? await service.onNowPage(query) else { return (nil, false) }
        guard let window = LiveTVPlayerRows.window(
                  of: page.items, around: channel.id, offset: page.position?.offset ?? 0, reach: reach
              ), window.items.count > 1 else { return (nil, true) }
        return (.init(scope: scope, items: window.items, hasEarlier: window.hasEarlier), true)
    }

    /// Opens the lists in the part of the lineup a row of the player shows.
    func show(_ scope: LiveTVPlayerRows.Neighbours.Scope) {
        setKind(nil)
        switch scope {
        case .group(let name): setFilter(.all, group: name)
        case .collection(let id, _): setFilter(.collection(id))
        }
    }
}
#endif
