import Foundation

/// A preset reference, an uploaded picture or initials. Retain the original
/// URL even when the current catalog no longer contains the saved picture.
struct ProfileDraft {
    var name: String
    var avatar: String
    var avatarURL: String?
    var photo: Data?
    var pin = ""
    var removePin = false
    var isChild: Bool
    var maxContentRating: String
    var maxAdvisoryAge: Int?
    var requireAdvisoryAge: Bool
    var maxPlaybackQuality: String
    var libraryRestrictionsEnabled: Bool
    var allowedLibraryIds: Set<Int>
    var requestsAllowed: Bool

    init(profile: APIv2Profile? = nil) {
        name = profile?.name ?? ""
        avatar = profile?.avatar ?? ""
        avatarURL = profile?.avatarUrl
        isChild = profile?.isChild ?? false
        maxContentRating = profile?.maxContentRating ?? ""
        maxAdvisoryAge = profile?.maxAdvisoryAge
        requireAdvisoryAge = profile?.requireAdvisoryAge ?? false
        maxPlaybackQuality = profile?.maxPlaybackQuality ?? ""
        libraryRestrictionsEnabled = profile?.libraryRestrictionsEnabled ?? false
        allowedLibraryIds = Set((profile?.allowedLibraryIds ?? []).compactMap { Int($0) })
        requestsAllowed = profile?.requestsAllowed ?? true
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    mutating func chooseAvatar(_ preset: ProfileAvatarCatalog.Preset?) {
        avatar = preset?.ref ?? ""
        avatarURL = preset?.url
        photo = nil
    }

    /// Compare only the fields this form owns. A rename must not replace
    /// an upload, reset a PIN or overwrite limits changed on another device.
    func patch(for edit: HouseholdProfileEdit) -> APIv2ProfilePatch? {
        let initial = ProfileDraft(profile: edit.profile)
        var patch = APIv2ProfilePatch()
        if trimmedName != initial.name {
            patch.name = trimmedName
        }
        if photo == nil, avatar != initial.avatar {
            patch.avatar = avatar.isEmpty ? .clear : .set(avatar)
        }
        if removePin && edit.profile.hasPin {
            patch.pin = .clear
        } else if !pin.isEmpty {
            patch.pin = .set(pin)
        }
        if isChild != initial.isChild {
            patch.isChild = isChild
        }
        if maxContentRating != initial.maxContentRating {
            patch.maxContentRating = maxContentRating.isEmpty ? .clear : .set(maxContentRating)
        }
        if maxPlaybackQuality != initial.maxPlaybackQuality {
            patch.maxPlaybackQuality = maxPlaybackQuality.isEmpty ? .clear : .set(.init(wireValue: maxPlaybackQuality))
        }
        if edit.household.maxAdvisoryAgeSupported == true {
            if maxAdvisoryAge != initial.maxAdvisoryAge {
                patch.maxAdvisoryAge = maxAdvisoryAge.map { .set($0) } ?? .clear
            }
            if edit.household.requireAdvisoryAgeSupported == true,
               requireAdvisoryAge != initial.requireAdvisoryAge || patch.maxAdvisoryAge == .clear {
                patch.requireAdvisoryAge = maxAdvisoryAge != nil && requireAdvisoryAge
            }
        }
        if edit.household.requestsAllowedSupported == true, requestsAllowed != initial.requestsAllowed {
            patch.requestsAllowed = requestsAllowed
        }
        if !edit.profile.isPrimary, libraryRestrictionsEnabled != initial.libraryRestrictionsEnabled ||
            (libraryRestrictionsEnabled && allowedLibraryIds != initial.allowedLibraryIds) {
            patch.libraryRestrictionsEnabled = libraryRestrictionsEnabled
            patch.allowedLibraryIds = libraryRestrictionsEnabled ? allowedLibraryIds.sorted().map(String.init) : []
        }
        return patch == APIv2ProfilePatch() ? nil : patch
    }
}
