#if os(iOS)
import Foundation

/// Pure client-side mirror of `web/src/lib/permissions.ts` and `MediaItemMenu.tsx`.
///
/// Admin powers apply only on the admin account's primary household profile
/// (or when no profile is selected). When an active `profileId` is selected,
/// fail closed until the matching `UserProfile` record has loaded so a kid or
/// non-primary profile never briefly sees admin curation chrome.
enum MetadataCurationPolicy {
    static let permissionMetadataCuration = "metadata_curation"

    static func isActingAdmin(
        account: APIv2Account?,
        profile: UserProfile?,
        activeProfileId: String? = nil
    ) -> Bool {
        guard account?.role == .admin else { return false }
        if let activeProfileId, !activeProfileId.isEmpty {
            guard let profile, profile.id == activeProfileId else { return false }
            return profile.isPrimary
        }
        guard let profile else { return true }
        return profile.isPrimary
    }

    static func hasPermission(
        _ permission: String,
        account: APIv2Account?,
        profile: UserProfile?,
        activeProfileId: String? = nil
    ) -> Bool {
        guard let account else { return false }
        if isActingAdmin(account: account, profile: profile, activeProfileId: activeProfileId) {
            return true
        }
        return account.permissions?.contains(permission) == true
    }

    static func canCurateMetadata(
        account: APIv2Account?,
        profile: UserProfile?,
        activeProfileId: String? = nil
    ) -> Bool {
        hasPermission(
            permissionMetadataCuration,
            account: account,
            profile: profile,
            activeProfileId: activeProfileId
        )
    }

    static func canEditArtwork(
        account: APIv2Account?,
        profile: UserProfile?,
        activeProfileId: String? = nil
    ) -> Bool {
        isActingAdmin(account: account, profile: profile, activeProfileId: activeProfileId)
    }
}

/// Bound when the session loads. A delayed picker or poll always uses this owner.
struct MetadataAccess: Sendable {
    let auth: CapturedOrdinaryRequestAuth
    let account: APIv2Account
    let capabilities: MetadataCatalogCapabilities?

    @MainActor var isCurrent: Bool {
        SessionConfiguration.shared.metadataAccess?.auth.sameCredentialIdentity(as: auth) == true
    }

    @MainActor var canCurate: Bool {
        MetadataCurationPolicy.canCurateMetadata(account: account, profile: CurrentProfileStore.shared.freshProfile,
                                                activeProfileId: auth.profileId)
    }

    @MainActor var canEditArtwork: Bool {
        MetadataCurationPolicy.canEditArtwork(account: account, profile: CurrentProfileStore.shared.freshProfile,
                                             activeProfileId: auth.profileId)
    }
}

// MARK: - Curation Change Broadcast & Cache Invalidation

struct MetadataItemChangeEvent: Equatable, Sendable {
    let contentId: String
    let replacedByContentId: String?
    let seriesId: String?
    let libraryId: Int?

    var translationCompleted = false

    func replacement(for id: String, library: Int?) -> String? {
        guard id == contentId, let newID = replacedByContentId, !newID.isEmpty, newID != id,
              libraryId == nil || library == libraryId else { return nil }
        return newID
    }
}

extension Notification.Name {
    /// Posted after metadata, artwork, match, or refresh changes land so open
    /// detail views reload (or swap `contentId`) and grids refetch updated DTOs.
    static let metadataItemDidChange = Notification.Name("Silo.metadataItemDidChange")
}

@MainActor
enum MetadataCurationCache {
    static func invalidate(_ target: MetadataCurationTarget, replacedBy newID: String? = nil,
                           libraryId: Int? = nil, translationCompleted: Bool = false) {
        let ids = Set([target.contentId, newID, target.seriesId].compactMap { $0 })
        for id in ids { ResponseCache.shared.removeItemMetadata(contentId: id) }
        PersonalStateSync.invalidateDerivedLists()
        // Shared items contribute to both scoped and all-library filter lists.
        ResponseCache.shared.removeAll(withPrefix: CacheKey.catalogFiltersPrefix)
        let event = MetadataItemChangeEvent(contentId: target.contentId, replacedByContentId: newID,
                                            seriesId: target.seriesId, libraryId: libraryId ?? target.libraryId,
                                            translationCompleted: translationCompleted)
        NotificationCenter.default.post(name: .metadataItemDidChange, object: event)
    }
}
#endif
