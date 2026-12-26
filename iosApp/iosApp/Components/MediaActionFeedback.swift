import SwiftUI

/// One mutation at a time per card. Keep this on the card, outside the
/// transient context menu, so completion and failures survive menu dismissal.
@Observable
@MainActor
final class MediaActionFeedback {
    private(set) var isUpdating = false
    var notice: PersonalStateNotice?
    /// Bumped when a change lands, so the card can confirm it with a haptic
    /// after the context menu has already closed.
    private(set) var appliedCount = 0

    func perform(
        reportsFailure: Bool = true,
        _ operation: @escaping @MainActor () async -> PersonalStateOutcome
    ) {
        guard !isUpdating else { return }
        isUpdating = true
        Task {
            let outcome = await operation()
            isUpdating = false
            report(outcome, reportsFailure: reportsFailure)
        }
    }

    /// A caller that surfaces its own definite failures passes
    /// `reportsFailure: false`; a held change is always offered for discard.
    func report(_ outcome: PersonalStateOutcome, reportsFailure: Bool = true) {
        switch outcome {
        case .applied: appliedCount += 1
        case .skipped: break
        case .failed(let requirement): if reportsFailure { notice = .failed(requirement) }
        case .held(let change): notice = .held(change)
        }
    }
}

/// What a personal-state control tells the viewer after a change did not land.
enum PersonalStateNotice: Equatable {
    /// A definite failure. With a requirement, the server or this app must be
    /// updated first, so the notice asks for that instead of a retry.
    case failed(UpdateRequirement?)
    case held(PersonalStateHeldChange)

    init?(_ outcome: PersonalStateOutcome) {
        switch outcome {
        case .applied, .skipped: return nil
        case .failed(let requirement): self = .failed(requirement)
        case .held(let change): self = .held(change)
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .failed(nil): return .homeUpdateFailedTitle
        case .failed: return .personalStateUpdateRequiredTitle
        case .held: return .personalStateHeldTitle
        }
    }

    /// A held change may still have landed, so it warns instead of erroring.
    var haptic: SensoryFeedback {
        switch self {
        case .failed: return .error
        case .held: return .warning
        }
    }

    var message: LocalizedStringResource {
        switch self {
        case .failed(nil): return .personalStateFailedMessage
        case .failed(let requirement?): return .verbatim(requirement.message)
        case .held: return .personalStateHeldMessage
        }
    }
}

extension View {
    func mediaActionFeedback(_ feedback: MediaActionFeedback) -> some View {
        modifier(MediaActionFeedbackModifier(feedback: feedback))
    }

    /// Presents a failed or held personal-state change. A held change offers
    /// "Discard Held Change", which releases the hold and drops the item's
    /// cached state; nothing is ever re-sent from here.
    func personalStateNoticeAlert(_ notice: Binding<PersonalStateNotice?>) -> some View {
        modifier(PersonalStateNoticeAlert(notice: notice))
    }
}

private struct MediaActionFeedbackModifier: ViewModifier {
    @Bindable var feedback: MediaActionFeedback

    func body(content: Content) -> some View {
        content
            .personalStateNoticeAlert($feedback.notice)
            .sensoryFeedback(.success, trigger: feedback.appliedCount)
    }
}

private struct PersonalStateNoticeAlert: ViewModifier {
    @Binding var notice: PersonalStateNotice?

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(trigger: notice) { _, notice in notice?.haptic }
            .alert(
                Text(notice?.title ?? .verbatim("")),
                isPresented: Binding(
                    get: { notice != nil },
                    set: { if !$0 { notice = nil } }
                ),
                presenting: notice
            ) { presented in
                if case .held(let change) = presented {
                    Button(.settingsHeldChangeDiscard, role: .destructive) {
                        PersonalStateHolds.shared.discard(change)
                    }
                }
                Button(.homeUpdateFailedOk, role: .cancel) { }
            } message: { presented in
                Text(presented.message)
            }
    }
}
