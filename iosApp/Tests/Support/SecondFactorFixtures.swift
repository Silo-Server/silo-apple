import Foundation
@testable import Silo

extension APIv2Error {
    /// What the server answers to an action that needs a recent code.
    static let recentSecondFactorRequired = APIv2Error.problem(APIv2Problem(
        type: "problems/recent_second_factor_required", title: "t", status: 403, detail: "", instance: nil, errors: nil,
        secondFactor: .init(challenge: nil, methods: ["totp"])))
}
