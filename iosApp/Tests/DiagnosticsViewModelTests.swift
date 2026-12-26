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
        defaults.set("adult", forKey: SharedStorage.profileIdKey)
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

    func testStaleConsentResponseCannotUndoOptOutOrReplaceNewNotice() throws {
        let fixture = try makeServerModel()
        let binding = fixture.snapshot.binding
        let consent = fixture.consent
        consent.setMode(.always, for: binding, noticeVersion: 1)
        XCTAssertTrue(consent.requestConsentAgain(for: binding, noticeVersion: 1, expectedGeneration: consent.mutationGeneration))
        XCTAssertEqual(consent.record(for: binding, currentNoticeVersion: 1).mode, .ask)
        consent.setMode(.never, for: binding, noticeVersion: 1)
        XCTAssertFalse(consent.requestConsentAgain(for: binding, noticeVersion: 1, expectedGeneration: consent.mutationGeneration))
        XCTAssertFalse(consent.persistentCaptureEnabled(for: binding, currentNoticeVersion: 1))
        consent.setMode(.always, for: binding, noticeVersion: 1)
        let sent = consent.mutationGeneration
        consent.setMode(.ask, for: binding, noticeVersion: 1)
        consent.setMode(.always, for: binding, noticeVersion: 1)
        XCTAssertFalse(consent.requestConsentAgain(for: binding, noticeVersion: 1, expectedGeneration: sent))
        XCTAssertEqual(consent.record(for: binding, currentNoticeVersion: 1).mode, .always)
        consent.setMode(.always, for: binding, noticeVersion: 2)
        XCTAssertFalse(consent.requestConsentAgain(for: binding, noticeVersion: 1, expectedGeneration: consent.mutationGeneration))
        XCTAssertEqual(consent.record(for: binding, currentNoticeVersion: 2).mode, .always)
    }

    func testConsentChangeOnAnotherAccountDoesNotSuppressAStaleNotice() throws {
        let fixture = try makeServerModel()
        let binding = fixture.snapshot.binding
        let other = DiagnosticsBinding(serverInstanceID: binding.serverInstanceID, accountUserID: "other")
        let consent = fixture.consent
        consent.setMode(.always, for: binding, noticeVersion: 1)
        let sent = consent.mutationGeneration
        consent.setMode(.always, for: other, noticeVersion: 1)
        XCTAssertTrue(consent.requestConsentAgain(for: binding, noticeVersion: 1, expectedGeneration: sent))
        XCTAssertEqual(consent.record(for: binding, currentNoticeVersion: 1).mode, .ask)
        XCTAssertEqual(consent.record(for: other, currentNoticeVersion: 1).mode, .always)
    }

    #if os(tvOS)
    private func makeExitSentinel(for marker: ExitSentinelMarker) -> ExitSentinel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("exit.json")
        let environment = ExitSentinelEnvironment(bootTime: nil, appVersion: "1", appBuild: "1", debuggerAttached: false)
        var previous = marker
        previous.appVersion = environment.appVersion
        previous.appBuild = environment.appBuild
        ExitSentinelMarkerStore(currentURL: url).writeCurrent(previous)
        let sentinel = ExitSentinel(markerURL: url, environment: { environment })
        sentinel.appDidLaunch()
        return sentinel
    }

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
        func finishCapture(afterErasure: Bool = false) async throws {
            let sentinel = makeExitSentinel(for: ExitSentinelMarker(
                runID: UUID().uuidString, startedAt: DiagnosticsTimestamp.string(from: Date()),
                binding: binding, profileID: "kid"
            ))
            let marker = try XCTUnwrap(sentinel.currentLeftoverMarker())
            if afterErasure { sentinel.purge() }
            let handled = await coordinator.saveAbnormalExit(marker: marker, context: context, isChild: true, sentinel: sentinel)
            XCTAssertTrue(handled)
        }
        try await finishCapture()
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        fixture.destinations.select(.selfHosted)
        try await finishCapture()
        XCTAssertEqual(fixture.pending.listReports().count, 1)
        // Without this empty file the report would carry the relaunched
        // process's own log.
        let report = try XCTUnwrap(fixture.pending.listReports().first)
        XCTAssertEqual(try Data(contentsOf: report.directoryURL.appendingPathComponent("logs.jsonl")), Data())
        fixture.consent.setMode(.never, for: binding, noticeVersion: 1)
        let erased = await coordinator.turnOffAndDelete(binding: binding)
        XCTAssertTrue(erased)
        try await finishCapture()
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        fixture.consent.setMode(.ask, for: binding, noticeVersion: 1)
        try await finishCapture(afterErasure: true)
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

        func capture(profileID: String, isChild: Bool) async throws {
            let sentinel = makeExitSentinel(for: ExitSentinelMarker(
                runID: UUID().uuidString, startedAt: DiagnosticsTimestamp.string(from: Date()),
                binding: binding, profileID: profileID
            ))
            let marker = try XCTUnwrap(sentinel.currentLeftoverMarker())
            let handled = await coordinator.saveAbnormalExit(marker: marker, context: context, isChild: isChild, sentinel: sentinel)
            XCTAssertTrue(handled)
        }

        try await capture(profileID: "kid", isChild: true)
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        try await capture(profileID: "adult", isChild: false)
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

    func testRoleChangeClosesCaptureAndBlocksSettingsOnAnAlreadyOpenScreen() async throws {
        let adult = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        let child = UserProfile(id: adult.id, name: "Kid", avatarEmoji: nil, hasPin: false, isChild: true)
        let fixture = try makeServerModel(lookupProfile: { _ in child })
        let model = fixture.model
        let binding = fixture.snapshot.binding
        DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(.init(binding: binding, noticeVersion: 1))
        DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(true)
        defer {
            DiagnosticsCoordinator.installBreadcrumbConsentContextForTests(nil)
            DiagnosticsCoordinator.installActiveProfileBreadcrumbEligibilityForTests(false)
        }

        await model.load(profile: adult)
        XCTAssertTrue(DiagnosticsCoordinator.isDiagnosticsCaptureEnabled)
        await model.setDestination(.selfHosted)
        XCTAssertNil(fixture.destinations.explicitChoice)
        XCTAssertFalse(model.shouldShowSettings)
        XCTAssertFalse(DiagnosticsCoordinator.isDiagnosticsCaptureEnabled)

        await model.load(profile: adult)
        await model.setDebugLogging(true)
        XCTAssertFalse(fixture.consent.debugLoggingEnabled)
        await model.load(profile: adult)
        await model.setConsentMode(.always)
        XCTAssertEqual(fixture.consent.record(for: binding, currentNoticeVersion: 1).mode, .ask)
        await model.load(profile: adult)
        model.prompt = DiagnosticsPrompt(reports: [])
        await model.sendPrompt(always: true)
        XCTAssertNil(model.prompt)
        XCTAssertEqual(fixture.consent.record(for: binding, currentNoticeVersion: 1).mode, .ask)
    }

    func testProfileSwitchDuringAdultLookupCannotConfirmDestination() async throws {
        let defaults = try accountDefaults(named: "diagnostics-switch-\(UUID())")
        let adult = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        let fixture = try makeServerModel(defaults: defaults, lookupProfile: { _ in
            defaults.set("kid", forKey: SharedStorage.profileIdKey)
            return adult
        })
        await fixture.model.load(profile: adult)
        await fixture.model.setDestination(.hosted)
        XCTAssertNil(fixture.destinations.explicitChoice)
        XCTAssertEqual(fixture.model.selectedDestination, .selfHosted)
    }

    func testNewOptOutWinsOverAnEarlierPendingConsentChange() async throws {
        let adult = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        var optOut: (() -> Void)?
        let fixture = try makeServerModel(lookupProfile: { _ in
            optOut?()
            return adult
        })
        let binding = fixture.snapshot.binding
        await fixture.model.load(profile: adult)
        let consent = fixture.consent
        optOut = { consent.setMode(.never, for: binding, noticeVersion: 1) }
        await fixture.model.setConsentMode(.always)
        XCTAssertEqual(consent.record(for: binding, currentNoticeVersion: 1).mode, .never)
    }

    func testOfflineAdultCanTurnOffButCannotGrantNewPermission() async throws {
        let fixture = try makeServerModel(lookupProfile: { _ in throw URLError(.notConnectedToInternet) })
        let model = fixture.model
        let binding = fixture.snapshot.binding
        await model.load(profile: UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false))
        await model.setDestination(.selfHosted)
        XCTAssertNil(fixture.destinations.explicitChoice)
        _ = try fixture.pending.save(manualCapture(binding: binding, profileID: "adult"))
        await model.setConsentMode(.never)
        XCTAssertTrue(fixture.pending.listReports().isEmpty)
        await model.setConsentMode(.always)
        XCTAssertEqual(fixture.consent.record(for: binding, currentNoticeVersion: 1).mode, .never)
    }

    func testAlwaysSkipsReportsWhenActiveProfileHasChanged() async throws {
        let fixture = try makeServerModel()
        let model = fixture.model
        fixture.destinations.select(.selfHosted)
        let previous = UserProfile(id: "adult", name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        let report = try fixture.pending.save(manualCapture(binding: fixture.snapshot.binding, profileID: previous.id))
        await model.load(profile: previous)
        XCTAssertEqual(model.pendingReports.map(\.id), [report.id])
        await model.setConsentMode(.always)
        XCTAssertEqual(model.consentMode, .always)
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
            lookupProfile: { id in UserProfile(id: id, name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false) },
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

    private func makeServerModel(
        defaults: SharedDefaults? = nil,
        lookupProfile: @escaping (String) async throws -> UserProfile? = { id in
            UserProfile(id: id, name: "Adult", avatarEmoji: nil, hasPin: false, isChild: false)
        }
    ) throws -> (
        model: DiagnosticsViewModel, snapshot: DiagnosticsStatusSnapshot, destinations: DiagnosticsDestinationStore,
        consent: DiagnosticsConsentStore, pending: PendingReportStore, eligibility: DiagnosticsProfileEligibilityStore
    ) {
        let name = "child-diagnostics-\(UUID())"
        let defaults = try defaults ?? accountDefaults(named: name)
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
            lookupProfile: lookupProfile,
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
