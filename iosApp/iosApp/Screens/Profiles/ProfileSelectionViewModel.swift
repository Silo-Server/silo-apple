import Foundation

@Observable
@MainActor
class ProfileSelectionViewModel {
    var profiles: [UserProfile] = []
    #if os(tvOS)
    var tvFaces = [SyncTVFace]()
    var offlineServers = [String]()
    private var localProfiles: [UserProfile]?

    func tileID(for remembered: String?) -> String? {
        guard localProfiles != nil else { return remembered }
        let active = auth.activeAccount?.id
        return tvFaces.first { face in
            face.links.contains { $0.member.account == active && $0.profile.id == remembered }
        }?.id
    }
    #endif
    private var pickerGeneration = UUID()
    var isLoading: Bool = false
    var isRefreshing: Bool = false
    var error: ErrorState?
    /// The account holds a temporary password: the server refuses profiles
    /// until it is replaced, so the picker hands over to the password change.
    private(set) var requiresPasswordChange = false

    /// Whether `error` hands the picker over to the password change. Apple TV
    /// has no password change, since three passwords are a lot to type with a
    /// remote: its picker shows the error, which sends the person to the
    /// mobile app or the web. Changing the password there ends this session,
    /// so Retry then lands on sign-in.
    nonisolated static func handsOffToPasswordChange(_ error: Error) -> Bool {
        #if os(tvOS)
        false
        #else
        PasswordChangeModel.isRequired(by: error)
        #endif
    }
    private(set) var isUsingTemporaryManagementContext: Bool = false
    private(set) var isClearingTemporaryManagementContext: Bool = false
    private var temporaryManagementProfileID: String?
    private var temporaryManagementCleanupTask: Task<Bool, Never>?

    /// The profile just picked on a fresh Apple TV, while the TV asks
    /// whether to open it automatically from now on. Home waits for the answer.
    var rememberOffer: UserProfile?

    private let auth = AuthService.shared
    private let launchPreferences = ProfileLaunchPreferences.shared

    init() {
        let account = AuthService.shared.activeAccount
        #if os(tvOS)
        if let account, (try? SyncTVInboxes.shared.profileMembers().contains { $0.epoch == account.epoch }) == true {
            accountName = account.username
            isLoading = true
            return
        }
        #endif
        if let cached: [UserProfile] = ResponseCache.shared.get(CacheKey.profiles) {
            profiles = cached
        } else if let account {
            // The list cached on the account, so the picker draws offline.
            profiles = account.cachedProfiles.map(UserProfile.init)
        }
        accountName = account?.username
    }

    /// Fetch the open account's profiles from the server. When it can't be
    /// reached, the account's cached list stays on screen.
    func loadProfiles() async {
        let generation = UUID()
        pickerGeneration = generation
        let revision = TokenStore.shared.selectionRevision
        let epoch = auth.activeAccount?.epoch
        func current() -> Bool {
            !Task.isCancelled && generation == pickerGeneration &&
                revision == TokenStore.shared.selectionRevision && epoch == auth.activeAccount?.epoch
        }
        if profiles.isEmpty {
            isLoading = true
        } else {
            isRefreshing = true
        }
        error = nil
        defer {
            if generation == pickerGeneration {
                isLoading = false
                isRefreshing = false
            }
        }

        do {
            #if os(tvOS)
            if let active = auth.activeAccount, let snapshot = try await SyncTVProfiles.shared.load(active: active) {
                guard current() else { return }
                tvFaces = snapshot.faces
                offlineServers = snapshot.offline
                localProfiles = snapshot.local
                profiles = tvFaces.map(\.tile)
                if profiles.isEmpty { self.error = ErrorState(SyncFailure.unavailable) }
                return
            }
            guard current() else { return }
            tvFaces = []
            localProfiles = nil
            offlineServers = []
            #endif
            let fresh = try await StartupContentPrefetcher.fetchProfiles()
            guard current() else { return }
            profiles = fresh
        } catch {
            guard current() else { return }
            if Self.handsOffToPasswordChange(error) {
                requiresPasswordChange = true
            } else if profiles.isEmpty {
                self.error = ErrorState(error)
            }
        }
    }

    /// The signed-in account's username, shown under the title: the saved
    /// one until `loadAccount` reads it from the server.
    private(set) var accountName: String?

    func loadAccount() async {
        let revision = TokenStore.shared.selectionRevision
        if let username = try? await SiloAPI.shared.currentUser().username,
           !Task.isCancelled, revision == TokenStore.shared.selectionRevision {
            accountName = username
        }
    }

    var primaryProfile: UserProfile? {
        #if os(tvOS)
        let candidates = localProfiles ?? profiles
        #else
        let candidates = profiles
        #endif
        return candidates.first(where: \.isPrimary)
            ?? (candidates.count == 1 ? candidates.first : nil)
    }

    /// Reserve the picker before starting a task so a second tap cannot
    /// start another selection while the first one is suspended.
    private(set) var selectingProfileID: String?

    func beginSelection(_ profile: UserProfile) -> Bool {
        guard selectingProfileID == nil, rememberOffer == nil else { return false }
        selectingProfileID = profile.id
        return true
    }

    /// Select a profile that has no PIN and navigate to home.
    func completeSelection(_ profile: UserProfile, router: AppRouter) async {
        guard selectingProfileID == profile.id else { return }
        defer { selectingProfileID = nil }
        do {
            try await select(profile, pin: nil, router: router)
        } catch {
            if Self.handsOffToPasswordChange(error) {
                requiresPasswordChange = true
            } else {
                self.error = ErrorState(error)
            }
        }
    }

    /// Select a profile with a PIN. Throws so the PIN prompt can handle a
    /// wrong PIN itself.
    func selectProfileWithPIN(_ profile: UserProfile, pin: String, router: AppRouter) async throws {
        try await select(profile, pin: pin, router: router)
    }

    private func select(_ profile: UserProfile, pin: String?, router: AppRouter) async throws {
        guard await clearTemporaryManagementContextIfNeeded() else {
            throw ProfileManagementError.temporaryContextCleanupFailed
        }
        #if os(tvOS)
        let opened: UserProfile
        if let face = tvFaces.first(where: { $0.id == profile.id }) {
            guard profile == face.tile else { throw SyncFailure.changed }
            opened = try await SyncTVProfiles.shared.select(face, pin: pin)
        } else {
            guard localProfiles == nil, !profile.id.contains("/") else { throw SyncFailure.changed }
            SyncTVProfiles.shared.lock()
            try await auth.selectProfile(profileId: profile.id, pin: pin, requiresPIN: profile.hasPin)
            opened = profile
        }
        #else
        try await auth.selectProfile(profileId: profile.id, pin: pin, requiresPIN: profile.hasPin)
        #endif
        #if os(iOS)
        // Identity is committed at this point, so reveal Home immediately.
        // Optional settings and content warm-up must never hold the profile
        // card on screen behind a slow server request.
        router.resetToHome()
        StartupContentPrefetcher.prefetchAuthenticatedContent()
        Task { await PlayerSettings.shared.refreshFromServer() }
        #else
        StartupContentPrefetcher.prefetchAuthenticatedContent()
        await PlayerSettings.shared.refreshFromServer()
        #if os(tvOS)
        if launchPreferences.isRememberOfferPending {
            rememberOffer = opened
            return
        }
        #endif
        router.resetToHome()
        #endif
    }

    /// The picker itself has no active profile, but the server requires the
    /// primary household profile (or admin role) for profile management.
    /// Borrow that context just long enough to create a profile, then clear it.
    func prepareForProfileManagement(pin: String? = nil) async throws {
        guard let primaryProfile else {
            throw ProfileManagementError.primaryProfileUnavailable
        }
        try await auth.selectProfile(
            profileId: primaryProfile.id,
            pin: pin,
            requiresPIN: primaryProfile.hasPin,
            rememberSelection: false
        )
        temporaryManagementProfileID = primaryProfile.id
        isUsingTemporaryManagementContext = true
    }

    @discardableResult
    func clearTemporaryManagementContextIfNeeded() async -> Bool {
        if let temporaryManagementCleanupTask {
            return await temporaryManagementCleanupTask.value
        }
        guard isUsingTemporaryManagementContext,
              let temporaryManagementProfileID else { return true }
        let cleanupTask = Task {
            await auth.deactivateProfile(
                preserveRememberedProfile: true,
                expectedProfileID: temporaryManagementProfileID
            )
        }
        isClearingTemporaryManagementContext = true
        temporaryManagementCleanupTask = cleanupTask
        let deactivated = await cleanupTask.value
        temporaryManagementCleanupTask = nil
        isClearingTemporaryManagementContext = false
        let temporaryContextIsGone = auth.profileId != temporaryManagementProfileID
        if deactivated || temporaryContextIsGone {
            isUsingTemporaryManagementContext = false
            self.temporaryManagementProfileID = nil
        }
        return deactivated || temporaryContextIsGone
    }
}

private enum ProfileManagementError: LocalizedError {
    case primaryProfileUnavailable
    case temporaryContextCleanupFailed

    var errorDescription: String? {
        switch self {
        case .primaryProfileUnavailable:
            return AppLanguage.string(.profilesErrorNoPrimaryManage)
        case .temporaryContextCleanupFailed:
            return AppLanguage.string(.profilesErrorCreateUnfinished)
        }
    }
}
