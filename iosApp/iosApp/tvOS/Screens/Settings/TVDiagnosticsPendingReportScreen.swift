#if os(tvOS)
import SwiftUI

struct TVDiagnosticsPendingReportScreen: View {
    let report: PendingReport
    @Bindable var model: DiagnosticsViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var summary: DiagnosticsReportSummary?
    @State private var showDeleteConfirmation = false
    @FocusState private var focusedAction: Action?

    var body: some View {
        ZStack {
            SettingsBackdrop()

            VStack(alignment: .leading, spacing: 28) {
                Text(.diagnosticsReportDetailsTitle)
                    .font(.system(size: 48, weight: .bold))

                if let summary {
                    TVDiagnosticsSummaryLines(summary: summary, spacing: 14, titleSize: 32)
                        .font(.system(size: 23))
                        .foregroundStyle(Color.siloSecondaryText)
                } else {
                    ProgressView {
                        Text(.diagnosticsSummaryBuilding)
                    }
                }

                Spacer()

                HStack(spacing: 18) {
                    Button(.commonCancel, action: dismiss.callAsFunction)
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .focused($focusedAction, equals: .cancel)

                    Button(.diagnosticsCrashConfirm) {
                        guard !model.isWorking else { return }
                        Task {
                            await model.send(report)
                            dismiss()
                        }
                    }
                    .buttonStyle(TVSettingsPaneRowStyle())
                    .disabled(!model.canSend(report))
                    .disabledWhileBusy(model.isWorking)
                    .focused($focusedAction, equals: .send)

                    Button(.diagnosticsReportDelete) {
                        guard !model.isWorking else { return }
                        showDeleteConfirmation = true
                    }
                        .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
                        .disabledWhileBusy(model.isWorking)
                        .focused($focusedAction, equals: .delete)
                }
            }
            .padding(80)
        }
        .tvFocusCover(isPresented: showDeleteConfirmation) {
            TVSettingsConfirmationOverlay(
                title: .diagnosticsReportDeleteConfirmTitle,
                message: .diagnosticsReportDeleteConfirmMessage,
                confirmTitle: .diagnosticsEraseConfirm,
                cancel: { showDeleteConfirmation = false },
                confirm: deleteReport
            )
        }
        .focusSection()
        .defaultFocus($focusedAction, .cancel, priority: .userInitiated)
        .onAppear { focusedAction = .cancel }
        .onExitCommand(perform: dismiss.callAsFunction)
        .task { summary = await model.summary(for: report) }
    }

    private func deleteReport() {
        showDeleteConfirmation = false
        Task {
            await model.delete(report)
            dismiss()
        }
    }

    private enum Action: Hashable {
        case cancel
        case send
        case delete
    }
}
#endif
