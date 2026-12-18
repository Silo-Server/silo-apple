#if !os(tvOS)
import SwiftUI

/// Unified Support & About screen merging Diagnostics (iOS/iPadOS) and About
/// (iOS/iPadOS/macOS) under one category.
struct SupportAndAboutSettingsView: View {
    #if os(iOS)
    @Bindable var diagnosticsModel: DiagnosticsViewModel
    let profile: UserProfile?
    #endif

    @Environment(\.locale) private var locale
    #if os(iOS)
    @State private var pendingModeChange: Task<Void, Never>?
    @State private var pendingAlwaysDestination: DiagnosticsDestinationChoice?
    @State private var pendingNeverDestination: DiagnosticsDestinationChoice?
    #endif

    var body: some View {
        let _ = locale
        TheatreGlassScrollPage {
            #if os(iOS)
            if diagnosticsModel.shouldShowSettings {
                diagnosticsSections
            }
            #endif
            aboutSection
        }
        .settingsPage(title: .settingsCategorySupportAbout)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        #if os(iOS)
        .task {
            await diagnosticsModel.load(profile: profile)
        }
        #endif
    }

    // MARK: - Diagnostics (iOS & iPadOS)

    #if os(iOS)
    @ViewBuilder
    private var diagnosticsSections: some View {
        // Feature State card is removed; show a concise inline status banner
        // ONLY when offline, disabled by server, or storage unavailable.
        if let bannerMessage = nonAvailableStatusBanner {
            TheatreGlassNoticeCard(
                message: bannerMessage,
                systemImage: diagnosticsModel.featureState == .offline ? "wifi.slash" : "exclamationmark.triangle.fill",
                tint: .siloWarning
            )
        }

        if diagnosticsModel.canManageDiagnostics {
            diagnosticsPreferencesSection
        }

        diagnosticsManualSection

        if diagnosticsModel.canManageDiagnostics, !diagnosticsModel.pendingReports.isEmpty {
            diagnosticsPendingSection
        }

        if diagnosticsModel.canManageDiagnostics, !diagnosticsModel.sentHistory.isEmpty {
            diagnosticsSentSection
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

    private var diagnosticsPreferencesSection: some View {
        TheatreGlassSection(
            title: .settingsDiagnostics,
            footer: diagnosticsModel.privacyDisclosure
        ) {
            SettingsLabelValue {
                Text(.diagnosticsRowSendReportsTo)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
            } value: {
                Menu {
                    ForEach(DiagnosticsDestinationChoice.allCases, id: \.self) { destination in
                        Button {
                            Task { await diagnosticsModel.setDestination(destination) }
                        } label: {
                            if destination == diagnosticsModel.selectedDestination {
                                Label(destination.title, systemImage: "checkmark")
                            } else {
                                Text(destination.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(diagnosticsModel.selectedDestination.title)
                            .font(.callout)
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.095), lineWidth: 1)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(.diagnosticsRowSendReportsTo))
                .accessibilityValue(Text(diagnosticsModel.selectedDestination.title))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 46)

            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .diagnosticsRowDebugLogging,
                isOn: Binding(
                    get: { diagnosticsModel.debugLoggingEnabled },
                    set: { enabled in Task { await diagnosticsModel.setDebugLogging(enabled) } }
                )
            )

            TheatreGlassDivider()

            TheatreGlassSegmentedRow(
                title: .diagnosticsRowCrashReports,
                options: crashReportOptions,
                selection: Binding(
                    get: { diagnosticsModel.consentMode },
                    set: requestModeChange
                )
            )
            .disabled(!diagnosticsModel.canChangeConsent)
            .confirmationDialog(
                Text(.diagnosticsAlwaysSendConfirmTitle),
                isPresented: Binding(
                    get: { pendingAlwaysDestination != nil },
                    set: { if !$0 { pendingAlwaysDestination = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingAlwaysDestination
            ) { expectedDestination in
                Button(.diagnosticsAlwaysSendConfirm) {
                    pendingAlwaysDestination = nil
                    guard diagnosticsModel.selectedDestination == expectedDestination else { return }
                    applyMode(.always)
                }
                Button(.commonCancel, role: .cancel) {
                    pendingAlwaysDestination = nil
                }
            } message: { _ in
                Text(.diagnosticsAlwaysSendSettingsMessage)
            }
            .alert(
                Text(.diagnosticsTurnOffTitle),
                isPresented: Binding(
                    get: { pendingNeverDestination != nil },
                    set: { if !$0 { pendingNeverDestination = nil } }
                ),
                presenting: pendingNeverDestination
            ) { expectedDestination in
                Button(.diagnosticsTurnOffConfirm, role: .destructive) {
                    pendingNeverDestination = nil
                    guard diagnosticsModel.selectedDestination == expectedDestination else { return }
                    applyMode(.never)
                }
                Button(.commonCancel, role: .cancel) {
                    pendingNeverDestination = nil
                }
            } message: { expectedDestination in
                if expectedDestination == .hosted {
                    Text(.diagnosticsTurnOffHostedMessage)
                } else {
                    Text(.diagnosticsTurnOffSelfHostedMessage)
                }
            }
            .onChange(of: diagnosticsModel.selectedDestination) { _, _ in
                // Dismiss any open destination-specific confirmation if the
                // destination changed before the user confirmed.
                pendingAlwaysDestination = nil
                pendingNeverDestination = nil
            }
        }
    }

    private var crashReportOptions: [TheatreGlassSegmentedOption<DiagnosticsConsentChoice>] {
        var options: [TheatreGlassSegmentedOption<DiagnosticsConsentChoice>] = [
            .init(id: .ask, label: .diagnosticsCrashReportsAsk),
        ]
        if diagnosticsModel.allowsAlwaysSend {
            options.append(.init(id: .always, label: .diagnosticsCrashReportsAlways))
        }
        options.append(.init(id: .never, label: .diagnosticsCrashReportsNever))
        return options
    }

    private var diagnosticsManualSection: some View {
        TheatreGlassSection {
            TheatreGlassActionRow(
                title: .settingsDiagnosticsSend,
                systemImage: "paperplane.fill"
            ) {
                Task { await diagnosticsModel.createAndSendManualReport() }
            }
            .disabled(!diagnosticsModel.featureState.isUploadAvailable || diagnosticsModel.isWorking)
            .opacity((!diagnosticsModel.featureState.isUploadAvailable || diagnosticsModel.isWorking) ? 0.45 : 1)

            if !diagnosticsModel.debugLoggingEnabled {
                TheatreGlassDivider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(Color.siloWarning)
                    Text(.diagnosticsSendDebugOffFooterTv)
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            if diagnosticsModel.isWorking {
                TheatreGlassDivider()
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(.diagnosticsPreparing)
                        .font(.callout)
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }

            if let notice = diagnosticsModel.notice {
                TheatreGlassDivider()
                Text(verbatim: notice.text(in: locale))
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
    }

    private var diagnosticsPendingSection: some View {
        TheatreGlassSection(title: .diagnosticsSectionPending(diagnosticsModel.pendingReports.count)) {
            ForEach(Array(diagnosticsModel.pendingReports.enumerated()), id: \.element.id) { index, report in
                if index > 0 { TheatreGlassDivider() }
                NavigationLink {
                    DiagnosticsReportDetailView(report: report, model: diagnosticsModel)
                } label: {
                    HStack(spacing: 12) {
                        DiagnosticsPendingReportRow(report: report)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.siloSettingsTextTertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var diagnosticsSentSection: some View {
        TheatreGlassSection(title: .diagnosticsSectionSentHistory) {
            ForEach(Array(diagnosticsModel.sentHistory.enumerated()), id: \.element.id) { index, item in
                if index > 0 { TheatreGlassDivider() }
                HStack(spacing: 12) {
                    Text(verbatim: item.shortID)
                        .font(.system(.callout, design: .monospaced, weight: .medium))
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text(DiagnosticsDates.date(from: item.sentAt) ?? .distantPast,
                         format: .dateTime.month().day().hour().minute())
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contextMenu {
                    Button(.diagnosticsCopyId, systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = item.shortID
                    }
                }
            }
        }
    }

    private func requestModeChange(_ mode: DiagnosticsConsentChoice) {
        pendingModeChange?.cancel()
        guard mode != diagnosticsModel.consentMode else { return }
        switch mode {
        case .ask:
            applyMode(.ask)
        case .always:
            pendingAlwaysDestination = diagnosticsModel.selectedDestination
        case .never:
            pendingNeverDestination = diagnosticsModel.selectedDestination
        }
    }

    private func applyMode(_ mode: DiagnosticsConsentChoice) {
        pendingModeChange = Task { await diagnosticsModel.setConsentMode(mode) }
    }
    #endif

    // MARK: - About

    private var aboutSection: some View {
        TheatreGlassSection(title: .settingsAboutTitle) {
            TheatreGlassInfoRow(
                title: .settingsAboutVersion,
                value: .verbatim(SettingsViewModel.versionString)
            )

            TheatreGlassDivider()

            Link(destination: SiloLegalLinks.privacyPolicy) {
                aboutLinkRow(title: .settingsAboutPrivacyPolicy, systemImage: "hand.raised.fill")
            }
            .buttonStyle(.plain)

            TheatreGlassDivider()

            TheatreGlassNavigationRow(
                title: .settingsAboutAcknowledgements,
                systemImage: "curlybraces"
            ) {
                AcknowledgementsView()
            }

            TheatreGlassDivider()

            Link(destination: SiloLegalLinks.sourceCode) {
                aboutLinkRow(title: .settingsAboutSourceCode, systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .buttonStyle(.plain)
        }
    }

    private func aboutLinkRow(title: LocalizedStringResource, systemImage: String) -> some View {
        HStack(spacing: 12) {
            TheatreGlassIconChip(systemImage: systemImage)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.siloSettingsTextPrimary)
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.forward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.siloSettingsTextTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 46, alignment: .leading)
        .contentShape(Rectangle())
    }
}
#endif
