#if os(iOS)
import SwiftUI

struct DiagnosticsReportDetailView: View {
    let report: PendingReport
    let model: DiagnosticsViewModel

    @State private var summary: DiagnosticsReportSummary?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let summary {
                DiagnosticsReportSummarySections(summary: summary)
            } else {
                ProgressView {
                    Text(.diagnosticsSummaryBuilding)
                }
            }

            Section {
                Button(.diagnosticsCrashConfirm, systemImage: "paperplane.fill") {
                    Task {
                        await model.send(report)
                        dismiss()
                    }
                }
                .disabled(!model.featureState.isUploadAvailable || model.isWorking)

                Button(.diagnosticsReportDelete, systemImage: "trash", role: .destructive) {
                    Task {
                        await model.delete(report)
                        dismiss()
                    }
                }
                .disabled(model.isWorking)
            }
        }
        .siloGroupedListStyle()
        .navigationTitle(Text(.diagnosticsReportDetailsTitle))
        // Settings pushes this page itself; its send and erase buttons end
        // the list and must scroll clear of the open Duo's now-playing card.
        .reservesOpenDuoNowPlayingCardRoom()
        .task {
            summary = await model.summary(for: report)
        }
    }
}
#endif
