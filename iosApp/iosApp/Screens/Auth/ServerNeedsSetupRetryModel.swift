import Foundation

/// Retry state for the "server needs setup" screen, shared by
/// `ServerNeedsSetupView` (iOS/macOS) and `TVServerNeedsSetupView` (tvOS).
/// The views keep only their layout and focus; this model re-probes the
/// active server and reports whether it still waits for administrator setup.
@Observable
@MainActor
final class ServerNeedsSetupRetryModel {
    private(set) var isChecking = false
    private(set) var error: String?

    @ObservationIgnored private var retryTask: Task<Void, Never>?

    /// Re-probes the active server. If it is now set up, calls `onReady`
    /// (the screens pop back to the login screen beneath them in the
    /// `.needsLogin` stack); otherwise surfaces a gentle nudge. The result is
    /// dropped if the check is cancelled or the active server changes while
    /// it runs. Does nothing while a check is already running.
    func retry(onReady: @escaping @MainActor () -> Void) {
        guard !isChecking else { return }
        isChecking = true
        error = nil
        let expectedServerURL = AuthService.shared.serverUrl
        retryTask = Task { @MainActor in
            do {
                let status = try await AuthService.shared.checkServer(url: expectedServerURL)
                guard !Task.isCancelled else { return }
                isChecking = false
                retryTask = nil
                guard AuthService.shared.serverUrl == expectedServerURL else { return }
                if status.needsSetup {
                    error = AppLanguage.string(.notReadyStill)
                } else {
                    onReady()
                }
            } catch {
                guard !Task.isCancelled else { return }
                isChecking = false
                retryTask = nil
                self.error = AppLanguage.string(.notReadyUnreachable)
            }
        }
    }

    /// Cancels a running check and suppresses its result.
    func cancel() {
        retryTask?.cancel()
        retryTask = nil
        isChecking = false
    }
}
