import Foundation

/// One code step: after the password of an account with two-step sign-in, or
/// before an action that needs a recent second step. Owns the entry rules and
/// what each answer means; the views lay it out.
///
/// The step ends once. What was typed is dropped then, and an answer that
/// arrives after the person left changes nothing.
@MainActor
@Observable
final class SecondFactorStep {
    enum End {
        case passed(SecondFactorMethod)
        case left
        /// The server ended it: the challenge is gone or the account was refused.
        case failed(Error)
        /// The screen could not show it.
        case notShown
    }

    /// Sends an answer. The closure it gets is asked once the server accepted
    /// the code: false when the person left, else the step can't be left any more.
    typealias Check = @MainActor (SecondFactorAnswer, _ mayFinish: @MainActor () -> Bool) async throws -> Void

    /// The account and server an action's code is for, shown as they are.
    let subject: String?
    let methods: [SecondFactorMethod]
    private(set) var method: SecondFactorMethod
    private(set) var code = ""
    private(set) var isChecking = false
    private(set) var error: FormError?

    /// Where the action was started, which is where the step appears.
    @ObservationIgnored weak var place: SecondFactorPlace?
    @ObservationIgnored private let check: Check
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isFinishing = false
    @ObservationIgnored private var end: End?
    @ObservationIgnored private var waiter: CheckedContinuation<End, Never>?

    /// `methods` must not be empty.
    init(subject: String? = nil, methods: [SecondFactorMethod], now: @escaping () -> Date = Date.init,
         check: @escaping Check) {
        self.subject = subject
        self.methods = methods
        self.method = methods.contains(.totp) ? .totp : methods[0]
        self.now = now
        self.check = check
    }

    /// How the step ended. Cancelling the waiting task leaves the step.
    func result() async -> End {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let end { continuation.resume(returning: end) } else { waiter = continuation }
            }
        } onCancel: {
            Task { @MainActor in self.leave() }
        }
    }

    // MARK: - Entry

    /// Takes what the field holds. An authenticator code keeps its digits
    /// only, so a code pasted with a space works.
    func enter(_ text: String) {
        guard end == nil, !isChecking else { return }
        switch method {
        case .totp:
            code = String(text.compactMap(\.wholeNumberValue).filter { $0 < 10 }.map(String.init).joined()
                .prefix(Self.totpDigits))
        case .recoveryCode:
            code = text
        }
    }

    /// The other method this account can answer with.
    var alternative: SecondFactorMethod? { methods.first { $0 != method } }

    func switchMethod() {
        guard let alternative, end == nil, !isChecking else { return }
        method = alternative
        code = ""
        error = nil
    }

    // MARK: - Submit

    func submit() {
        guard end == nil, !isChecking else { return }
        let entered = code.trimmingCharacters(in: .whitespacesAndNewlines)
        switch method {
        case .totp where entered.count != Self.totpDigits:
            error = FormError(AppLanguage.string(.signInTwoStepTotpFormat))
            return
        case .recoveryCode where entered.isEmpty:
            error = FormError(AppLanguage.string(.signInTwoStepRecoveryEmpty))
            return
        default: break
        }
        let answer = SecondFactorAnswer(method: method, code: entered)
        error = nil
        isChecking = true
        task = Task {
            do {
                try await check(answer) { self.startFinishing() }
                finish(.passed(answer.method))
            } catch {
                refused(error, method: answer.method)
            }
        }
    }

    private func startFinishing() -> Bool {
        guard end == nil else { return false }
        isFinishing = true
        return true
    }

    private func refused(_ refusal: Error, method: SecondFactorMethod) {
        guard end == nil else { return }
        switch refusal {
        case SecondFactorError.wrongCode:
            code = ""
            show(AppLanguage.string(method == .totp ? .signInTwoStepTotpWrong : .signInTwoStepRecoveryWrong))
        case SecondFactorError.tooManyTries(let retryAfter):
            code = ""
            var message = Self.tooManyTriesMessage(retryAfter: retryAfter, now: now())
            if method == .totp, methods.contains(.recoveryCode) {
                message += " " + AppLanguage.string(.signInTwoStepRecoveryMayWork)
            }
            show(message)
        case SecondFactorError.unreachable:
            show(AppLanguage.string(.signInTwoStepUnreachable))
        default:
            finish(.failed(refusal))
        }
    }

    private func show(_ message: String) {
        isChecking = false
        error = FormError(message)
    }

    /// "Try again at 14:05", rounded up to the minute the clock shows.
    static func tooManyTriesMessage(retryAfter: TimeInterval?, now: Date) -> String {
        guard let retryAfter, retryAfter > 0, retryAfter <= 86_400 else {
            return AppLanguage.string(.signInTwoStepTooManyLater)
        }
        let minute = (now.addingTimeInterval(retryAfter).timeIntervalSinceReferenceDate / 60).rounded(.up) * 60
        let time = Date(timeIntervalSinceReferenceDate: minute)
            .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLanguage.formattingLocale))
        return AppLanguage.string(.signInTwoStepTooMany(time))
    }

    // MARK: - Ending

    var isOpen: Bool { end == nil }

    /// Back, Cancel, or the screen went away. Too late once the session is
    /// being saved.
    func leave() {
        guard !isFinishing else { return }
        finish(.left)
    }

    private func finish(_ end: End) {
        guard self.end == nil else { return }
        self.end = end
        if case .left = end { task?.cancel() }
        task = nil
        code = ""
        isChecking = false
        waiter?.resume(returning: end)
        waiter = nil
    }

    private static let totpDigits = 6
}

/// Who an action is for: the screen, or the launch, that started it. Once that
/// is gone, the action asks for no code, sends nothing more and closes a step
/// that is open.
@MainActor
final class SecondFactorOwner {
    private(set) var isGone = false
    fileprivate let place = SecondFactorPlace.inFront
    fileprivate var step: SecondFactorStep?

    func end() {
        isGone = true
        step?.leave()
    }

    /// Ends `current` and puts a new owner in its place.
    static func replacing(_ current: inout SecondFactorOwner?) -> SecondFactorOwner {
        current?.end()
        let next = SecondFactorOwner()
        current = next
        return next
    }
}

/// Runs an action the server may refuse until the second step was proved in
/// the last minutes: asks for the code, then repeats the action once.
struct SecondFactorGuard: Sendable {
    /// Shows the step and waits for its end.
    let show: @MainActor @Sendable (SecondFactorStep) async -> SecondFactorStep.End

    /// `subject` names the account and server in the step. `gone` returns once
    /// the action has nothing left to act on, which ends `owner`.
    ///
    /// Throws `SecondFactorError.canceled` when the person closed the step,
    /// `.notShown` when it could not appear and `.superseded` when `owner`
    /// ended; the action was then not sent again.
    @MainActor
    func run<T: Sendable>(for owner: SecondFactorOwner, subject: @autoclosure @MainActor () -> String,
                          until gone: (@MainActor () async -> Void)? = nil,
                          verify: @escaping @MainActor (SecondFactorAnswer) async throws -> Void,
                          _ action: @MainActor () async throws -> T) async throws -> T {
        guard !owner.isGone else { throw SecondFactorError.superseded }
        do {
            return try await action()
        } catch APIv2Error.problem(let problem) where problem.identifier == "recent_second_factor_required" {
            guard !owner.isGone else { throw SecondFactorError.superseded }
            let methods = SecondFactorMethod.known(in: problem.secondFactor?.methods)
            guard !methods.isEmpty else { throw SecondFactorError.noKnownMethod }
            let step = SecondFactorStep(subject: subject(), methods: methods) { answer, mayFinish in
                do {
                    try await verify(answer)
                } catch APIv2Error.problem(let problem) where problem.status == 409 {
                    // Two-step sign-in was turned off meanwhile, so the
                    // action needs no step.
                }
                guard mayFinish() else { throw CancellationError() }
            }
            step.place = owner.place
            owner.step = step
            defer { owner.step = nil }
            let watching = gone.map { gone in
                Task {
                    await gone()
                    if !Task.isCancelled { owner.end() }
                }
            }
            let end = await show(step)
            watching?.cancel()
            guard !owner.isGone else { throw SecondFactorError.superseded }
            try Task.checkCancellation()
            switch end {
            case .passed: break
            case .left: throw SecondFactorError.canceled
            case .notShown: throw SecondFactorError.notShown
            case .failed(let error): throw error
            }
            return try await action()
        }
    }
}

extension SecondFactorGuard {
    /// `run` for a request of a saved account.
    @MainActor
    func run<T: Sendable>(for owner: SecondFactorOwner, account: RefreshAccountIdentity, api: APIv2Client,
                          _ action: @MainActor () async throws -> T) async throws -> T {
        try await run(for: owner, subject: Self.subject(for: account), verify: {
            try await api.verifySecondFactor($0, expectedAccount: account)
        }, action)
    }

    static func subject(account: String?, server: String) -> String {
        [account ?? "", server].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The saved account and server `account` stands for.
    @MainActor
    static func subject(for account: RefreshAccountIdentity) -> String {
        let saved = account.localAccountId.flatMap {
            try? AccountStore.shared.account($0, onServer: account.serverId)
        }
        return subject(account: saved?.username,
            server: ServerRegistry.shared.entry(with: account.serverId)?.displayName
                ?? URL(string: account.serverURL)?.host() ?? account.serverURL)
    }
}

extension SecondFactorError {
    /// What to say when the step could not go on. `nil` for what the step
    /// itself shows or for a person who closed it.
    var message: String? {
        switch self {
        case .noKnownMethod: AppLanguage.string(.signInTwoStepNoMethod)
        case .challengeInvalid: AppLanguage.string(.signInTwoStepStartAgain)
        case .canceled: AppLanguage.string(.signInTwoStepFreshCanceled)
        case .notShown: AppLanguage.string(.errorRecentSecondFactorRequired)
        case .unreachable: AppLanguage.string(.notReadyUnreachable)
        case .wrongCode, .tooManyTries, .superseded: nil
        }
    }

    /// What to say when the code step stood in the way of an action; nil for
    /// any other error.
    static func message(for error: Error) -> String? {
        if let error = error as? SecondFactorError { return error.message }
        guard case APIv2Error.problem(let problem) = error else { return nil }
        switch problem.identifier {
        case "recent_second_factor_required": return AppLanguage.string(.errorRecentSecondFactorRequired)
        case "second_factor_unavailable": return AppLanguage.string(.errorSecondFactorUnavailable)
        default: return nil
        }
    }
}
