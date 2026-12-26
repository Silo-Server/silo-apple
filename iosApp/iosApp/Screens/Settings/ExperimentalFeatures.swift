import Foundation
import Observation

/// A feature that ships dark and is opted into per device from Settings.
enum ExperimentalFeature: String, CaseIterable {
    case watchParty

    /// The Settings toggle's action: stores the choice and updates any live
    /// state the feature owns.
    @MainActor func setEnabled(_ enabled: Bool) {
        switch self {
        case .watchParty: WatchPartyEntry.setEnabled(enabled)
        }
    }
}

/// Device-local switches for optional features in General › Features.
/// Watch Party is enabled by default on all builds; a stored choice still wins.
@MainActor @Observable
final class ExperimentalFeatures {
    static let shared = ExperimentalFeatures()

    private var enabled: Set<ExperimentalFeature>

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = Set(ExperimentalFeature.allCases.filter { feature in
            let key = Self.key(for: feature)
            return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
        })
    }

    func isEnabled(_ feature: ExperimentalFeature) -> Bool {
        enabled.contains(feature)
    }

    func setEnabled(_ feature: ExperimentalFeature, _ value: Bool) {
        if value { enabled.insert(feature) } else { enabled.remove(feature) }
        defaults.set(value, forKey: Self.key(for: feature))
    }

    private static func key(for feature: ExperimentalFeature) -> String {
        "experimental.\(feature.rawValue)"
    }
}
