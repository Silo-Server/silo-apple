#if os(tvOS)
import SwiftUI

/// Everything the root Settings view needs to present one modal picker.
struct TVSettingsPickerRequest {
    let title: LocalizedStringResource
    let options: [TVSettingsOption]
    let selection: Binding<String>
    var subtitlePreviewAppearance: SubtitleAppearance? = nil

    // Inheritance is a card action. Arrow presses move between concrete
    // values starting at the one displayed, even when it came from a profile.
    var effectiveID: String? = nil

    var stepOptions: [TVSettingsOption] {
        guard effectiveID != nil else { return options }
        return options.filter { $0.id != SettingsViewModel.useProfileSettingTag }
    }

    var stepID: String { effectiveID ?? selection.wrappedValue }
}

extension Array where Element == TVSettingsOption {
    func neighbor(of id: String, increasing: Bool) -> String? {
        guard let index = firstIndex(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            return increasing ? first?.id : last?.id
        }
        let next = index + (increasing ? 1 : -1)
        return indices.contains(next) ? self[next].id : nil
    }
}
#endif
