import Foundation

/// The same slice of a lineup is used by both views. Positions are relative
/// to the filtered list. They survive the short lifetime of API cursors.
struct LiveTVListing: Equatable, Sendable {
    static let pageSize = 40
    var search = ""
    var group: String?
    /// Keeps the channels whose program on air now is of this kind.
    var kind: LiveTVProgramKind?
    var offset = 0
    /// Opens the list with this channel near the middle of the first page.
    /// The answer says at which offset that page starts.
    var around: String?
    /// On a clock refresh keep the rows the viewer has already reached.
    var rowLimit = pageSize

    /// The part of the scope a complete read sends: that client searches locally.
    var completeScope: Self? {
        group == nil && kind == nil ? nil : Self(group: group, kind: kind)
    }

    func range(after count: Int, appending: Bool, from start: Int = 0) -> Self {
        var next = self
        next.offset = appending ? start + count : start
        next.rowLimit = appending ? Self.pageSize : max(Self.pageSize, count)
        return next
    }

    #if os(tvOS)
    /// Whole rows of three and of four cards, so those on screen keep their columns.
    private static let earlierSize = 36
    #else
    private static let earlierSize = pageSize
    #endif

    /// The page that ends where the rows held now begin.
    func range(before start: Int) -> Self {
        var next = self
        next.rowLimit = min(Self.earlierSize, start)
        next.offset = start - next.rowLimit
        return next
    }

    func opened(around channelID: String) -> Self {
        var next = self
        next.around = channelID
        return next
    }

    /// Remote channel stepping follows the lineup, so a retained search
    /// can exclude the tuned station when Channels reopens.
    static func initialFocus(in items: [LiveTVOnNowItem], tunedID: String?) -> String? {
        items.first { $0.id == tunedID }?.id ?? items.first?.id
    }

    static func terms(_ input: String) -> String {
        let words = input.split(whereSeparator: \.isWhitespace).prefix(8)
        return String(words.joined(separator: " ").unicodeScalars.prefix(200))
    }

    func apply(to query: inout [String: String]) {
        if !search.isEmpty { query["q"] = search }
        if let group { query["group"] = group }
        if let kind { query["program_kind"] = kind.rawValue }
        guard query["cursor"] == nil else { return }
        if let around { query["around"] = around } else if offset > 0 { query["offset"] = String(offset) }
    }
}

struct LiveTVGroup: Decodable, Identifiable, Sendable {
    let name: String
    let channelCount: Int
    var id: String { name }
}

struct LiveTVGroupPage: Decodable, Sendable {
    let items: [LiveTVGroup]
    let page: LiveTVPageInfo?
}

/// Mac reads the complete scheduled lineup.
/// Apply the same query to that profile's visible cards, guide rows and player list.
struct LiveTVChannelSearch {
    private let words: [String]

    init(_ text: String) {
        words = LiveTVListing.terms(text).split(separator: " ").map(String.init)
    }

    var isEmpty: Bool { words.isEmpty }

    func matches(_ channel: LiveTVChannel) -> Bool {
        guard !isEmpty else { return true }
        let fields = [channel.name, channel.callsign, channel.number].compactMap { $0 }
        return words.allSatisfy { word in
            fields.contains { $0.localizedStandardContains(word) }
        }
    }
}
