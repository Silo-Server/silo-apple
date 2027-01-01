#if os(tvOS)
import SwiftUI

struct TVDiagnosticsConsentScreen: View {
    @Bindable var model: DiagnosticsViewModel
    let suggestion: DiagnosticsConsentChoice?

    private var initialFocus: Action {
        switch suggestion {
        case .ask: .ask
        case .always where model.allowsAlwaysSend: .always
        case .never: .never
        default: .cancel
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var proposedMode: DiagnosticsConsentChoice?
    @FocusState private var focusedAction: Action?

    var body: some View {
        ZStack {
            SettingsBackdrop()

            VStack(alignment: .leading, spacing: 24) {
                Text(.diagnosticsRowCrashReports)
                    .font(.system(size: 48, weight: .bold))
                Text(.diagnosticsConsentChooseDescription)
                    .font(.system(size: 24))
                    .foregroundStyle(Color.siloSecondaryText)

                Button(.commonCancel, action: dismiss.callAsFunction)
                    .buttonStyle(TVSettingsPaneRowStyle())
                    .focused($focusedAction, equals: .cancel)

                Button(.diagnosticsCrashReportsAsk) { select(.ask) }
                    .buttonStyle(TVSettingsPaneRowStyle())
                    .focused($focusedAction, equals: .ask)

                if model.allowsAlwaysSend {
                    Button(.diagnosticsCrashReportsAlways) { proposedMode = .always }
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .focused($focusedAction, equals: .always)
                }

                Button(.diagnosticsCrashReportsNever) { proposedMode = .never }
                    .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
                    .focused($focusedAction, equals: .never)
            }
            .frame(maxWidth: 950, alignment: .leading)
        }
        .tvFocusCover(isPresented: proposedMode != nil) {
            if proposedMode == .always {
                TVSettingsConfirmationOverlay(
                    title: .diagnosticsAlwaysSendConfirmTitle,
                    message: .diagnosticsAlwaysSendSettingsMessageTv,
                    confirmTitle: .diagnosticsAlwaysSendConfirm,
                    cancel: cancelConfirmation,
                    confirm: { confirm(.always) }
                )
            } else if proposedMode == .never {
                TVSettingsConfirmationOverlay(
                    title: .diagnosticsTurnOffTitle,
                    message: model.selectedDestination == .hosted
                        ? LocalizedStringResource.diagnosticsTurnOffHostedMessageTv
                        : .diagnosticsTurnOffSelfHostedMessageTv,
                    confirmTitle: .diagnosticsTurnOffConfirm,
                    cancel: cancelConfirmation,
                    confirm: { confirm(.never) }
                )
            }
        }
        .focusSection()
        .defaultFocus($focusedAction, initialFocus, priority: .userInitiated)
        .onAppear { focusedAction = initialFocus }
        .onExitCommand(perform: dismiss.callAsFunction)
    }

    private func select(_ mode: DiagnosticsConsentChoice) {
        Task {
            await model.setConsentMode(mode)
            dismiss()
        }
    }

    private func confirm(_ mode: DiagnosticsConsentChoice) {
        proposedMode = nil
        select(mode)
    }

    private func cancelConfirmation() {
        proposedMode = nil
    }

    private enum Action: Hashable {
        case cancel
        case ask
        case always
        case never
    }
}
#endif
