import Foundation
@testable import Silo

extension APIv2AuthProvider {
    /// The server's own sign-in page, as discovery lists it.
    static let serverPage = APIv2AuthProvider(id: "silo-browser", displayName: "your browser", mode: "oauth",
        default: false, nativeStartPath: "/api/v2/auth/oauth/silo/native/start")
}

extension APIv2Error {
    /// What the server answers to an action that needs a recent code.
    static let recentSecondFactorRequired = recentSecondFactorRequired(["totp"])

    static func recentSecondFactorRequired(_ methods: [String]) -> APIv2Error {
        .problem(APIv2Problem(
            type: "problems/recent_second_factor_required", title: "t", status: 403, detail: "", instance: nil,
            errors: nil, secondFactor: .init(challenge: nil, methods: methods)))
    }
}
