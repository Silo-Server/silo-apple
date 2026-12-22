import Foundation

/// The four steps every request walks through, drawn as the stage track on
/// cards, My Requests rows, the detail page, and the tvOS marquee.
enum RequestStep: Int, CaseIterable {
    case requested
    case approval
    case download
    case library

    var title: String {
        switch self {
        case .requested: AppLanguage.string(.requestsStageRequested)
        case .approval: AppLanguage.string(.requestsStageApproved)
        case .download: AppLanguage.string(.requestsStageDownloading)
        case .library: AppLanguage.string(.requestsStageLibrary)
        }
    }
}

/// Where a request sits on the stage track, plus the finer labels the
/// five-state `RequestDisplayState` can't express ("Queued" vs
/// "Downloading" vs "Adding to library"). Derived from the same display
/// state, so the track, the dot color, and My Requests bucketing always
/// agree.
///
/// `Foundation`-only like `RequestDisplayState`; views map `tint` to a color.
struct RequestProgress: Equatable {
    let display: RequestDisplayState
    /// Steps fully behind the request (0...4). Drawn solid.
    let completedSteps: Int
    /// The step the request is on, drawn in `tint`. Nil once every step is
    /// done, and for requests that left the track (cancelled, blocked).
    let currentStep: RequestStep?
    /// One or two words for card captions and chips.
    let shortLabel: String
    /// A plain-language sentence start for list rows and the tvOS marquee.
    let longLabel: String

    var tint: RequestStatusTint { display.tint }

    // MARK: - Derivation

    /// From a full request record: My Requests, the hub strip, admin rows.
    init(record: MediaRequest) {
        self.init(
            display: RequestDisplayState(record: record),
            state: record.state,
            status: record.status,
            closed: record.wasClosed
        )
    }

    /// From a search/discover/detail card's compact annotation. Nil when the
    /// card has no state to show (requestable, never requested).
    init?(availability: RequestAvailability, request: RequestState) {
        guard let display = RequestDisplayState(availability: availability, request: request) else {
            return nil
        }
        self.init(display: display, state: request.state, status: request.status)
    }

    /// The display state decides the bucket and color; `state` and `status`
    /// only refine where on the track an in-flight request sits.
    init(display: RequestDisplayState, state: RequestUserState?, status: RequestStatus?, closed: Bool = false) {
        self.display = display
        switch display {
        case .pending:
            completedSteps = 1
            currentStep = .approval
            shortLabel = AppLanguage.string(.requestsShortPending)
            longLabel = AppLanguage.string(.requestsLongPending)
        case .onTheWay:
            let phase = Self.inFlightPhase(state: state, status: status)
            completedSteps = phase.step.rawValue
            currentStep = phase.step
            shortLabel = phase.short
            longLabel = phase.long
        case .inLibrary:
            completedSteps = RequestStep.allCases.count
            currentStep = nil
            shortLabel = AppLanguage.string(.requestsShortInLibrary)
            longLabel = AppLanguage.string(.requestsLongInLibrary)
        case .needsAttention(.declined, _):
            completedSteps = 1
            currentStep = .approval
            shortLabel = AppLanguage.string(.requestsShortDeclined)
            longLabel = AppLanguage.string(.requestsLongDeclined)
        case .needsAttention(.failed, _):
            completedSteps = 2
            currentStep = .download
            shortLabel = AppLanguage.string(.requestsShortFailed)
            longLabel = AppLanguage.string(.requestsLongFailed)
        case .unavailable:
            completedSteps = 0
            currentStep = nil
            shortLabel = closed ? RequestTarget.closedLabel : display.label
            longLabel = closed ? RequestTarget.closedLabel : display.detailTitle
        }
    }

    /// Where an approved-but-unfinished request is. `partially_available`
    /// and a finished download the library hasn't picked up yet are both on
    /// the last step; everything else is queued or downloading.
    private static func inFlightPhase(
        state: RequestUserState?,
        status: RequestStatus?
    ) -> (step: RequestStep, short: String, long: String) {
        if state == .partiallyAvailable {
            return (.library, AppLanguage.string(.requestsShortPartly), AppLanguage.string(.requestsLongPartly))
        }
        switch status {
        case .downloading:
            return (.download, AppLanguage.string(.requestsShortDownloading), AppLanguage.string(.requestsLongDownloading))
        case .completed:
            return (.library, AppLanguage.string(.requestsShortAdding), AppLanguage.string(.requestsLongAdding))
        case .approved, .queued:
            return (.download, AppLanguage.string(.requestsShortQueued), AppLanguage.string(.requestsLongQueued))
        case .pending, .failed, .unknown, nil:
            return (.download, AppLanguage.string(.requestsShortOnTheWay), AppLanguage.string(.requestsLongOnTheWay))
        }
    }
}

/// How a request's version reads. A provider's own result has no version of
/// ours, so its display names stand in for one.
enum RequestVersionLabel {
    static func text(_ version: String?, includes: [String]? = nil, results: [String]? = nil) -> String {
        if let results, !results.isEmpty { return results.joined(separator: " + ") }
        let label: String
        switch version {
        case "standard": label = AppLanguage.string(.requestsPlanStandard)
        case "uhd": label = AppLanguage.string(.requestsPlanUhd)
        case "both": label = AppLanguage.string(.requestsPlanBoth)
        default: label = AppLanguage.string(.requestsPlanAutomatic)
        }
        return ([label] + (includes ?? []).map { text($0) }).joined(separator: " + ")
    }
}

enum RequestSeasonSummary {
    static func text(for seasons: [Int]?, locale: Locale) -> String? {
        guard let seasons, !seasons.isEmpty else { return nil }
        let numbers = seasons.map { LocaleFormat.integer($0, locale: locale) }
        if numbers.count == 1 {
            return AppLanguage.string(.downloadsMonitorSeasonsSingle(numbers[0]), locale: locale)
        }
        let list = numbers.formatted(.list(type: .and).locale(locale))
        return AppLanguage.string(.downloadsMonitorSeasonsList(list), locale: locale)
    }
}

// MARK: - Per-quality targets

extension RequestTarget {
    static var closedLabel: String {
        AppLanguage.string(.requestsTargetClosed)
    }

    var summary: String { summary(results: nil) }

    func summary(results: [String]?) -> String {
        let name = [variant, quality].compactMap { $0 }.first { !$0.isEmpty }
            ?? RequestVersionLabel.text(nil, results: results)
        if closed == true {
            return name + " · " + Self.closedLabel
        }
        switch status {
        case .completed: return AppLanguage.string(.requestsTargetDone(name))
        case .downloading: return AppLanguage.string(.requestsTargetDownloading(name))
        case .queued, .approved: return AppLanguage.string(.requestsTargetQueued(name))
        case .pending: return AppLanguage.string(.requestsTargetPending(name))
        case .failed: return AppLanguage.string(.requestsTargetFailed(name))
        case .unknown: return name
        }
    }
}

enum RequestTargetSummary {
    /// "1080p downloading · 4K queued" for a request fanned out to more than
    /// one quality. Nil for single-target requests, whose one state is
    /// already the request's own.
    static func text(for targets: [RequestTarget]?) -> String? {
        guard let targets, targets.count > 1 else { return nil }
        let parts = targets.filter {
            $0.status != .unknown && ($0.quality?.isEmpty == false || $0.variant?.isEmpty == false || $0.closed == true)
        }.map(\.summary)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The requested qualities, for rows that aren't in flight: "1080p · 4K".
    static func qualities(for targets: [RequestTarget]?) -> String? {
        let qualities = (targets ?? []).compactMap(\.quality).filter { !$0.isEmpty }
        return qualities.isEmpty ? nil : qualities.joined(separator: " · ")
    }
}
