#if os(tvOS)
import SwiftUI

/// The Support & About pane: diagnostics, then the app's version and links.
/// Empty Pending and Sent sections stay hidden.
struct TVSupportAboutSettingsPane: View {
    @Bindable var diagnosticsModel: DiagnosticsViewModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPrivacyPolicy: () -> Void
    let presentAcknowledgements: () -> Void
    let presentSourceCode: () -> Void

    private enum DiagnosticsPicker: Hashable, Identifiable {
        case destination(DiagnosticsDestinationChoice?)
        case consent(DiagnosticsConsentChoice?)

        var id: Self { self }
    }

    @State private var picker: DiagnosticsPicker?
    @State private var selectedReport: PendingReport?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if diagnosticsModel.shouldShowSettings {
                diagnosticsSections
            }

            aboutSection
        }
        .fullScreenCover(item: $picker) { choice in
            switch choice {
            case .destination(let suggestion):
                TVDiagnosticsDestinationScreen(model: diagnosticsModel, suggestion: suggestion)
            case .consent(let suggestion):
                TVDiagnosticsConsentScreen(model: diagnosticsModel, suggestion: suggestion)
            }
        }
        .fullScreenCover(item: $selectedReport) { report in
            TVDiagnosticsPendingReportScreen(report: report, model: diagnosticsModel)
        }
    }

    // MARK: - Diagnostics

    @ViewBuilder
    private var diagnosticsSections: some View {
        TVSettingsSectionHeader(.settingsDiagnostics)

        if let bannerMessage = nonAvailableStatusBanner {
            TVSettingsWarningFooter(.verbatim(bannerMessage))
        }

        if diagnosticsModel.canManageDiagnostics {
            // Moving horizontally can suggest a destination, never authorize it.
            TVSettingsChoiceRow(
                request: TVSettingsPickerRequest(
                    title: .diagnosticsRowSendReportsTo,
                    options: DiagnosticsDestinationChoice.allCases.map { .init(id: $0.rawValue, label: $0.title) },
                    selection: Binding(
                        get: { diagnosticsModel.selectedDestination.rawValue },
                        set: { picker = .destination(DiagnosticsDestinationChoice(rawValue: $0)) }
                    )
                ),
                presentPicker: { _ in picker = .destination(nil) }
            )
            .focused(detailFocus, equals: .supportDiagnosticsDestination)

            TVSettingsToggleRow(
                title: .diagnosticsRowDebugLogging,
                isOn: diagnosticsModel.debugLoggingEnabled
            ) {
                Task { await diagnosticsModel.setDebugLogging(!diagnosticsModel.debugLoggingEnabled) }
            }
            .focused(detailFocus, equals: .supportDiagnosticsDebugLogging)

            TVSettingsChoiceRow(
                request: TVSettingsPickerRequest(
                    title: .diagnosticsRowCrashReports,
                    options: DiagnosticsConsentChoice.allCases
                        .filter { $0 != .always || diagnosticsModel.allowsAlwaysSend }
                        .map { .init(id: $0.rawValue, label: modeTitle($0)) },
                    selection: Binding(
                        get: { diagnosticsModel.consentMode.rawValue },
                        set: { picker = .consent(DiagnosticsConsentChoice(rawValue: $0)) }
                    )
                ),
                value: modeTitle(diagnosticsModel.consentMode),
                presentPicker: { _ in picker = .consent(nil) }
            )
            .focused(detailFocus, equals: .supportDiagnosticsConsent)
            .disabled(!diagnosticsModel.canChangeConsent)
        }

        Button {
            Task { await diagnosticsModel.createAndSendManualReport() }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 21, weight: .medium))
                Text(.settingsDiagnosticsSend)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .supportDiagnosticsSend)
        .disabled(!diagnosticsModel.featureState.isUploadAvailable)
        .disabledWhileBusy(diagnosticsModel.isWorking)

        if !diagnosticsModel.debugLoggingEnabled {
            TVSettingsFooter(.diagnosticsSendDebugOffFooterTv)
        }

        if diagnosticsModel.isWorking {
            ProgressView {
                Text(.diagnosticsPreparing)
            }
            .padding(.horizontal, 24)
        }

        if let notice = diagnosticsModel.notice {
            TVSettingsFooter(.verbatim(notice.text(in: locale)))
        }

        if diagnosticsModel.canManageDiagnostics, !diagnosticsModel.pendingReports.isEmpty {
            TVSettingsSectionHeader(.diagnosticsSectionPendingTv(diagnosticsModel.pendingReports.count))
            ForEach(diagnosticsModel.pendingReports) { report in
                Button {
                    selectedReport = report
                } label: {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(report.binding.type.listTitle)
                                .font(.system(size: 25, weight: .medium))
                            Text(report.binding.capturedAtDate, format: .dateTime.month().day().hour().minute())
                                .font(.system(size: 19))
                                .opacity(0.62)
                        }
                        Spacer(minLength: 16)
                        Text(.diagnosticsReportExpiresRelative(
                            expiryDate(for: report).formatted(.relative(presentation: .named).locale(locale))
                        ))
                        .font(.system(size: 20))
                        .opacity(0.62)
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 17, weight: .semibold))
                            .opacity(0.55)
                    }
                }
                .buttonStyle(TVSettingsPaneRowStyle())
                .focused(detailFocus, equals: .supportDiagnosticsPending(report.id.uuidString))
            }
        }

        if diagnosticsModel.canManageDiagnostics, !diagnosticsModel.sentHistory.isEmpty {
            TVSettingsSectionHeader(.diagnosticsSectionSentHistoryTv)
            ForEach(diagnosticsModel.sentHistory) { item in
                TVSettingsInfoRow(title: .verbatim(item.shortID), value: sentDate(item.sentAt))
            }
        }
    }

    private var nonAvailableStatusBanner: String? {
        switch diagnosticsModel.featureState {
        case .available, .loading, .permanentlyHidden:
            return nil
        case .offline:
            return AppLanguage.string(.diagnosticsAvailabilityOfflineDetail, locale: locale)
        case .disabledByServer, .storageUnavailable:
            return AppLanguage.string(diagnosticsModel.featureState.title, locale: locale)
        }
    }

    private func modeTitle(_ mode: DiagnosticsConsentChoice) -> LocalizedStringResource {
        switch mode {
        case .ask: return .diagnosticsCrashReportsAsk
        case .always: return .diagnosticsCrashReportsAlways
        case .never: return .diagnosticsCrashReportsNever
        }
    }

    private func expiryDate(for report: PendingReport) -> Date {
        report.binding.capturedAtDate.addingTimeInterval(PendingReportStore.expiryInterval)
    }

    private func sentDate(_ value: String) -> LocalizedStringResource {
        guard let date = DiagnosticsDates.date(from: value) else { return .diagnosticsSentHistorySentFallback }
        return .verbatim(date.formatted(.dateTime.month().day().hour().minute().locale(locale)))
    }

    // MARK: - About

    @ViewBuilder
    private var aboutSection: some View {
        TVSettingsSectionHeader(.settingsAboutHeaderTv)

        TVSettingsInfoRow(
            title: .settingsAboutAppVersion,
            value: .verbatim(SettingsViewModel.versionString)
        )

        Button(action: presentPrivacyPolicy) {
            HStack(spacing: 16) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 21, weight: .medium))
                Text(.settingsAboutPrivacyPolicy)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
                Image(systemName: "qrcode")
                    .font(.system(size: 18, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .supportPrivacyPolicy)

        Button(action: presentAcknowledgements) {
            HStack(spacing: 16) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 21, weight: .medium))
                Text(.settingsAboutAcknowledgements)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 18, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .supportAcknowledgements)

        Button(action: presentSourceCode) {
            HStack(spacing: 16) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 21, weight: .medium))
                Text(.settingsAboutSourceCode)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
                Image(systemName: "qrcode")
                    .font(.system(size: 18, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .supportSourceCode)
    }
}
#endif
