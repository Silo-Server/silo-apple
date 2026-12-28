#if DEBUG
import Foundation

/// Signs in without typing: the `-debugServer` launch arguments and the
/// `login` command of `scripts/silo-app`.
@MainActor
enum DebugSignIn {
    enum Failure: Error { case noSelectableProfile }

    static func run(server: String, username: String, password: String, router: AppRouter) async throws {
        _ = try await AuthService.shared.checkServer(url: server)
        try await AuthService.shared.login(username: username, password: password)
        let profiles = try await StartupContentPrefetcher.fetchProfiles()
        guard let profile = profiles.first(where: \.isPrimary)
            ?? (profiles.count == 1 ? profiles.first : nil) else { throw Failure.noSelectableProfile }
        try await open(profile, pin: nil, router: router)
    }

    static func open(_ profile: UserProfile, pin: String?, router: AppRouter) async throws {
        try await AuthService.shared.selectProfile(profileId: profile.id, proof: pin.map(ProfilePINProof.pin), requiresPIN: profile.hasPin)
        StartupContentPrefetcher.prefetchAuthenticatedContent()
        await PlayerSettings.shared.refreshFromServer()
        router.resetToHome()
    }
}
#endif
