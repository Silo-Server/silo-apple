import Foundation

@Observable
@MainActor
class ProfileSelectionViewModel {
    var profiles: [UserProfile] = []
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
    private let launchPreferences: ProfileLaunchPreferences

    init(launchPreferences: ProfileLaunchPreferences = .shared) {
        self.launchPreferences = launchPreferences
        let account = AuthService.shared.activeAccount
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

    /// A picker can reopen offline, so its caches must agree with the
    /// selection rules applied here before the next refresh.
    func apply(_ result: ProfileSaveResult, edit: HouseholdProfileEdit) {
        guard edit.manager.account.localAccountId == AccountScope.current?.localAccountId,
              edit.manager.account.serverId == ServerRegistry.shared.activeServerId else { return }
        let invalidateSelection: Bool
        switch result {
        case .reload: return
        case .unconfirmedAccess:
            // A lost reply to a PIN change or deletion makes the old row
            // unsafe. A partial list could auto-open the one remaining row.
            // Use the picker's loading and Retry states until a fresh read.
            profiles = []
            isLoading = true
            invalidateSelection = true
        case .deleted:
            profiles.removeAll { $0.id == edit.profile.id }
            invalidateSelection = true
        case .updated(let saved):
            guard let index = profiles.firstIndex(where: { $0.id == saved.id }) else { return }
            invalidateSelection = profiles[index].hasPin != saved.hasPin
            profiles[index] = saved
        }
        if invalidateSelection, let accountID = edit.manager.account.localAccountId,
           launchPreferences.rememberedProfile(forAccount: accountID)?.profileID == edit.profile.id {
            launchPreferences.clearRememberedProfile(forAccount: accountID)
        }
        pickerGeneration = UUID()
        isRefreshing = false
        // A new picker reads this account-wide list before the disk cache.
        ResponseCache.shared.set(profiles, for: CacheKey.profiles)
        let cached = profiles.map(AccountProfile.init)
        Task {
            if await TokenStore.shared.updateCachedProfiles(cached, maxProfiles: edit.household.maxProfiles,
                                                            expected: edit.manager.account) {
                AccountDirectory.shared.reload()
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
        profiles.first(where: \.isPrimary)
            ?? (profiles.count == 1 ? profiles.first : nil)
    }

    /// Reserve the picker before starting a task so a second tap cannot
    /// start another selection while the first one is suspended.
    private(set) var selectingProfileID: String?

    func beginSelection(_ profile: UserProfile) -> Bool {
        guard selectingProfileID == nil, rememberOffer == nil,
              profiles.contains(where: { $0.id == profile.id && !$0.hasPin }) else { return false }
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
        let picker = router.profileFlowRevision
        guard await clearTemporaryManagementContextIfNeeded() else {
            throw ProfileManagementError.temporaryContextCleanupFailed
        }
        guard let current = profiles.first(where: { $0.id == profile.id }),
              current.hasPin == profile.hasPin else { throw ProfileTransitionError.identityChanged }
        guard router.profileFlowRevision == picker else { return }
        try await auth.selectProfile(
            profileId: profile.id,
            pin: pin,
            requiresPIN: profile.hasPin
        )
        guard router.canOpenHome(fromPicker: picker) else { return }
        // Identity is committed at this point, so reveal Home immediately.
        // Optional settings and content warm-up must never hold the profile
        // card on screen behind a slow server request: the cover waits for
        // the first screen only briefly. The settings only get a head start,
        // because until they arrive a title page picks its file with the
        // quality this device last saved for the profile. Home's rows come
        // next, because a profile new to this device has none to show.
        let finishCheck = profile.hasPin ? nil : router.beginPickedAccountCheck()
        await HTTPClient.startAhead {
            await PlayerSettings.shared.refreshFromServer()
            finishCheck?()
        }
        guard router.canOpenHome(fromPicker: picker) else { return }
        await HTTPClient.startAhead { _ = try? await StartupContentPrefetcher.fetchHomeSections() }
        guard router.canOpenHome(fromPicker: picker) else { return }
        #if os(tvOS)
        StartupContentPrefetcher.prefetchAuthenticatedContent()
        if launchPreferences.isRememberOfferPending {
            rememberOffer = profile
            return
        }
        router.resetToHome()
        #else
        let content = StartupContentPrefetcher.prefetchAuthenticatedContent()
        await openHome(for: profile, picker: picker, content: content, router: router)
        #endif
    }

    #if !os(tvOS)
    /// Home goes in under the cover, so it never shows half changed.
    private func openHome(
        for profile: UserProfile, picker: Int, content: Task<Void, Never>, router: AppRouter
    ) async {
        guard router.canOpenHome(fromPicker: picker) else { return }
        if router.profileCover == nil {
            router.coverApp(opening: profile)
            try? await Task.sleep(for: .seconds(AppRouter.profileCoverFade))
            guard router.canOpenHome(fromPicker: picker) else { return }
        }
        router.resetToHome()
        router.uncoverApp(after: content)
    }
    #endif

    /// The picker itself has no active profile, but the server requires the
    /// primary household profile for profile management. Borrow it for
    /// the editor, then clear it when the editor closes.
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
