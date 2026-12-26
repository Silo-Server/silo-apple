import Foundation

/// What one speed test measured on the regular path and then on the direct
/// one, over one network. A start takes the direct path unless this says it
/// is slow there and the regular one is much faster.
struct DirectRouteComparison: Codable, Equatable, Sendable {
    let regularKbps: Int
    let directKbps: Int
    /// The direct path is at least this fast: its test never saw it settle.
    let directIsLowerBound: Bool
    let measuredAt: Date

    /// A direct path this fast is always taken: it carries any video, so a
    /// faster regular one would show the viewer nothing.
    static let directFastEnoughKbps = 100_000
    /// How many times as fast as a slower direct path the regular one has to
    /// be before a start takes it instead.
    static let regularMargin = 2
    /// How long a comparison that chose the direct path stands.
    static let directLifetime: TimeInterval = 7 * 24 * 60 * 60
    /// How long one that chose the regular path stands. Shorter, so a
    /// network that was slow for a while goes back to the direct path.
    static let regularLifetime: TimeInterval = 24 * 60 * 60

    var prefersRegular: Bool {
        !directIsLowerBound && directKbps < Self.directFastEnoughKbps
            && regularKbps >= directKbps * Self.regularMargin
    }

    func isCurrent(at now: Date) -> Bool {
        // A clock set back leaves a comparison from the future, which would
        // stand for as long as the clock is behind.
        (0..<(prefersRegular ? Self.regularLifetime : Self.directLifetime)).contains(now.timeIntervalSince(measuredAt))
    }
}

/// The last comparison of each network, per saved account, on this device.
///
/// The key is one of the account's local keys (``AccountScopedKeyAdoption``),
/// so the comparisons go when the account is removed.
struct DirectRouteComparisonStore {
    /// The networks remembered for one account; the oldest goes first.
    static let networkLimit = 16

    var defaults: SharedDefaults = .shared

    func comparison(for account: AccountSelection, network: String, at now: Date = Date()) -> DirectRouteComparison? {
        all(for: account)[network].flatMap { $0.isCurrent(at: now) ? $0 : nil }
    }

    func set(_ comparison: DirectRouteComparison, for account: AccountSelection, network: String) {
        var kept = all(for: account)
        kept[network] = comparison
        while kept.count > Self.networkLimit, let oldest = kept.min(by: { $0.value.measuredAt < $1.value.measuredAt }) {
            kept[oldest.key] = nil
        }
        guard let data = try? JSONEncoder().encode(kept) else { return }
        defaults.set(data, forKey: Self.key(for: account))
    }

    private func all(for account: AccountSelection) -> [String: DirectRouteComparison] {
        defaults.data(forKey: Self.key(for: account))
            .flatMap { try? JSONDecoder().decode([String: DirectRouteComparison].self, from: $0) } ?? [:]
    }

    static func key(for account: AccountSelection) -> String {
        AccountScopedKeyAdoption.key(
            "silo.directConnections.routeComparisons", serverId: account.serverId,
            localAccountId: account.localAccountId, profileId: "account")
    }
}
