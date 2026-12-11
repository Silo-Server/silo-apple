import XCTest
@testable import Silo

@MainActor
final class DiagnosticsViewModelTests: XCTestCase {
    private func accountDefaults(named name: String) throws -> SharedDefaults {
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let account = AccountSelection(serverId: "home", localAccountId: UUID().uuidString)
        defaults.set(account.serverId, forKey: SharedStorage.activeServerIdKey)
        defaults.set(try JSONEncoder().encode(account), forKey: SharedStorage.activeAccountKey)
        return defaults
    }

    func testAdultDestinationFollowsAccountAcrossProfileSwitches() throws {
        let name = "diagnostics-destination-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let store = DiagnosticsDestinationStore(defaults: defaults)
        let first = AccountSelection(serverId: "home", localAccountId: UUID().uuidString)
        let second = AccountSelection(serverId: "home", localAccountId: UUID().uuidString)
        defaults.set(first.serverId, forKey: SharedStorage.activeServerIdKey)
        defaults.set(try JSONEncoder().encode(first), forKey: SharedStorage.activeAccountKey)
        defaults.set("self_hosted", forKey: "diagnostics.destination.v1")
        defaults.set("self_hosted", forKey: "diagnostics.destination.v2.home.\(first.localAccountId)")
        XCTAssertEqual(store.selectedDestination, .selfHosted)
        XCTAssertNil(store.explicitChoice)
        store.select(.selfHosted)
        defaults.set("kid", forKey: SharedStorage.profileIdKey)
        XCTAssertEqual(store.selectedDestination, .selfHosted)
        defaults.set(try JSONEncoder().encode(second), forKey: SharedStorage.activeAccountKey)
        XCTAssertEqual(store.selectedDestination, .selfHosted)
        XCTAssertNil(store.explicitChoice)
        defaults.set(try JSONEncoder().encode(first), forKey: SharedStorage.activeAccountKey)
        XCTAssertEqual(store.explicitChoice, .selfHosted)
        store.select(.hosted)
        XCTAssertEqual(store.selectedDestination, .hosted)
    }

    func testUpgradeKeepsAdultConsentAndQueueUntilExplicitChoiceEnablesChild() async throws {
        let fixture = try makeServerModel()
        let model = fixture.model
        let binding = fixture.snapshot.binding
        let adult = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        let child = UserProfile(id: "kid", name: "Kid", avatarEmoji: nil, hasPin: false, isChild: true)
        let report = try fixture.pending.save(manualCapture(binding: binding, profileID: adult.id))
        fixture.consent.setMode(.always, for: binding, noticeVersion: 1)
        await model.load(profile: adult)
        XCTAssertEqual(model.selectedDestination, .selfHosted)
        XCTAssertEqual(model.consentMode, .always)
        XCTAssertEqual(model.pendingReports.map(\.id), [report.id])
        await model.load(profile: child)
        XCTAssertFalse(model.shouldShowSettings)
        await model.load(profile: adult)
        await model.setDestination(.selfHosted)
        await model.load(profile: child)
        XCTAssertTrue(model.shouldShowSettings)
    }

    #if os(tvOS)
    func testDelayedAbnormalExitSaveRechecksConsentAndChildChoice() async throws {
        let fixture = try makeServerModel()
        let binding = fixture.snapshot.binding
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(.init(binding: binding, noticeVersion: 1))
        defer { DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil) }
        let context = DiagnosticsCaptureContext(
            binding: binding, profileID: "kid", consentMode: .prompt, noticeVersion: 1,
            appVersion: "1", appBuild: "1", platform: .tvos, osVersion: "26.0"
        )
        let coordinator = DiagnosticsCoordinator(
            consentStore: fixture.consent, destinationStore: fixture.destinations, pendingStore: fixture.pending
        )
        func finishCapture() async {
            let marker = ExitSentinelMarker(
                runID: UUID().uuidString, startedAt: DiagnosticsTimestamp.string(from: Date()),
                binding: binding, profileID: "kid"
            )
            let handled = await coordinator.saveAbnormalExit(marker: marker, context: context, isChild: true)
            XCTAssertTrue(handled)
        }
        await finishCapture()
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        fixture.destinations.select(.selfHosted)
        await finishCapture()
        XCTAssertEqual(fixture.pending.listReports().count, 1)
        fixture.consent.setMode(.never, for: binding, noticeVersion: 1)
        let erased = await coordinator.turnOffAndDelete(binding: binding)
        XCTAssertTrue(erased)
        await finishCapture()
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
    }

    func testHostedAbnormalExitSavesOnlyAdultReportsWithoutProfileID() async throws {
        let fixture = try makeServerModel()
        let binding = DiagnosticsBinding.hosted(serverRegistryID: "server", accountUserID: "account")
        fixture.destinations.select(.hosted)
        fixture.consent.setMode(.ask, for: binding, noticeVersion: 1)
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(.init(binding: binding, noticeVersion: 1))
        defer { DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil) }
        let context = DiagnosticsCaptureContext(
            binding: binding, profileID: nil, consentMode: .prompt, noticeVersion: 1,
            appVersion: "1", appBuild: "1", platform: .tvos, osVersion: "26.0"
        )
        let coordinator = DiagnosticsCoordinator(
            consentStore: fixture.consent, destinationStore: fixture.destinations, pendingStore: fixture.pending
        )

        func capture(profileID: String, isChild: Bool) async {
            let marker = ExitSentinelMarker(
                runID: UUID().uuidString, startedAt: DiagnosticsTimestamp.string(from: Date()),
                binding: binding, profileID: profileID
            )
            let handled = await coordinator.saveAbnormalExit(marker: marker, context: context, isChild: isChild)
            XCTAssertTrue(handled)
        }

        await capture(profileID: "kid", isChild: true)
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        await capture(profileID: "adult", isChild: false)
        let reports = fixture.pending.listReports()
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first?.binding.profileID)
    }
    #endif

    func testChildFollowsAdultDestinationAndConsent() async throws {
        let fixture = try makeServerModel()
        let model = fixture.model
        let child = UserProfile(id: "kid", name: "Kid", avatarEmoji: nil, hasPin: false, isChild: true)
        await model.load(profile: child)
        XCTAssertFalse(model.shouldShowSettings)
        fixture.destinations.select(.selfHosted)
        await model.load(profile: child)
        XCTAssertTrue(model.shouldShowSettings)
        XCTAssertFalse(model.canManageDiagnostics)
        XCTAssertFalse(model.allowsAlwaysSend)
        let other = try fixture.pending.save(manualCapture(binding: fixture.snapshot.binding, profileID: "other"))
        _ = try fixture.pending.save(manualCapture(binding: fixture.snapshot.binding, profileID: child.id, runID: "previous"))
        await model.load(profile: child)
        XCTAssertNil(model.manualReportToRetry)
        let own = try fixture.pending.save(manualCapture(binding: fixture.snapshot.binding, profileID: child.id))
        await model.load(profile: child)
        XCTAssertEqual(model.manualReportToRetry?.id, own.id)
        XCTAssertTrue(try fixture.pending.claimSelfHostedDelivery(own))
        await model.load(profile: child)
        XCTAssertNil(model.manualReportToRetry)
        XCTAssertNotNil(fixture.pending.report(id: other.id))
        await model.setConsentMode(.always)
        XCTAssertEqual(model.consentMode, .ask)
        await model.setDestination(.hosted)
        XCTAssertEqual(fixture.destinations.selectedDestination, .selfHosted)
        fixture.consent.setMode(.never, for: fixture.snapshot.binding, noticeVersion: 1)
        await model.load(profile: child)
        XCTAssertFalse(model.shouldShowSettings)
    }

    func testAlwaysSkipsReportsWhenActiveProfileHasChanged() async throws {
        let fixture = try makeServerModel()
        let model = fixture.model
        fixture.destinations.select(.selfHosted)
        let previous = UserProfile(id: UUID().uuidString, name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        let report = try fixture.pending.save(manualCapture(binding: fixture.snapshot.binding, profileID: previous.id))
        await model.load(profile: previous)
        XCTAssertEqual(model.pendingReports.map(\.id), [report.id])
        await model.setConsentMode(.always)
        XCTAssertTrue(fixture.pending.canAutoUpload(fingerprint: report.binding.fingerprint, binding: fixture.snapshot.binding))
    }

    #if os(iOS)
    func testReenablingConsentStartsANewMetricKitSession() async throws {
        let fixture = try makeServerModel()
        let model = fixture.model
        let originalProfile = AuthService.shared.profileId
        defer {
            SharedDefaults.shared.set(originalProfile, forKey: SharedStorage.profileIdKey)
            DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil)
            DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(false)
            MetricKitCapture.shared.endSession()
        }
        let adult = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        SharedDefaults.shared.set(adult.id, forKey: SharedStorage.profileIdKey)
        fixture.destinations.select(.selfHosted)
        fixture.eligibility.record(isChild: false, profileID: adult.id, binding: fixture.snapshot.binding)
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(.init(binding: fixture.snapshot.binding, noticeVersion: 1))
        DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(true)
        await model.load(profile: adult)
        for mode in [DiagnosticsConsentChoice.ask, .always] {
            await model.setConsentMode(.never)
            XCTAssertNil(MetricKitCapture.shared.currentSession)
            await model.setConsentMode(mode)
            XCTAssertEqual(MetricKitCapture.shared.currentSession?.profileID, adult.id)
            XCTAssertEqual(MetricKitCapture.shared.currentSession?.binding, fixture.snapshot.binding)
        }
    }
    #endif

    func testEquivalentStatusRefreshesShareAnEpoch() {
        var epoch = DiagnosticsStatusRefreshEpoch()

        let firstHosted = epoch.begin(destination: .hosted)
        let secondHosted = epoch.begin(destination: .hosted)

        XCTAssertEqual(firstHosted, secondHosted)
        XCTAssertTrue(epoch.isCurrent(firstHosted, destination: .hosted))

        let selfHosted = epoch.begin(destination: .selfHosted)
        XCTAssertNotEqual(firstHosted, selfHosted)
        XCTAssertFalse(epoch.isCurrent(firstHosted, destination: .hosted))
        XCTAssertTrue(epoch.isCurrent(selfHosted, destination: .selfHosted))
    }

    func testLoadSynchronizesDestinationChangedByAnotherViewModel() async throws {
        let suiteName = "diagnostics-view-model-shared-destination-\(UUID().uuidString)"
        let defaults = try accountDefaults(named: suiteName)
        let destinationStore = DiagnosticsDestinationStore(defaults: defaults)
        destinationStore.select(.hosted)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DiagnosticsViewModel-shared-destination-\(UUID().uuidString)",
            isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let pendingStore = PendingReportStore(rootDirectory: root)
        let coordinator = DiagnosticsCoordinator(
            destinationStore: destinationStore,
            pendingStore: pendingStore
        )
        let model = DiagnosticsViewModel(
            coordinator: coordinator,
            pendingStore: pendingStore,
            destinationStore: destinationStore
        )

        destinationStore.select(.selfHosted)
        await model.load(profile: nil)

        XCTAssertEqual(model.selectedDestination, .selfHosted)
        XCTAssertTrue(model.pendingReports.isEmpty)
        XCTAssertNil(model.prompt)
    }

    func testOutOfOrderDestinationRefreshCannotPublishStaleState() async throws {
        let suiteName = "diagnostics-view-model-\(UUID().uuidString)"
        let defaults = try accountDefaults(named: suiteName)
        let destinationStore = DiagnosticsDestinationStore(defaults: defaults)
        destinationStore.select(.hosted)
        let consentStore = DiagnosticsConsentStore(
            defaults: defaults,
            onNeverSelected: { _ in }
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DiagnosticsViewModel-\(UUID().uuidString)",
            isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let pendingStore = PendingReportStore(rootDirectory: root)
        let coordinator = DiagnosticsCoordinator(
            consentStore: consentStore,
            destinationStore: destinationStore,
            pendingStore: pendingStore
        )
        let provider = ControlledStatusProvider(
            hosted: makeSnapshot(destination: .hosted, status: .disabled),
            selfHosted: makeSnapshot(destination: .selfHosted, status: .available)
        )
        let model = DiagnosticsViewModel(
            coordinator: coordinator,
            consentStore: consentStore,
            pendingStore: pendingStore,
            destinationStore: destinationStore,
            statusRefresher: { destination in
                await provider.status(for: destination)
            },
            cachedStatusProvider: { _ in nil }
        )
        defer { DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil) }

        await model.load(profile: UserProfile(
            id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false
        ))
        let slowRefresh = Task { await model.setDestination(.selfHosted) }
        await provider.waitForSelfHostedRequest()

        await model.setDestination(.hosted)
        XCTAssertEqual(model.selectedDestination, .hosted)
        XCTAssertEqual(model.featureState, .disabledByServer)

        provider.resumeSelfHostedRequest()
        await slowRefresh.value

        XCTAssertEqual(model.selectedDestination, .hosted)
        XCTAssertEqual(model.featureState, .disabledByServer)
        XCTAssertEqual(model.consentMode, .ask)
    }

    func testDestinationChangeImmediatelyClosesPreviousCaptureContext() {
        let binding = DiagnosticsBinding(
            serverInstanceID: "previous-destination",
            accountUserID: "account"
        )
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(
            DiagnosticsCoordinator.BreadcrumbConsentContext(
                binding: binding,
                noticeVersion: 1
            )
        )
        defer { DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil) }

        XCTAssertEqual(DiagnosticsCoordinator.currentDiagnosticsBinding, binding)

        DiagnosticsCoordinator.diagnosticsDestinationWillChange()

        XCTAssertNil(DiagnosticsCoordinator.currentDiagnosticsBinding)
    }

    private func makeServerModel() throws -> (
        model: DiagnosticsViewModel, snapshot: DiagnosticsStatusSnapshot, destinations: DiagnosticsDestinationStore,
        consent: DiagnosticsConsentStore, pending: PendingReportStore, eligibility: DiagnosticsProfileEligibilityStore
    ) {
        let name = "child-diagnostics-\(UUID())"
        let defaults = try accountDefaults(named: name)
        defaults.set("self_hosted", forKey: "diagnostics.destination.v1")
        let destinations = DiagnosticsDestinationStore(defaults: defaults)
        let consent = DiagnosticsConsentStore(defaults: defaults, onNeverSelected: { _ in })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let pending = PendingReportStore(rootDirectory: root)
        let eligibility = DiagnosticsProfileEligibilityStore(defaults: defaults)
        let coordinator = DiagnosticsCoordinator(
            consentStore: consent, destinationStore: destinations, pendingStore: pending,
            profileEligibilityStore: eligibility
        )
        let snapshot = makeSnapshot(destination: .selfHosted, status: .available)
        let model = DiagnosticsViewModel(
            coordinator: coordinator, consentStore: consent, pendingStore: pending, destinationStore: destinations,
            statusRefresher: { _ in snapshot }
        )
        return (model, snapshot, destinations, consent, pending, eligibility)
    }

    private func manualCapture(binding: DiagnosticsBinding, profileID: String, runID: String = DiagLog.captureSessionID) -> PendingReportCapture {
        let context = DiagnosticsCaptureContext(
            binding: binding, profileID: profileID, consentMode: .manual, noticeVersion: 1,
            appVersion: "1", appBuild: "1", platform: .ios, osVersion: "26.0"
        )
        let device = DeviceSnapshotBuilder.live.build(provenance: .preFailure)
        let now = Date()
        return PendingReportCapture(
            binding: binding, profileID: profileID, type: .manual, fingerprint: profileID + runID, capturedAt: now,
            manifest: context.makeManifestDraft(
                type: .manual, capturedAt: now, crash: nil,
                deviceSummary: DeviceSnapshotBuilder.live.deviceSummary(from: device), playbackSessionIDs: [], captureSessionID: runID
            ),
            deviceSnapshot: device, artifacts: []
        )
    }

    private func makeSnapshot(
        destination: DiagnosticsDestinationChoice,
        status: DiagnosticsAvailabilityStatus
    ) -> DiagnosticsStatusSnapshot {
        let response = DiagnosticsStatusResponse(
            status: status,
            serverInstanceId: destination == .hosted
                ? HostedDiagnosticsCapabilities.pinnedCollectorID
                : "self-hosted-instance",
            acceptedSchemaVersions: [1],
            maxBundleBytes: 1_048_576,
            maxManifestBytes: 65_536,
            retentionDays: 30,
            consentNoticeVersion: 1,
            uploadChunkBytes: nil
        )
        let binding = destination == .hosted
            ? DiagnosticsBinding.hosted(serverRegistryID: "server", accountUserID: "account")
            : DiagnosticsBinding(serverInstanceID: "self-hosted-instance", accountUserID: "account")
        return DiagnosticsStatusSnapshot(status: response, binding: binding)
    }

    @MainActor
    private final class ControlledStatusProvider {
        private let hosted: DiagnosticsStatusSnapshot
        private let selfHosted: DiagnosticsStatusSnapshot
        private var selfHostedRequested = false
        private var requestWaiters: [CheckedContinuation<Void, Never>] = []
        private var selfHostedContinuation: CheckedContinuation<DiagnosticsStatusSnapshot, Never>?

        init(hosted: DiagnosticsStatusSnapshot, selfHosted: DiagnosticsStatusSnapshot) {
            self.hosted = hosted
            self.selfHosted = selfHosted
        }

        func status(for destination: DiagnosticsDestinationChoice) async -> DiagnosticsStatusSnapshot {
            guard destination == .selfHosted else { return hosted }
            selfHostedRequested = true
            requestWaiters.forEach { $0.resume() }
            requestWaiters.removeAll()
            return await withCheckedContinuation { continuation in
                selfHostedContinuation = continuation
            }
        }

        func waitForSelfHostedRequest() async {
            guard !selfHostedRequested else { return }
            await withCheckedContinuation { continuation in
                requestWaiters.append(continuation)
            }
        }

        func resumeSelfHostedRequest() {
            selfHostedContinuation?.resume(returning: selfHosted)
            selfHostedContinuation = nil
        }
    }
}
