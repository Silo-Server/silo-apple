import Foundation

/// A second step this app can ask for. The server may name others, which are
/// ignored.
enum SecondFactorMethod: String, Sendable, Equatable {
    case totp
    case recoveryCode = "recovery_code"

    /// The methods in `names` this app knows, in the server's order.
    static func known(in names: [String]?) -> [SecondFactorMethod] {
        (names ?? []).compactMap(SecondFactorMethod.init(rawValue:))
    }
}

/// The part of `GET /api/v2/auth/second-factor/capability` a sign-in needs.
struct APIv2SecondFactorCapability: Decodable, Sendable {
    /// Whether `login` accepts `second_factor`.
    let signIn: Bool
}

/// The read of whether `login` on one server accepts `second_factor`, which
/// the sign-in screen starts and a sign-in joins.
struct SecondFactorSupport: Sendable {
    let serverURL: String
    /// Nil when the server could not be read.
    let signIn: Task<Bool?, Never>

    /// The answer, or nil when it takes longer than `seconds` from now.
    func signIn(within seconds: TimeInterval) async -> Bool? { await signIn.value(within: seconds) }
}

/// A capability read that was started ahead of its use.
extension Task where Success == Bool?, Failure == Never {
    /// The answer, or nil when it takes longer than `seconds` from now.
    func value(within seconds: TimeInterval) async -> Bool? {
        let (answers, answer) = AsyncStream.makeStream(of: Bool?.self)
        let reading = Task<Void, Never> { answer.yield(await value) }
        let waiting = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: .seconds(seconds))
            answer.yield(nil)
        }
        defer { reading.cancel(); waiting.cancel() }
        return await answers.first { _ in true } ?? nil
    }
}

/// A problem's `second_factor` member. The challenge is a secret, so nothing
/// that prints or mirrors a problem shows it.
struct APIv2SecondFactorChallenge: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let challenge: String?
    let methods: [String]?

    var description: String { "second_factor" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// A member of another shape reads as empty: it must not hide the problem.
extension APIv2SecondFactorChallenge: Decodable {
    private enum CodingKeys: String, CodingKey { case challenge, methods }

    init(from decoder: Decoder) {
        let members = try? decoder.container(keyedBy: CodingKeys.self)
        challenge = try? members?.decode(String.self, forKey: .challenge)
        methods = try? members?.decode([String].self, forKey: .methods)
    }
}

/// What a person entered for the second step. Never printed.
struct SecondFactorAnswer: Sendable, Equatable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let method: SecondFactorMethod
    let code: String

    var description: String { "second_factor_answer" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }

    func body(challenge: String? = nil) throws -> Data {
        var members = ["method": method.rawValue, "code": code]
        members["challenge"] = challenge
        return try JSONSerialization.data(withJSONObject: members)
    }
}

/// A password sign-in the server holds until the second step is answered.
/// `AuthService.login` throws it. It lives in memory only and is never printed.
struct PendingSecondFactor: Error, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let challenge: String
    let methods: [SecondFactorMethod]
    let expectedAccount: RefreshAccountIdentity

    var description: String { "second_factor_required" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// Why the second step did not go through.
enum SecondFactorError: Error, Equatable {
    /// The account only has methods this app does not know.
    case noKnownMethod
    case wrongCode
    /// The sign-in expired, was used, or had too many wrong codes.
    case challengeInvalid
    /// `retryAfter` seconds when the server said how long.
    case tooManyTries(retryAfter: TimeInterval?)
    /// No answer, or one that says nothing about the code.
    case unreachable
    /// The person closed the step without a code.
    case canceled
    /// What the step was for ended before the code was accepted.
    case superseded
    /// The step could not appear on the screen.
    case notShown

    /// The error a refused answer means, from the server's response.
    static func refusal(status: Int, data: Data, retryAfter: String?) -> Error {
        let problem = try? HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: data)
        switch status {
        case 429:
            return SecondFactorError.tooManyTries(retryAfter: retryAfter.flatMap(TimeInterval.init))
        case 422 where problem?.errors?.contains { $0.location == "body.code" } == true:
            return SecondFactorError.wrongCode
        case 401 where problem?.identifier == "challenge_invalid":
            return SecondFactorError.challengeInvalid
        case 500...:
            return SecondFactorError.unreachable
        default:
            return problem.map(APIv2Error.problem) ?? APIv2Error.httpStatus(status)
        }
    }
}
