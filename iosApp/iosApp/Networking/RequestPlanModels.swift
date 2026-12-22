import Foundation

struct RequestOption: Decodable, Identifiable {
    struct Choice: Decodable {
        let value: String
        let label: String
    }

    let key: String
    let label: String
    let destination: String?
    let version: String?
    let `default`: String?
    let choices: [Choice]
    let singleProfile: Bool?
    var id: String { key }

    static func heading(version: String?, displayVersion: String?, destination: String?, label: String) -> String {
        var parts = [displayVersion].compactMap { $0 }
        if let destination, !destination.isEmpty,
           ![version, displayVersion].contains(where: { $0?.caseInsensitiveCompare(destination) == .orderedSame }) {
            parts.append(destination)
        }
        parts.append(label)
        return parts.joined(separator: " · ")
    }
}

/// Request plugins send display text alongside opaque submission values.
/// Only the built-in captions and one-based numbered labels are predictable.
enum RequestOptionLabel: Equatable {
    case qualityProfile
    case libraryFolder
    case folder(Int)
    case destination(Int)
    case verbatim(String)

    init(field: String, value: String? = nil) {
        switch (field, value) {
        case ("Quality profile", nil): self = .qualityProfile
        case ("Library folder", nil): self = .libraryFolder
        case ("Library folder", let value?):
            self = Self.index(in: value, prefix: "Folder ").map(Self.folder) ?? .verbatim(value)
        default: self = .verbatim(value ?? field)
        }
    }

    init(destination: String) {
        self = Self.index(in: destination, prefix: "Destination ").map(Self.destination) ?? .verbatim(destination)
    }

    private static func index(in text: String, prefix: String) -> Int? {
        guard let index = Int(text.dropFirst(prefix.count)), index > 0, text == prefix + String(index) else { return nil }
        return index
    }
}

struct RequestIntent: Codable, Equatable {
    private(set) var version = 1
    let selection: String
    let offer: String
}

struct RequestSettings: Encodable {
    let optionsOffer: String?
    let options: [String: String]?
    let intent: RequestIntent?
    /// What the picked values read as, the only form in which a saved request
    /// shows them. Never sent.
    var choices: [SavedRequestOption] = []

    private enum CodingKeys: CodingKey {
        case optionsOffer, options, intent
    }
}

struct RequestCopyProfile: Decodable {
    let version: String
    let editable: Bool
    let label: String?
}

struct RequestVersionOffer: Decodable {
    let version: String
    let offer: String
    let options: [RequestOption]
    let requiresApproval: Bool
    let includes: [String]?
    let availableSeasons: [Int]?
    let profiles: [RequestCopyProfile]?
}

struct RequestSelection: Decodable, Identifiable {
    let id: String
    let version: String
    let status: RequestStatus
    let seasons: [Int]?
    let requestedByViewer: Bool
    let following: Bool
    let canCancel: Bool
    /// The provider results this selection requires, when it has any.
    var resultLabels: [String]? = nil
}

/// A create or settings save sent without a usable answer.
struct UnconfirmedSubmission: Identifiable {
    let id = UUID()
    /// The request whose settings were saved; nil for a create.
    let editing: String?
    /// Nil for the automatic plan.
    let version: String?
    /// Empty when the server picks the seasons.
    let seasons: Set<Int>
    /// What the server would pick, nil when that is unknown. No record can
    /// then be told to be the new one.
    let automaticSeasons: Set<Int>?
    let choices: Set<SavedRequestOption>
    let profileId: String?
    /// The user's requests before this was sent; nil when no complete read
    /// showed them, in which case no record can be told to be the new one.
    let knownIds: Set<String>?
    /// Sending the same selection again is refused while this is set.
    var isHeld = true

    func coversSameSelection(as other: Self) -> Bool {
        if editing != nil || other.editing != nil { return editing == other.editing }
        return version == other.version
            && (seasons.isEmpty || other.seasons.isEmpty || !seasons.isDisjoint(with: other.seasons))
    }

    /// Whether the title's records in a complete read of the user's requests
    /// show how this ended.
    func isSettled(by records: [MediaRequest], requiresProfile: Bool) -> Bool {
        if let editing {
            guard let record = records.first(where: { $0.id == editing }),
                  record.status == .pending, record.outcome == .active else { return true }
            return choices.isSubset(of: record.options ?? [])
        }
        guard let knownIds, let expected = seasons.isEmpty ? automaticSeasons : seasons else { return false }
        return records.contains { record in
            !knownIds.contains(record.id)
                && (record.requestedByProfileId == profileId || (!requiresProfile && !record.hasRequestingProfile))
                && record.requestedVersion == version
                && Set(record.seasons ?? []) == expected
                && choices.isSubset(of: record.options ?? [])
        }
    }
}

struct RequestSeason: Codable, Identifiable {
    let seasonNumber: Int
    let name: String?
    let availability: String
    let requested: Bool
    var episodeCount: Int? = nil
    /// `YYYY-MM-DD`; absent when no date is known.
    var airDate: String? = nil
    var id: Int { seasonNumber }
}

struct SavedRequestOption: Codable, Hashable {
    let version: String?
    let destination: String?
    let label: String
    let valueLabel: String
}

struct RequestOffer: Decodable {
    let selections: [RequestSelection]?
    let upgrade: Bool?
    let automaticUnavailable: Bool?
    let versions: [RequestVersionOffer]?
    let profiles: [RequestCopyProfile]?
    let requestedVersion: String?
    let includedVersions: [String]?

    let offer: String
    let options: [RequestOption]
    /// The provider results a saved request asked for.
    var resultLabels: [String]? = nil

    static let legacy = RequestOffer(selections: nil, upgrade: nil, automaticUnavailable: nil, versions: nil,
        profiles: nil, requestedVersion: nil, includedVersions: nil, offer: "", options: [])

    var requiresVersion: Bool { upgrade == true || automaticUnavailable == true }

    var availableVersions: [RequestVersionOffer] {
        (versions ?? []).filter { ["standard", "uhd", "both"].contains($0.version) && !$0.offer.isEmpty }
    }

    func settings(version: String? = nil, picks: [String: String] = [:]) -> RequestSettings? {
        let selection = availableVersions.first { $0.version == version }
        guard selection != nil || (version == nil && !requiresVersion) else { return nil }
        let options = selection?.options ?? self.options
        let offer = selection?.offer ?? self.offer
        guard picks.keys.allSatisfy({ key in options.contains { $0.key == key } }) else { return nil }
        var values: [String: String] = [:]
        var choices: [SavedRequestOption] = []
        for field in options {
            guard let value = picks[field.key] ?? field.default, !value.isEmpty,
                  let choice = field.choices.first(where: { $0.value == value }) else { return nil }
            values[field.key] = value
            choices.append(SavedRequestOption(version: field.version, destination: field.destination,
                                              label: field.label, valueLabel: choice.label))
        }
        if offer.isEmpty {
            guard options.isEmpty else { return nil }
            return RequestSettings(optionsOffer: nil, options: nil, intent: nil)
        }
        return RequestSettings(optionsOffer: offer, options: values,
            intent: selection.map { RequestIntent(selection: $0.version, offer: $0.offer) },
            choices: choices)
    }
}

/// Only a response for the current season set may supply a submission token.
/// The title-wide offer remains the source of eligible upgrade seasons.
struct RequestPlanDraft {
    let title: RequestOffer
    let isSeries: Bool
    private(set) var requireVersion: Bool
    private(set) var requireSeason: Bool
    private(set) var version: String?
    private(set) var seasons: [Int] = []
    private var scoped: RequestOffer?
    private(set) var picks: [String: String] = [:]
    /// A newer offer no longer allows something that was chosen here.
    private(set) var choicesChanged = false
    private var isCarried = false
    /// The choice went with an older offer and nothing replaced it yet.
    private var lostVersion = false
    private var lostSeasons = false

    init(title: RequestOffer, isSeries: Bool, requireVersion: Bool = false, requireSeason: Bool = false) {
        self.requireSeason = requireSeason
        self.requireVersion = requireVersion || title.requiresVersion
        self.title = title
        self.isSeries = isSeries
    }

    var upgradeSeasons: [Int]? {
        guard isSeries, title.upgrade == true else { return nil }
        return title.availableVersions.first { $0.version == version }?.availableSeasons ?? []
    }

    var current: RequestOffer? {
        if requireSeason && seasons.isEmpty { return nil }
        if let upgradeSeasons, seasons.isEmpty || !Set(seasons).isSubset(of: upgradeSeasons) { return nil }
        return seasons.isEmpty ? title : scoped
    }

    var settings: RequestSettings? {
        guard version != nil || !requireVersion else { return nil }
        return current?.settings(version: version, picks: picks)
    }

    /// The same choices against a newer offer. Only what it no longer allows
    /// goes, and that needs a new choice instead of widening the request.
    func carried(onto new: Self, requestable: Set<Int>) -> Self {
        var next = new
        next.isCarried = true
        next.choicesChanged = choicesChanged
        next.lostVersion = lostVersion
        next.lostSeasons = lostSeasons
        let offered = new.title.availableVersions.first { $0.version == version }
        let allowed = new.title.upgrade == true ? Set(offered?.availableSeasons ?? []) : requestable
        next.seasons = seasons.filter(allowed.contains)
        if next.seasons != seasons {
            next.choicesChanged = true
            if next.seasons.isEmpty { next.lostSeasons = true }
        }
        // Outside an upgrade, the named seasons' own offer lists the versions.
        if version == nil || offered != nil || (new.title.upgrade != true && !next.seasons.isEmpty) {
            next.version = version
        } else {
            next.lostVersion = true
            next.choicesChanged = true
        }
        if next.lostVersion { next.requireVersion = true }
        if next.lostSeasons { next.requireSeason = true }
        next.picks = picks
        next.dropInvalidPicks()
        return next
    }

    /// Keys and values belong to one offer's token, so a pick is valid only
    /// while that offer stands. Without a current offer they wait for it.
    private mutating func dropInvalidPicks() {
        guard let current else { return }
        let options = version == nil ? current.options
            : current.availableVersions.first { $0.version == version }?.options ?? []
        let valid = picks.filter { pick in
            options.contains { $0.key == pick.key && $0.choices.contains { $0.value == pick.value } }
        }
        if valid.count < picks.count { choicesChanged = true }
        picks = valid
    }

    mutating func pick(_ value: String, for key: String) {
        picks[key] = value
        choicesChanged = false
    }

    mutating func chooseVersion(_ choice: String?) {
        choicesChanged = false
        isCarried = false
        lostVersion = false
        version = choice
        picks = [:]
        if title.upgrade == true { selectSeasons([]) }
    }

    mutating func selectSeasons(_ selection: [Int]) {
        choicesChanged = false
        isCarried = false
        lostSeasons = false
        seasons = selection.sorted()
        scoped = nil
        picks = [:]
    }

    mutating func install(_ offer: RequestOffer, for scope: [Int]) {
        guard scope == seasons else { return }
        scoped = offer
        if isCarried, let version, !offer.availableVersions.contains(where: { $0.version == version }) { choicesChanged = true }
        dropInvalidPicks()
    }
}
