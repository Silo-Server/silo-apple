import Foundation
import SwiftUI

@MainActor
@Observable
final class LoginViewModel {
    var username: String = ""
    var password: String = ""
    var isLoading: Bool = false
    /// Settable so tests can stage the error the form shows.
    var error: FormError?
    /// What this server offers, once discovery answered.
    var discovery: SignInDiscovery = .loading
    /// Numbers `loadSignInOptions` reads; only the newest one publishes.
    @ObservationIgnored private var discoveryReads = 0
    /// Whether the server emails password reset links on request, so the
    /// password form offers "Forgot password?" instead of pointing at the admin.
    var offersPasswordReset = false
    /// The provider whose browser or network sign-in is running.
    var providerInFlight: String?
    /// Why the last network sign-in ("Continue as …") failed, shown under its
    /// button rather than in the password form.
    var networkSignInError: FormError?

    /// Read ahead beside the sign-in options, which never wait for it. Nil
    /// after a failed read, so that a sign-in tries again.
    @ObservationIgnored private var secondFactorSupport: SecondFactorSupport?
    /// Speaks to a VoiceOver user; tests listen in.
    @ObservationIgnored var announce: (String) -> Void = { message in
        var announcement = AttributedString(message)
        // The form comes back at the same time and moves the focus.
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }
    /// The code step after the password, while it is on screen.
    private(set) var secondFactor: SecondFactorStep?
    /// The session is open and a recovery code was used for it: the screen
    /// says so once, then `acknowledgeRecoveryCode` goes on.
    private(set) var showsRecoveryCodeUsed = false
    /// The password form as the running sign-in sees it.
    @ObservationIgnored private var attempt: SecondFactorOwner?
    @ObservationIgnored private var recoveryCodeRead: CheckedContinuation<Void, Never>?

    private let auth: AuthService

    init(auth: AuthService = .shared) {
        self.auth = auth
    }

    var signInOptions: SignInOptions? { discovery.options }

    /// Whether the username and password form is offered: not while
    /// discovery is loading (an OIDC-only server must not flash it), and
    /// always when discovery failed, with a retry beside it.
    var showsPasswordForm: Bool {
        switch discovery {
        case .loading: return false
        case .failed: return true
        case .loaded(let options): return options.showsPasswordForm
        }
    }

    var browserProviders: [APIv2AuthProvider] { signInOptions?.browserProviders ?? [] }

    /// Network providers ("Continue as …"); discovery lists one only when this
    /// device reached the server through that provider's network.
    var networkProviders: [APIv2AuthProvider] { signInOptions?.networkProviders ?? [] }

    /// Whether the screen offers a phone route (device sign-in) beside the
    /// password form. The TV turns it off on a server without device
    /// sign-in, where pointing at the phone would lead nowhere.
    var offersPhoneRoute = true

    /// The TV password form's hint for single sign-on accounts, also added
    /// to its wrong-password message. Nil elsewhere, on servers without an
    /// OAuth provider, and where the screen offers no phone route.
    var phoneHint: String? {
        #if os(tvOS)
        return offersPhoneRoute ? TVSignInPresentation.phoneHint(signInOptions) : nil
        #else
        return nil
        #endif
    }

    /// The hint as its own line under the form: hidden while the error shown
    /// already says it (a wrong password), so it never appears twice.
    var phoneHintLine: String? {
        guard let hint = phoneHint, error?.message.contains(hint) != true else { return nil }
        return hint
    }

    /// Password sign-in is off and no provider can run in this app.
    var offersNoSignIn: Bool { signInOptions?.offersNoSignIn == true }

    /// Whether "Use a different account" is offered under the providers.
    var offersAccountChoice: Bool { signInOptions?.supportsSelectAccount == true && !browserProviders.isEmpty }

    var isBusy: Bool { isLoading || providerInFlight != nil }

    /// Reads provider discovery for the active server. `showsLoading: false`
    /// refreshes behind the current screen (returning to the app) and keeps
    /// loaded options when that read fails.
    func loadSignInOptions(showsLoading: Bool = true) async {
        discoveryReads += 1
        let read = discoveryReads
        if showsLoading { discovery = .loading }
        async let resetAvailable = readPasswordReset()
        Task { await readSecondFactorSupport() }
        let options = await auth.signInOptions()
        let offersReset = await resetAvailable
        // A slower, older read never replaces a newer one.
        guard !Task.isCancelled, read == discoveryReads else { return }
        if let options {
            discovery = .loaded(options)
        } else if showsLoading || discovery.options == nil {
            discovery = .failed
        }
        // A failed read keeps what a background refresh already knew.
        if let offersReset {
            offersPasswordReset = offersReset
        } else if showsLoading {
            offersPasswordReset = false
        }
    }

    private func readSecondFactorSupport() async {
        guard let support = await auth.secondFactorSupport() else { return }
        secondFactorSupport = support
        if await support.signIn.value == nil, secondFactorSupport?.signIn == support.signIn { secondFactorSupport = nil }
    }

    /// The TV has no "Forgot password?", so it skips the capability read.
    private func readPasswordReset() async -> Bool? {
        #if os(tvOS)
        return false
        #else
        return await auth.passwordResetAvailable()
        #endif
    }

    /// Authenticate with username or email and password. Returns whether the
    /// sign-in succeeded (and routed on). For an account with two-step
    /// sign-in it returns once the code step (`secondFactor`) ended.
    ///
    /// `phone` is the TV's device sign-in, which the caller suspended. It goes
    /// on while the code step waits for the person, and an approval there ends
    /// the step. The caller finishes it, as for any password sign-in.
    @discardableResult
    func login(router: AppRouter, phone: QRLoginViewModel? = nil) async -> Bool {
        let identifier = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            error = FormError(AppLanguage.string(.signInForgotErrorLoginRequired), field: .username)
            return false
        }
        guard !password.isEmpty else {
            error = FormError(AppLanguage.string(.signInErrorPasswordMissing))
            return false
        }

        isLoading = true
        error = nil
        networkSignInError = nil
        defer { isLoading = false }
        let route = router.authState
        let form = SecondFactorOwner.replacing(&attempt)
        var askedForCode = false

        do {
            do {
                try await auth.login(username: identifier, password: password, support: secondFactorSupport, form: form)
            } catch let pending as PendingSecondFactor {
                guard !form.isGone else { throw SecondFactorError.superseded }
                askedForCode = true
                guard try await passSecondFactor(pending, form: form, phone: phone) else { return false }
                // The app went somewhere else while the recovery code note was up.
                guard router.authState == route else { return true }
            }
            StartupContentPrefetcher.prefetchProfiles()
            router.skipsSingleProfilePicker = true
            router.showProfileSelection()
            return true
        } catch SecondFactorError.superseded {
            password = ""
            return false
        } catch let loginError {
            let message = Self.message(for: loginError, browserProviders: browserProviders,
                phoneHint: phoneHint, offersPhoneRoute: offersPhoneRoute)
            self.error = FormError(message)
            // The code step just closed, and with it the reason for the form.
            if askedForCode { announce(message) }
            return false
        }
    }

    /// Shows the code step and waits for its end. False when the person left
    /// it or `phone` signed in; throws when the server ended it. The password
    /// goes either way.
    private func passSecondFactor(_ pending: PendingSecondFactor, form: SecondFactorOwner,
                                  phone: QRLoginViewModel?) async throws -> Bool {
        let step = SecondFactorStep(methods: pending.methods) { [auth] answer, mayFinish in
            // Only one of the two may sign in: an approval that won closed the step.
            guard await phone?.suspendForPasswordSignIn() != false else { throw SecondFactorError.superseded }
            try Task.checkCancellation()
            do {
                try await auth.completeSecondFactor(pending, answer: answer, mayInstall: mayFinish)
            } catch {
                // After the person left, the hold may belong to the next sign-in.
                if !Task.isCancelled { phone?.finishPasswordSignIn(succeeded: false) }
                throw error
            }
        }
        secondFactor = step
        phone?.onApproved = { [weak step] in step?.leave() }
        phone?.finishPasswordSignIn(succeeded: false)
        let end = await step.result()
        phone?.onApproved = nil
        secondFactor = nil
        password = ""
        switch end {
        case .left, .notShown: return false
        case .failed(let error): throw error
        case .passed(.totp): return true
        case .passed(.recoveryCode):
            // The person can leave while the session is saved; then nobody
            // is there to read the note.
            guard !form.isGone else { return true }
            showsRecoveryCodeUsed = true
            await withCheckedContinuation { recoveryCodeRead = $0 }
            return true
        }
    }

    func acknowledgeRecoveryCode() {
        recoveryCodeRead?.resume()
        recoveryCodeRead = nil
    }

    /// The password form went away: the sign-in asks for no code, does not send
    /// the password again and waits for nobody.
    func leavePasswordSignIn() {
        attempt?.end()
        secondFactor?.leave()
        showsRecoveryCodeUsed = false
        acknowledgeRecoveryCode()
    }

    /// The TV's sign-in screen went away for good, however that happened:
    /// nothing typed on it stays behind.
    func leaveSignInScreen() {
        leavePasswordSignIn()
        password = ""
    }

    /// Signs this device's owner in through a network provider ("Continue
    /// as …"), then routes on like a password sign-in, unless the app left
    /// the sign-in screen meanwhile ("Change server"). Returns whether it
    /// succeeded. A refusal shows under the button (`networkSignInError`).
    @discardableResult
    func signInWithNetworkIdentity(_ provider: APIv2AuthProvider, router: AppRouter) async -> Bool {
        guard !isBusy else { return false }
        let route = router.authState
        providerInFlight = provider.id
        error = nil
        networkSignInError = nil
        defer { providerInFlight = nil }
        do {
            try await auth.signInWithNetworkIdentity(provider)
            guard router.authState == route else { return true }
            StartupContentPrefetcher.prefetchProfiles()
            router.skipsSingleProfilePicker = true
            router.showProfileSelection()
            return true
        } catch {
            networkSignInError = NetworkSignIn.signInMessage(for: error, provider: provider).map(FormError.init)
            return false
        }
    }

    #if !os(tvOS)
    /// Signs in through `provider` in the system browser, then routes on like
    /// a password sign-in. Closing the sheet is not an error. `choosingAccount`
    /// is "Use a different account"; the first browser sign-in after an
    /// explicit sign-out asks for an account choice too.
    func signIn(with provider: APIv2AuthProvider, router: AppRouter, choosingAccount: Bool = false) async {
        guard !isBusy else { return }
        let serverId = ServerRegistry.shared.activeServerId ?? ""
        let prompt = SelectAccountPrompt.shared
        let selectAccount = Self.asksToSelectAccount(options: signInOptions, choosingAccount: choosingAccount,
            afterSignOut: prompt.isRequested(serverId: serverId))
        providerInFlight = provider.id
        error = nil
        networkSignInError = nil
        defer { providerInFlight = nil }
        do {
            try await ExternalSignInService.live.signIn(with: provider, selectAccount: selectAccount)
            prompt.clear(serverId: serverId)
            StartupContentPrefetcher.prefetchProfiles()
            router.skipsSingleProfilePicker = true
            router.showProfileSelection()
        } catch {
            self.error = Self.browserSignInMessage(for: error).map(FormError.init)
        }
    }

    /// Starts the browser sign-in by itself when "Not you? Switch account"
    /// sent the person here and the server leaves no choice of provider.
    ///
    /// SwiftUI can build a login screen and drop it while the app routes
    /// here after the sign-out; that screen's task is already cancelled, so
    /// it leaves the request to the screen that stays, and hands it back if
    /// it goes away before the sign-in finished.
    func startRequestedSignIn(router: AppRouter) async {
        guard !Task.isCancelled, signInOptions != nil, let serverId = ServerRegistry.shared.activeServerId,
              SelectAccountPrompt.shared.consumeAutoStart(serverId: serverId),
              let provider = signInOptions?.soleProvider else { return }
        await signIn(with: provider, router: router)
        if Task.isCancelled {
            SelectAccountPrompt.shared.restoreAutoStart(serverId: serverId)
        }
    }
    #endif

    /// Whether a browser sign-in sends `prompt=select_account`: asked for
    /// ("Use a different account") or owed after an explicit sign-out, and
    /// only to a server that advertises it.
    nonisolated static func asksToSelectAccount(options: SignInOptions?, choosingAccount: Bool,
                                                afterSignOut: Bool) -> Bool {
        options?.supportsSelectAccount == true && (choosingAccount || afterSignOut)
    }

    /// Copy for a failed browser sign-in; nil when the person canceled it.
    nonisolated static func browserSignInMessage(for error: Error) -> String? {
        if let external = error as? ExternalSignInError {
            return external == .canceled ? nil : external.message
        }
        if error is CancellationError { return nil }
        return message(for: error)
    }

    /// The sign-in failure as the login form shows it. Silo's v2 login
    /// rejects with problem documents, so only a problem's status says what
    /// went wrong; a bare 401 or 403 comes from something in front of the
    /// server (an authenticating proxy or WAF) and must not blame the
    /// credentials. A bare 429 still reads as rate limiting, since limiters
    /// may answer without a problem body. An update requirement (v1-only
    /// server, or 410 `client_upgrade_required`) keeps its own copy.
    /// External sign-in refusals (password sign-in turned off, a directory
    /// that refuses the account) are named by the problem's identifier;
    /// `browserProviders` are the providers the screen offers instead.
    /// `phoneHint` (the TV's) follows a wrong password: the account may
    /// sign in with a provider and have no password at all.
    /// `offersPhoneRoute` is false where the screen offers no phone route
    /// (see `LoginViewModel.offersPhoneRoute`); no message points there.
    /// Anything else falls back to the error's description.
    nonisolated static func message(for error: Error, browserProviders: [APIv2AuthProvider] = [],
                                    phoneHint: String? = nil, offersPhoneRoute: Bool = true) -> String {
        if let requirement = UpdateRequirement(error) { return requirement.message }
        if let text = SecondFactorError.message(for: error) { return text }
        let status: Int
        switch error {
        case APIv2Error.problem(let problem):
            if let text = externalSignInText(problem.identifier, browserProviders: browserProviders,
                                              offersPhoneRoute: offersPhoneRoute) { return text }
            status = problem.status
        case APIv2Error.httpStatus(429): return rateLimitedMessage
        default: return error.localizedDescription
        }
        switch status {
        case 401:
            return phoneHint.map { AppLanguage.string(.signInErrorInvalidWithHint($0)) }
                ?? AppLanguage.string(.tvSignInErrorInvalidCredentials)
        case 403:
            return AppLanguage.string(.signInErrorCantSignIn)
        case 400, 422:
            return AppLanguage.string(.signInErrorCheckCredentials)
        case 429:
            return rateLimitedMessage
        default:
            return error.localizedDescription
        }
    }

    nonisolated private static func externalSignInText(_ identifier: String, browserProviders: [APIv2AuthProvider],
                                                       offersPhoneRoute: Bool) -> String? {
        switch identifier {
        case "local_login_disabled":
            return localLoginDisabledText(browserProviders: browserProviders, offersPhoneRoute: offersPhoneRoute)
        case "password_expired", "not_permitted", "email_in_use", "identity_linked_elsewhere", "provider_unavailable",
             "account_required":
            return ExternalSignInError.reasonText(identifier)
        default:
            return nil
        }
    }

    /// The server-wide switch refused a correct password. The TV cannot run
    /// a provider sign-in, so it points at the phone when the screen offers
    /// that route; elsewhere the screen's own provider is named when it
    /// offers exactly one.
    nonisolated static func localLoginDisabledText(browserProviders: [APIv2AuthProvider],
                                                   offersPhoneRoute: Bool = true) -> String {
        #if os(tvOS)
        return AppLanguage.string(offersPhoneRoute ? LocalizedStringResource.tvSignInErrorLocalLoginDisabled : .signInErrorPasswordOff)
        #else
        switch browserProviders.count {
        case 0: return AppLanguage.string(.signInErrorPasswordOff)
        case 1:
            return AppLanguage.string(.signInErrorPasswordOffUseProvider(SignInOptions.providerName(for: browserProviders[0])))
        default: return AppLanguage.string(.signInErrorPasswordOffUseProviderAbove)
        }
        #endif
    }

    nonisolated static var rateLimitedMessage: String { AppLanguage.string(.signInErrorTooManyAttempts) }
}
