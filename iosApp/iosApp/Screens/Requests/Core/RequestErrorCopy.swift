import Foundation

/// Server reason/error token → user-facing copy. Covers the soft
/// `RequestState.reason` on a non-requestable card and the v2 problem thrown
/// by create/cancel. Unknown tokens humanize (`some_new_reason` → "Some New
/// Reason") so a newly-added server reason never regresses to a blank chip.
enum RequestErrorCopy {
    /// Local reason for a create whose outcome is not known yet; the detail
    /// page shows it on the held primary action.
    static let unconfirmedToken = "request_unconfirmed"
    // Resolved on each read so they follow the app language. Callers compare
    // a shown message with these to tell which one it is.
    static var unconfirmedSubmitMessage: String { AppLanguage.string(.requestsNoticeUnconfirmedCreate) }
    static var unconfirmedCancelMessage: String { AppLanguage.string(.requestsNoticeUnconfirmedCancel) }
    static var removedNotice: String { AppLanguage.string(.requestsNoticeRemoved) }
    static var unconfirmedRemoveMessage: String { AppLanguage.string(.requestsNoticeUnconfirmedRemove) }
    static var removeConflictMessage: String { AppLanguage.string(.requestsNoticeRemoveConflict) }

    static func message(forToken token: String?) -> String? {
        guard let token, !token.isEmpty else { return nil }
        return copy(forToken: token)
    }

    private static func copy(forToken token: String) -> String {
        switch token {
        case "already_requested": return AppLanguage.string(.requestsReasonAlreadyRequested)
        case "already_available": return AppLanguage.string(.requestsReasonAlreadyAvailable)
        case "quota_exceeded", "limit_reached": return AppLanguage.string(.requestsReasonQuotaExceeded)
        case "requests_disabled": return AppLanguage.string(.requestsReasonRequestsDisabled)
        case "requesting_blocked", "blocked": return AppLanguage.string(.requestsReasonBlocked)
        case "validation_failed": return AppLanguage.string(.requestsReasonValidationFailed)
        case "invalid_state": return AppLanguage.string(.requestsReasonInvalidState)
        case "not_found": return AppLanguage.string(.requestsReasonNotFound)
        case unconfirmedToken: return AppLanguage.string(.requestsReasonRequestUnconfirmed)
        default: return humanize(token)
        }
    }

    /// Copy for a failed create/cancel. v2 folds "already requested",
    /// "already available", and "invalid state" into one `conflict` problem,
    /// and the quota message carries the counts, so the problem's `detail`
    /// (safe to show, per the contract) is the most specific copy there is.
    static func message(for error: Error) -> String {
        if case APIv2Error.problem(let problem) = error, !UpdateRequirement.isClientUpgradeRequired(problem) {
            switch problem.identifier {
            case "validation_failed":
                return copy(forToken: "validation_failed")
            case "capability_disabled", "capability_not_configured", "capability_unsupported":
                return copy(forToken: "requests_disabled")
            default:
                if !problem.detail.isEmpty { return problem.localized(problem.detail) }
            }
        }
        return ErrorState(error).message
    }

    private static func humanize(_ token: String) -> String {
        // An admin's `last_error` is a sentence, which can name a server.
        if token.contains(where: \.isWhitespace) { return token.prefix(1).uppercased() + token.dropFirst() }
        return token
            .split(whereSeparator: { $0 == "_" || $0 == "-" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
