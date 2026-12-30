#if os(iOS) || os(tvOS)
import Foundation
import Observation

@MainActor
@Observable
final class DiagnosticsViewModel {
    private(set) var featureState: DiagnosticsFeatureState = .loading
    private(set) var pendingReports: [PendingReport] = []
    private(set) var sentHistory: [DiagnosticsSentReport] = []
    private(set) var consentMode: DiagnosticsConsentChoice = .ask
    private(set) var selectedDestination: DiagnosticsDestinationChoice
    private var profile: UserProfile?
    private var profileScope: AccountScope?

    var canManageDiagnostics: Bool {
        DiagnosticsConsentStore.canManageDiagnostics(profile: profile)
    }

    private var canSendDiagnostics: Bool {
        guard featureState.isUploadAvailable, let profile,
              selectedDestination.allowsReports(isChild: profile.isChild, explicitChoice: destinationStore.explicitChoice),
              statusSnapshot?.binding.destinationChoice == selectedDestination else { return false }
        return !profile.isChild || consentMode != .never
    }

    private(set) var isWorking = false
    var notice: DiagnosticsNotice?
    var prompt: DiagnosticsPrompt?
    private(set) var debugLoggingEnabled: Bool

    var shouldShowSettings: Bool {
        canManageDiagnostics ? featureState != .permanentlyHidden : canSendDiagnostics
    }

    var canChangeConsent: Bool {
        canManageDiagnostics && statusSnapshot != nil
    }

    var allowsAlwaysSend: Bool {
        canManageDiagnostics && selectedDestination == .selfHosted
    }

    var destinationServerName: LocalizedStringResource {
        if selectedDestination == .hosted {
            return .diagnosticsDestinationHosted
        }
        return ServerRegistry.shared.activeServer.map { LocalizedStringResource.verbatim($0.displayName) }
            ?? .diagnosticsDestinationCurrentServer
    }

    var hostedPrivacyDisclosure: LocalizedStringResource {
        let retentionDays = statusSnapshot?.status.retentionDays
            ?? HostedDiagnosticsCapabilities.conservativeCaptureStatus.retentionDays
        return .diagnosticsDisclosureHosted(retentionDays)
    }

    var selfHostedPrivacyDisclosure: LocalizedStringResource {
        .diagnosticsDisclosureSelfHosted
    }

    var privacyDisclosure: LocalizedStringResource {
        selectedDestination == .hosted ? hostedPrivacyDisclosure : selfHostedPrivacyDisclosure
    }

    private let coordinator: DiagnosticsCoordinator
    private let lookupProfile: (String) async throws -> UserProfile?
    private let consentStore: DiagnosticsConsentStore
    private let pendingStore: PendingReportStore
    private let destinationStore: DiagnosticsDestinationStore
    private let statusRefresher: (DiagnosticsDestinationChoice, StartupContentPrefetcher.ForegroundProfiles?) async throws -> DiagnosticsStatusSnapshot
    private let cachedStatusProvider: (DiagnosticsDestinationChoice) async -> DiagnosticsStatusSnapshot?
    private var statusSnapshot: DiagnosticsStatusSnapshot?
    private var generation = 0
    private var isHandlingForeground = false

    init(
        coordinator: DiagnosticsCoordinator = .shared,
        consentStore: DiagnosticsConsentStore = .shared,
        pendingStore: PendingReportStore = .shared,
        destinationStore: DiagnosticsDestinationStore = .shared,
        lookupProfile: @escaping (String) async throws -> UserProfile? = { id in
            try await AuthService.shared.getProfiles().first { $0.id == id }
        },
        statusRefresher: ((DiagnosticsDestinationChoice) async throws -> DiagnosticsStatusSnapshot)? = nil,
        cachedStatusProvider: ((DiagnosticsDestinationChoice) async -> DiagnosticsStatusSnapshot?)? = nil
    ) {
        self.coordinator = coordinator
        self.lookupProfile = lookupProfile
        self.consentStore = consentStore
        self.pendingStore = pendingStore
        self.destinationStore = destinationStore
        self.statusRefresher = { destination, profiles in
            if let statusRefresher { return try await statusRefresher(destination) }
            return try await coordinator.refreshStatus(destination: destination, foreground: profiles)
        }
        self.cachedStatusProvider = cachedStatusProvider ?? { destination in
            await coordinator.cachedStatusForActiveServer(destination: destination)
        }
        self.selectedDestination = destinationStore.selectedDestination
        self.debugLoggingEnabled = consentStore.debugLoggingEnabled
    }

    func load(profile: UserProfile?) async {
        prepare(profile: profile)
        let expectedGeneration = generation
        await coordinator.scheduleHostedDeletionMaintenance()
        guard generation == expectedGeneration else { return }
        await refreshStatusAndLocalState()
    }

    private func prepare(profile: UserProfile?) {
        let scope = destinationStore.accountScope
        if profileScope != scope || self.profile?.id != profile?.id || self.profile?.isChild != profile?.isChild {
            reset()
        }
        self.profile = profile
        profileScope = scope
        synchronizeSelectedDestination()
        // A role change on another device does not trigger a local profile switch.
        // An ineligible profile skips the status refresh that normally closes capture.
        if let scope, profile == nil || scope.profileId == profile?.id,
           !selectedDestination.allowsReports(isChild: profile?.isChild, explicitChoice: destinationStore.explicitChoice),
           DiagnosticsCoordinator.isDiagnosticsCaptureEnabled {
            DiagnosticsCoordinator.activeProfileWillChange()
        }
    }

    func reset() {
        generation &+= 1
        featureState = .loading
        pendingReports = []
        sentHistory = []
        consentMode = .ask
        selectedDestination = destinationStore.selectedDestination
        profile = nil
        profileScope = nil
        isWorking = false
        notice = nil
        prompt = nil
        statusSnapshot = nil
    }

    func handleForeground(profiles: StartupContentPrefetcher.ForegroundProfiles? = nil) async {
        synchronizeSelectedDestination()
        await coordinator.scheduleHostedDeletionMaintenance()
        // Collapse overlapping triggers (auth-state, server/profile,
        // notification, scene-phase) into a single refresh. The guard is set
        // before the first suspension so concurrent callers on the main actor
        // don't each repeat the work.
        guard !isHandlingForeground else { return }
        isHandlingForeground = true
        defer { isHandlingForeground = false }

        let lookupGeneration = generation
        guard let startingIdentity = await currentIdentity() else {
            reset()
            return
        }
        let profile: UserProfile?
        do {
            if let id = startingIdentity.profileID {
                if let profiles {
                    profile = try await profiles.values().first { $0.id == id }
                } else {
                    profile = try await lookupProfile(id)
                }
            } else {
                profile = nil
            }
        } catch {
            // A network outage says nothing about the current profile. Keep
            // the last verified session until a lookup establishes a change.
            if Task.isCancelled || DiagnosticsCoordinator.isTransientCaptureFallbackFailure(error) { return }
            profile = nil
        }
        guard startingIdentity == (await currentIdentity()), lookupGeneration == generation else { return }
        prepare(profile: profile)
        guard prompt == nil else { return }
        let startingGeneration = generation
        await refreshStatusAndLocalState(foreground: profiles)
        guard startingGeneration == generation,
              startingIdentity == (await currentIdentity()) else {
            reset()
            return
        }
        guard canSendDiagnostics,
              let snapshot = statusSnapshot else {
            return
        }

        if consentMode == .always {
            await uploadAutomaticallyEligibleReports(binding: snapshot.binding)
            let identityAfterUpload = await currentIdentity()
            if startingGeneration != generation || startingIdentity != identityAfterUpload {
                reset()
            }
            return
        }

        let eligible = foregroundReports.filter { report in
            report.binding.type != .manual
                && !report.state.isPermanentFailure
                && !report.state.promptDeclined
                && !report.state.isAwaitingHostedStatus
                && DiagnosticsPromptPolicy.isEligible(
                    reportBinding: report.binding.binding,
                    currentBinding: snapshot.binding,
                    status: snapshot.status.status,
                    mode: consentMode,
                    isSuppressed: !pendingStore.canAutoUpload(
                        fingerprint: report.binding.fingerprint,
                        binding: snapshot.binding
                    ),
                    isChildProfile: profile?.isChild ?? true,
                    explicitChoice: destinationStore.explicitChoice
                )
        }
        guard startingGeneration == generation,
              startingIdentity == (await currentIdentity()) else {
            reset()
            return
        }
        if !eligible.isEmpty {
            prompt = DiagnosticsPrompt(reports: eligible)
        }
    }

    // Settings and the foreground prompt have independent lifetimes. Verify
    // the adult again before granting permission, including on re-selection.
    private func authorizeManagement(allowOffline: Bool = false) async -> Bool {
        guard canManageDiagnostics, let profileScope, let id = profileScope.profileId,
              id == profile?.id, profileScope == destinationStore.accountScope else { return false }
        let expectedGeneration = generation
        let consentGeneration = consentStore.mutationGeneration
        let fresh: UserProfile?
        do {
            fresh = try await lookupProfile(id)
        } catch {
            // Loss of connectivity must not prevent a local opt-out or erasure.
            guard allowOffline, DiagnosticsCoordinator.isTransientCaptureFallbackFailure(error) else { return false }
            fresh = profile
        }
        guard !Task.isCancelled, generation == expectedGeneration,
              profileScope == destinationStore.accountScope else { return false }
        guard fresh?.id == id, fresh?.isChild == false else {
            prepare(profile: fresh)
            return false
        }
        // A delayed approval cannot undo an opt-out made during the lookup.
        return allowOffline || consentGeneration == consentStore.mutationGeneration
    }

    func setDebugLogging(_ enabled: Bool) async {
        guard await authorizeManagement(allowOffline: !enabled) else { return }
        consentStore.debugLoggingEnabled = enabled
        debugLoggingEnabled = enabled
    }

    func setConsentMode(_ mode: DiagnosticsConsentChoice) async {
        guard await authorizeManagement(allowOffline: mode == .never), let snapshot = statusSnapshot else { return }
        guard mode != .always || allowsAlwaysSend else { return }
        let operationGeneration = generation
        consentStore.setMode(
            mode,
            for: snapshot.binding,
            noticeVersion: snapshot.status.consentNoticeVersion,
            purgeImmediately: mode != .never
        )
        #if os(iOS)
        let wasOff = consentMode == .never
        #endif
        consentMode = mode
        if mode == .never {
            isWorking = true
            let erased = await coordinator.turnOffAndDelete(binding: snapshot.binding)
            guard generation == operationGeneration,
                  statusSnapshot?.binding == snapshot.binding else {
                return
            }
            isWorking = false
            pendingReports = []
            prompt = nil
            if !erased {
                let hasLocalEvidence = !pendingStore.listReports(
                    for: snapshot.binding,
                    now: Date()
                ).isEmpty
                notice = DiagnosticsNotice(
                    message: hasLocalEvidence
                        ? .diagnosticsNoticeOffLocalRetry
                        : .diagnosticsNoticeOffRemoteQueued
                )
            }
        } else {
            #if os(iOS)
            if wasOff {
                await coordinator.resumeMetricKitCapture(for: snapshot.binding)
                guard generation == operationGeneration, consentMode == mode else { return }
            }
            #endif
            await reloadLocalState(for: snapshot)
            if mode == .always, featureState.isUploadAvailable {
                await uploadAutomaticallyEligibleReports(binding: snapshot.binding)
            }
        }
    }

    func setDestination(_ destination: DiagnosticsDestinationChoice) async {
        guard await authorizeManagement(), let profileScope else { return }
        let resolvedDestination = destinationStore.resolved(destination)
        destinationStore.select(resolvedDestination, for: profileScope)
        guard resolvedDestination != selectedDestination else { return }
        generation &+= 1
        let refreshGeneration = generation
        DiagnosticsCoordinator.diagnosticsDestinationWillChange()
        selectedDestination = resolvedDestination
        statusSnapshot = nil
        featureState = .loading
        consentMode = .ask
        pendingReports = []
        sentHistory = []
        prompt = nil
        notice = nil
        isWorking = false
        await refreshStatusAndLocalState(
            destination: resolvedDestination,
            expectedGeneration: refreshGeneration
        )
    }

    var manualReportToRetry: PendingReport? {
        guard canSendDiagnostics, !canManageDiagnostics else { return nil }
        return pendingReports.first {
            $0.binding.type == .manual && !$0.state.isPermanentFailure
                && $0.manifest.report.captureSessionID == DiagLog.captureSessionID
        }
    }

    func createAndSendManualReport() async {
        guard canSendDiagnostics, !isWorking else { return }
        isWorking = true
        notice = nil
        defer { isWorking = false }

        do {
            // The child's only send action also retries evidence kept after
            // a definite failure. Never replay an unanswered delivery.
            let report: PendingReport
            if let retry = manualReportToRetry {
                report = retry
            } else {
                report = try await coordinator.createManualReport(destination: selectedDestination)
            }
            _ = try await coordinator.buildBundle(for: report)
            let decision = await coordinator.upload(report: report)
            handle(decision, report: report)
            await reloadLocalStateIfPossible()
        } catch {
            notice = DiagnosticsNotice(message: .diagnosticsNoticeCreateFailed)
            await reloadLocalStateIfPossible()
        }
    }

    func delete(_ report: PendingReport) async {
        guard !isWorking, await authorizeManagement(allowOffline: true) else { return }
        isWorking = true
        let erased = await coordinator.delete(report: report)
        isWorking = false
        if !erased {
            let message: LocalizedStringResource = pendingStore.report(id: report.id) == nil
                ? .diagnosticsNoticeLocalDeletedRemoteQueued
                : .diagnosticsNoticeDeleteFailed
            notice = DiagnosticsNotice(message: message)
        }
        await reloadLocalStateIfPossible()
    }

    func canSend(_ report: PendingReport) -> Bool {
        guard canManageDiagnostics, canSendDiagnostics, let statusSnapshot else { return false }
        return report.isUploadable(to: statusSnapshot.binding)
    }

    func send(_ report: PendingReport) async {
        guard canSend(report), !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        let decision = await coordinator.upload(report: report)
        handle(decision, report: report)
        await reloadLocalStateIfPossible()
    }

    func declinePrompt() {
        guard let prompt else { return }
        // Suppress re-prompting for the report's lifetime (7 days); the 24h
        // auto-upload throttle alone would re-surface it. The report stays
        // sendable from settings.
        for report in prompt.reports {
            pendingStore.markPromptDeclined(report)
        }
        self.prompt = nil
    }

    func sendPrompt(always: Bool) async {
        guard !isWorking, canSendDiagnostics, let prompt, let snapshot = statusSnapshot else { return }
        let shouldAlwaysSend = always && allowsAlwaysSend
        let startingGeneration = generation
        isWorking = true
        if shouldAlwaysSend {
            guard await authorizeManagement(), self.prompt?.id == prompt.id else {
                if startingGeneration == generation { isWorking = false }
                return
            }
            consentStore.setMode(
                .always,
                for: snapshot.binding,
                noticeVersion: snapshot.status.consentNoticeVersion
            )
            consentMode = .always
        }

        var messages: [LocalizedStringResource] = []
        for report in prompt.reports {
            let decision = await coordinator.upload(report: report)
            guard startingGeneration == generation else { return }
            messages.append(Self.message(for: decision))
            applyConsentChange(of: decision)
            recordSuccessfulUpload(decision, binding: report.binding.binding)
        }
        // Two reports with the same outcome say it once. Compared in English,
        // so the result doesn't depend on how a translation words them.
        var seen = Set<String>()
        let english = Locale(identifier: "en")
        let uniqueMessages = messages.filter { seen.insert(AppLanguage.string($0, locale: english)).inserted }
        notice = DiagnosticsNotice(messages: uniqueMessages)
        self.prompt = nil
        isWorking = false
        await reloadLocalStateIfPossible()
    }

    func summary(for report: PendingReport) async -> DiagnosticsReportSummary {
        let manifest = (try? await coordinator.buildBundle(for: report))?.manifest
        let logSummary = manifest?.logSummary ?? report.manifest.logSummary
        let device = report.manifest.deviceSummary
        return DiagnosticsReportSummary(
            reportID: report.id,
            type: report.binding.type,
            capturedAt: report.binding.capturedAtDate,
            expiresAt: report.binding.capturedAtDate.addingTimeInterval(PendingReportStore.expiryInterval),
            crashSummary: report.manifest.crash?.summary,
            deviceIdentity: "\(device.manufacturer) \(device.model) · \(device.os) · \(device.formFactor)",
            categories: logSummary.categories,
            lineCount: logSummary.lines,
            destinationServerName: report.binding.binding.destinationChoice == .hosted
                ? .diagnosticsDestinationHosted
                : destinationServerName
        )
    }

    private func refreshStatusAndLocalState(foreground: StartupContentPrefetcher.ForegroundProfiles? = nil) async {
        guard let profile, selectedDestination.allowsReports(isChild: profile.isChild, explicitChoice: destinationStore.explicitChoice) else { return }
        await refreshStatusAndLocalState(
            destination: selectedDestination,
            expectedGeneration: generation,
            foreground: foreground
        )
    }

    private func refreshStatusAndLocalState(
        destination: DiagnosticsDestinationChoice,
        expectedGeneration: Int,
        foreground: StartupContentPrefetcher.ForegroundProfiles? = nil
    ) async {
        do {
            let snapshot = try await statusRefresher(destination, foreground)
            guard isCurrent(destination: destination, generation: expectedGeneration) else {
                return
            }
            statusSnapshot = snapshot
            await reloadLocalState(
                for: snapshot,
                destination: destination,
                expectedGeneration: expectedGeneration
            )
            guard isCurrent(destination: destination, generation: expectedGeneration) else { return }
            featureState = Self.featureState(for: snapshot.status.status)
        } catch APIv2Error.serverUpdateRequired {
            guard isCurrent(destination: destination, generation: expectedGeneration) else {
                return
            }
            statusSnapshot = nil
            featureState = .permanentlyHidden
            pendingReports = []
            sentHistory = []
        } catch {
            let cachedStatus = await cachedStatusProvider(destination)
            guard isCurrent(destination: destination, generation: expectedGeneration) else {
                return
            }
            statusSnapshot = cachedStatus
            featureState = .offline
            if let cachedStatus {
                await reloadLocalState(
                    for: cachedStatus,
                    destination: destination,
                    expectedGeneration: expectedGeneration
                )
            } else {
                pendingReports = []
                sentHistory = []
            }
        }
    }

    private func reloadLocalStateIfPossible() async {
        guard let statusSnapshot else { return }
        await reloadLocalState(
            for: statusSnapshot,
            destination: selectedDestination,
            expectedGeneration: generation
        )
    }

    private func reloadLocalState(for snapshot: DiagnosticsStatusSnapshot) async {
        await reloadLocalState(
            for: snapshot,
            destination: selectedDestination,
            expectedGeneration: generation
        )
    }

    private func reloadLocalState(
        for snapshot: DiagnosticsStatusSnapshot,
        destination: DiagnosticsDestinationChoice,
        expectedGeneration: Int
    ) async {
        guard isCurrent(destination: destination, generation: expectedGeneration) else {
            return
        }
        let record = consentStore.record(
            for: snapshot.binding,
            currentNoticeVersion: snapshot.status.consentNoticeVersion
        )
        let reports: [PendingReport]
        if record.mode == .never {
            if canManageDiagnostics { _ = await coordinator.turnOffAndDelete(binding: snapshot.binding) }
            reports = []
        } else {
            reports = await coordinator.pendingReports(for: snapshot.binding)
        }
        guard isCurrent(destination: destination, generation: expectedGeneration) else {
            return
        }
        consentMode = record.mode
        pendingReports = canManageDiagnostics ? reports : reports.filter {
            $0.binding.profileID == profile?.id && $0.binding.binding.destinationChoice == .selfHosted
        }
        sentHistory = canManageDiagnostics ? consentStore.sentHistory(for: snapshot.binding) : []
        debugLoggingEnabled = consentStore.debugLoggingEnabled
    }

    private func isCurrent(
        destination: DiagnosticsDestinationChoice,
        generation expectedGeneration: Int
    ) -> Bool {
        generation == expectedGeneration && selectedDestination == destination
    }

    /// Settings and the app-level crash prompt own separate view models. Read
    /// through their shared store at every hydration boundary so neither can
    /// keep presenting or sending against a destination changed by the other.
    private func synchronizeSelectedDestination() {
        let persistedDestination = destinationStore.selectedDestination
        guard persistedDestination != selectedDestination else { return }
        generation &+= 1
        selectedDestination = persistedDestination
        statusSnapshot = nil
        featureState = .loading
        pendingReports = []
        sentHistory = []
        consentMode = .ask
        prompt = nil
        notice = nil
    }

    // Adults can manage the account queue, but only the capturing profile
    // can answer a prompt or spend the retry allowance on its own server.
    private var foregroundReports: [PendingReport] {
        guard let binding = statusSnapshot?.binding else { return [] }
        return pendingReports.filter {
            $0.isUploadable(to: binding) && (binding.destinationChoice == .hosted || $0.binding.profileID == profile?.id)
        }
    }

    private func uploadAutomaticallyEligibleReports(binding: DiagnosticsBinding) async {
        isWorking = true
        defer { isWorking = false }

        // A report the user explicitly declined stays sendable manually but is
        // never sent automatically — not by prompt and not by Always-mode
        // auto-upload — even if they later switch to Always.
        let batchGeneration = generation
        for report in foregroundReports where !report.state.isPermanentFailure
            && !report.state.promptDeclined
            && pendingStore.canAutoUpload(
                fingerprint: report.binding.fingerprint,
                binding: binding
            ) {
            guard generation == batchGeneration, consentMode == .always,
                  report.binding.profileID == AuthService.shared.profileId else { break }
            let decision = await coordinator.upload(report: report, automatic: true)
            guard generation == batchGeneration,
                  report.binding.profileID == AuthService.shared.profileId else { return }
            notice = DiagnosticsNotice(message: Self.message(for: decision))
            applyConsentChange(of: decision)
            recordSuccessfulUpload(decision, binding: binding)
        }
        await reloadLocalStateIfPossible()
    }

    private func handle(_ decision: DiagnosticsUploadDecision, report: PendingReport) {
        notice = DiagnosticsNotice(message: Self.message(for: decision))
        recordSuccessfulUpload(decision, binding: report.binding.binding)
        applyConsentChange(of: decision)
    }

    /// A stale-consent answer means Crash Reports was reset to Ask.
    private func applyConsentChange(of decision: DiagnosticsUploadDecision) {
        if decision == .keptStaleConsent {
            consentMode = .ask
        }
    }

    private func recordSuccessfulUpload(
        _ decision: DiagnosticsUploadDecision,
        binding: DiagnosticsBinding
    ) {
        guard case .uploaded(let response) = decision else { return }
        consentStore.recordSent(shortID: response.shortID, for: binding)
    }

    /// Reference IDs, states and rejection codes are the service's own values
    /// and stay as sent.
    private static func message(for decision: DiagnosticsUploadDecision) -> LocalizedStringResource {
        switch decision {
        case .uploaded(let response):
            if let state = response.state {
                return .diagnosticsNoticeSentAsWithState(response.shortID, state.rawValue)
            }
            return .diagnosticsNoticeSentAs(response.shortID)
        case .keptProcessing(let shortID):
            return .diagnosticsNoticeReceivedValidating(shortID)
        case .keptRejected(let code):
            if let code, !code.isEmpty {
                return .diagnosticsNoticeRejectedWithCode(code)
            }
            return .diagnosticsNoticeRejected
        case .keptRetryable:
            return .diagnosticsNoticeKeptRetry
        case .keptNeedsServerUpdate:
            return .diagnosticsNoticeKeptServerUpdate
        case .keptTooLarge:
            return .diagnosticsNoticeTooLarge
        case .keptStaleConsent:
            return .diagnosticsNoticeConsentReset
        case .keptDestinationMismatch:
            return .diagnosticsNoticeKeptOtherServer
        case .keptServerRejected:
            return .diagnosticsNoticeKeptServerRejected
        case .keptDeliveryUncertain:
            return .diagnosticsNoticeKeptUncertain
        case .discardedInvalidLocalBundle:
            return .diagnosticsNoticeInvalidDeleted
        }
    }

    private func currentIdentity() async -> RuntimeIdentity? {
        // A present, non-empty access token is still required so a sign-out
        // mid-load (token cleared) is detected as an identity change. But the
        // token's *value* is deliberately not part of the identity: HTTPClient
        // can transparently refresh an expired access token during load()'s
        // status/user calls, and fingerprinting the token would misread that
        // refresh as an account change and reset() — dropping the pending
        // prompt or Always-mode auto-upload until another foreground. The stable
        // identity is the server registry id plus the selected profile; a real
        // account switch on the same server goes through an unauthenticated
        // state that clears the token and bumps `generation`, both already
        // guarded here.
        guard let serverRegistryID = ServerRegistry.shared.activeServerId,
              let token = await TokenStore.shared.getAccessToken(),
              !token.isEmpty else {
            return nil
        }
        return RuntimeIdentity(
            serverRegistryID: serverRegistryID,
            profileID: AuthService.shared.profileId
        )
    }

    private static func featureState(
        for status: DiagnosticsAvailabilityStatus
    ) -> DiagnosticsFeatureState {
        switch status {
        case .available:
            return .available
        case .disabled:
            return .disabledByServer
        case .storageUnavailable:
            return .storageUnavailable
        }
    }

    private struct RuntimeIdentity: Equatable {
        let serverRegistryID: String
        let profileID: String?
    }
}

extension Notification.Name {
    static let diagnosticsPendingReportCreated = Notification.Name("diagnosticsPendingReportCreated")
}
#endif
