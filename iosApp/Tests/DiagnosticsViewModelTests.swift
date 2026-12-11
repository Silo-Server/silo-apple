import XCTest
@testable import Silo

@MainActor
final class DiagnosticsViewModelTests: XCTestCase {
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
        store.select(.selfHosted)
        defaults.set("kid", forKey: SharedStorage.profileIdKey)
        XCTAssertEqual(store.selectedDestination, .selfHosted)
        defaults.set(try JSONEncoder().encode(second), forKey: SharedStorage.activeAccountKey)
        XCTAssertEqual(store.selectedDestination, .hosted)
        defaults.set(try JSONEncoder().encode(first), forKey: SharedStorage.activeAccountKey)
        XCTAssertEqual(store.selectedDestination, .selfHosted)
    }

    func testChildFollowsAdultDestinationAndConsent() async throws {
        let name = "child-diagnostics-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let destinations = DiagnosticsDestinationStore(defaults: defaults)
        let consent = DiagnosticsConsentStore(defaults: defaults, onNeverSelected: { _ in })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = PendingReportStore(rootDirectory: root)
        let coordinator = DiagnosticsCoordinator(
            consentStore: consent, destinationStore: destinations, pendingStore: pending
        )
        let snapshot = makeSnapshot(destination: .selfHosted, status: .available)
        let model = DiagnosticsViewModel(
            coordinator: coordinator, consentStore: consent, pendingStore: pending, destinationStore: destinations,
            statusRefresher: { _ in snapshot }
        )
        let child = UserProfile(id: "kid", name: "Kid", avatarEmoji: nil, hasPin: false, isChild: true)
        await model.load(profile: child)
        XCTAssertFalse(model.shouldShowSettings)
        destinations.select(.selfHosted)
        await model.load(profile: child)
        XCTAssertTrue(model.shouldShowSettings)
        XCTAssertFalse(model.canManageDiagnostics)
        XCTAssertFalse(model.allowsAlwaysSend)
        await model.setConsentMode(.always)
        XCTAssertEqual(model.consentMode, .ask)
        await model.setDestination(.hosted)
        XCTAssertEqual(destinations.selectedDestination, .selfHosted)
        consent.setMode(.never, for: snapshot.binding, noticeVersion: 1)
        await model.load(profile: child)
        XCTAssertFalse(model.shouldShowSettings)
    }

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
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suite.removePersistentDomain(forName: suiteName)
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let destinationStore = DiagnosticsDestinationStore(defaults: defaults)
        destinationStore.select(.hosted)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "DiagnosticsViewModel-shared-destination-\(UUID().uuidString)",
            isDirectory: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suiteName)
        }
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
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suite.removePersistentDomain(forName: suiteName)
        let defaults = SharedDefaults(suite: suite, standard: suite)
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
