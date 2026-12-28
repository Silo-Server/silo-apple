import Foundation

/// The server resolves visibility and placement separately from Home sections.
struct LiveTVHomeRow: Decodable, Equatable {
    let id: String
    let title: String
    let source: String
    var collectionId: String?
    var group: String?
    let itemLimit: Int
    var after: String?
    let hidden: Bool
    let available: Bool

    var query: LiveTVOnNowQuery? {
        guard !hidden, available, !id.isEmpty, itemLimit > 0 else { return nil }
        var query = LiveTVOnNowQuery(limit: min(itemLimit, 50), backdropWidth: 640)
        switch source {
        case "favorites":
            query.favoritesOnly = true
        case "collection":
            guard let collectionId, !collectionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            query.collectionId = collectionId
        case "group":
            guard let group, !group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            query.listing = LiveTVListing(group: group)
        default:
            // An unknown or malformed filter must never request the entire lineup.
            return nil
        }
        return query
    }
}

struct LiveTVHomeRail: Identifiable, Equatable {
    var row: LiveTVHomeRow
    let destination: LiveTVHomeDestination
    let items: [LiveTVOnNowItem]
    let timeZone: TimeZone
    let clockOffset: TimeInterval
    let refreshAt: Date

    var id: String { "tv-home/\(row.id)" }

    /// The row's place on a Home that leaves out some of its `sections` itself.
    /// A row after one of those stands after the nearest shown section before
    /// it, where the server puts a row after a section the profile hid.
    func placed(in sections: [ResolvedSection], shown: [ResolvedSection]) -> Self {
        let shown = Set(shown.map(\.id))
        guard let after = row.after, !shown.contains(after),
              let anchor = sections.firstIndex(where: { $0.id == after }) else { return self }
        var rail = self
        rail.row.after = sections[..<anchor].last { shown.contains($0.id) }?.id
        return rail
    }

    func title(locale: Locale) -> String {
        guard row.title.isEmpty else { return row.title }
        return AppLanguage.string(destination.favoritesOnly ? .tvGuideFavorites : .tvViewOnNow, locale: locale)
    }

    /// The header and off-air cards open the filtered guide. Only a playable
    /// card hands the guide a station to tune once the player can be shown.
    func opening(_ item: LiveTVOnNowItem) -> LiveTVHomeDestination {
        var target = destination
        if item.channel.supportsPlayback, item.now != nil || item.channel.isLive {
            target.channel = item.channel
        }
        return target
    }

    /// One bounded page per configured row. Home never follows guide cursors.
    /// A read that fails leaves what `previous` shows on Home, and says so.
    @MainActor
    static func load(
        rows readRows: () async throws -> [LiveTVHomeRow], previous: [Self] = [], supportsLive: Bool, timeZoneIsSet: Bool,
        isCurrent: () -> Bool,
        read: (LiveTVOnNowQuery) async throws -> LiveTVOnNowPage
    ) async -> (rails: [Self], failed: Bool) {
        let rows: [LiveTVHomeRow]
        do {
            rows = try await readRows()
        } catch {
            guard LiveTVRefusal(error) == .disabled else { return (previous, true) }
            if isCurrent() { LiveTVFeatureStore.shared.noteRefusal(error) }
            return ([], false)
        }
        var result: [Self] = []
        var failed = false
        var ids = Set<String>()
        for row in rows {
            guard !Task.isCancelled, isCurrent() else { return ([], false) }
            guard let query = row.query, ids.insert(row.id).inserted else { continue }
            do {
                let page = try await read(query)
                guard !Task.isCancelled, isCurrent() else { return ([], false) }
                var seen = Set<String>()
                let items = page.items.prefix(query.limit).filter {
                    let channel = $0.channel
                    return channel.listed && channel.supportsPlayback && (!channel.isLive || supportsLive)
                        && seen.insert(channel.id).inserted
                }
                guard !items.isEmpty else { continue }
                let clockOffset = page.serverTime.timeIntervalSinceNow
                let timeZone = LiveTVTimeZone.display(
                    guideZone: page.timezone, isSet: timeZoneIsSet,
                    utcOffsetSeconds: page.utcOffsets?.first?.utcOffsetSeconds
                )
                let due = LiveTVOnNowRefresh.nextRead(items: items, visible: seen, lastRead: page.serverTime)
                let destination = LiveTVHomeDestination(
                    favoritesOnly: query.favoritesOnly, collectionId: query.collectionId, group: query.listing?.group
                )
                result.append(Self(
                    row: row, destination: destination, items: items, timeZone: timeZone, clockOffset: clockOffset,
                    refreshAt: (due ?? page.serverTime.addingTimeInterval(LiveTVOnNowRefresh.idle))
                        .addingTimeInterval(-clockOffset)
                ))
            } catch {
                switch LiveTVRefusal(error) {
                case .disabled:
                    if isCurrent() { LiveTVFeatureStore.shared.noteRefusal(error) }
                    return ([], false)
                case .notFound:
                    // The row's collection was removed.
                    continue
                default:
                    failed = true
                    guard var kept = previous.first(where: { $0.row.id == row.id && $0.row.query == query }) else { continue }
                    kept.row = row
                    result.append(kept)
                }
            }
        }
        return (result, failed)
    }
}

/// Insert each TV row after its visible anchor. Missing anchors join the
/// unanchored rows at the top, in the order returned by the server.
enum HomeFeedSlot: Identifiable {
    case section(ResolvedSection)
    case tv(LiveTVHomeRail)

    var id: String {
        switch self {
        case .section(let section): section.id
        case .tv(let rail): rail.id
        }
    }

    /// What the row calls its first card when that takes focus.
    var firstCardID: String? {
        switch self {
        case .section(let section):
            section.holdsCollections ? section.collections.first?.rowKey : section.items.first?.contentId
        case .tv(let rail): rail.items.first?.id
        }
    }

    static func layout(_ sections: [ResolvedSection], with rails: [LiveTVHomeRail]) -> [Self] {
        guard !rails.isEmpty else { return sections.map(Self.section) }
        let visible = Set(sections.map(\.id))
        let grouped = Dictionary(grouping: rails) { $0.row.after.flatMap { visible.contains($0) ? $0 : nil } }
        var slots = (grouped[nil] ?? []).map(Self.tv)
        for section in sections {
            slots.append(.section(section))
            if let after = grouped[section.id] { slots.append(contentsOf: after.map(Self.tv)) }
        }
        return slots
    }
}

/// Never retain a previous profile's Home cards through a switch or refusal.
struct LiveTVHomeScope: Equatable {
    let owner: HTTPRequestIdentity
    let generation: UInt64
    let revision: String
    let supportsLive: Bool

    @MainActor static var current: Self? {
        let feature = LiveTVFeatureStore.shared
        let session = SessionConfiguration.shared
        guard let revision = feature.homeRowsRevision, let owner = session.owner,
              TokenStore.shared.temporaryOwnerSnapshot == nil, owner == HTTPRequestIdentity.activeProfile()
        else { return nil }
        return Self(owner: owner, generation: session.generation, revision: revision, supportsLive: feature.supportsLive)
    }
}
