import Foundation

// MARK: - Profiles

/// The profile fields the onboarding tour can change. All fields are
/// optional so the caller can patch one or many at a time;
/// `asAPIv2Patch` turns it into the `PATCH /api/v2/profiles/{id}` body.
struct UpdateProfileBody {
    /// Streaming quality ceiling preset ("auto", "1080p", "4k"). Written by
    /// the onboarding tour's quality step.
    var qualityPreference: String?
    var subtitleLanguage: String?
    var subtitleMode: String?
    /// Preferred metadata language (ISO 639-1; `""` = inherit the library
    /// default, sent as a clearing `null`).
    var preferredMetadataLanguage: String?
    var autoSkipIntro: Bool?
    var autoSkipCredits: Bool?
}

struct VerifyPinRequest: Encodable {
    let pin: String
}

struct VerifyPinResponse: Decodable {
    let valid: Bool
    let profileToken: String?
}

/// The new-profile form's values. `APIv2Client.createHouseholdProfile`
/// turns it into the `POST /api/v2/profiles` body (`APIv2ProfileCreate`),
/// sending the library IDs as strings.
struct CreateProfileRequestBody {
    let name: String
    let avatar: String?
    let pin: String?
    let isChild: Bool?
    let maxContentRating: String?
    let libraryRestrictionsEnabled: Bool
    let allowedLibraryIds: [Int]
    /// nil omits the member, which the server reads as allowed. Set it only
    /// when `HouseholdProfileList.requestsAllowedSupported` is true: the
    /// server rejects members it does not know.
    var requestsAllowed: Bool? = nil
}

/// Labels arrive in the requested app language. IDs are stable across languages.
struct ProfileAvatarCatalog: Decodable {
    struct Category: Decodable, Identifiable {
        let id: String
        let label: String
        let presets: [Preset]
    }

    struct Preset: Decodable, Identifiable {
        let id: String
        let label: String
        let url: String
        var imageUrl: String? = nil
        var ref: String { "preset:\(id)" }

        /// The signed picture. An older server has only the public path, and
        /// any other address is ignored, so a catalog cannot name another origin.
        var pictureURL: String {
            guard let imageUrl, imageUrl.hasPrefix("/api/v2/profile-avatars/\(id).") else { return url }
            return imageUrl
        }
    }

    let categories: [Category]

    /// The same rule applies when a saved profile only has a preset ref.
    static func imagePath(for id: String) -> String? {
        guard id.range(of: #"\Afarm-[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return "/profile-avatars/\(id).png"
    }

    /// Duplicate IDs make selection ambiguous. Never hand an arbitrary catalog
    /// URL to the image loader, even if the server also supplies a valid ID.
    var isValid: Bool {
        var categoryIDs = Set<String>()
        var presetIDs = Set<String>()
        for category in categories {
            guard !category.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  categoryIDs.insert(category.id).inserted,
                  !category.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !category.presets.isEmpty else { return false }
            for preset in category.presets {
                guard Self.imagePath(for: preset.id) == preset.url,
                      presetIDs.insert(preset.id).inserted,
                      !preset.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            }
        }
        return !categories.isEmpty
    }
}

/// `GET /api/v2/profiles` rows plus the optional members the server accepts.
struct HouseholdProfileList {
    let profiles: [UserProfile]
    /// The server accepts `requests_allowed` on profile create and update.
    let requestsAllowedSupported: Bool
    let farmAvatarsSupported: Bool
    /// How many profiles the account may have; nil when the server didn't
    /// say (`APIv2ProfileCollection.maxProfiles`).
    let maxProfiles: Int?
}

// MARK: - Library collections

/// One ordered section of a library's Collections tab: either a named group
/// or the anonymous "Ungrouped" bucket. UI-side type, mapped from the v2
/// `APIv2LibraryCollectionTab`.
struct LibraryCollectionSection: Identifiable, Hashable {
    /// Stable identifier — the group id for named sections, or
    /// `"__ungrouped__"` for the anonymous bucket.
    let id: String
    /// Display name. Empty for the anonymous Ungrouped bucket.
    let name: String
    /// Defaults to [LibraryCollectionKind.regular] for the flat-fallback
    /// and Ungrouped sections.
    let kind: LibraryCollectionKind
    let collections: [LibraryCollection]
}
