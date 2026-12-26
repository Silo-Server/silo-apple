import Foundation

/// Profile-scoped display choice for advisory ages on item detail.
///
/// The server sends advisory metadata independently of this setting. Matching
/// the web client, Apple first verifies that the connected settings contract
/// supports `catalog.show_advisory_age`, then resolves the active profile's
/// effective value. A missing setting or an older server fails closed.
///
/// The Apple app does not subscribe to settings change events, so a change
/// made on another device arrives at the next read: opening Settings, or the
/// first detail page after the app returns to the foreground.
@MainActor
final class AdvisoryAgePreferenceStore: ObservableObject {
    static let shared = AdvisoryAgePreferenceStore()

    @Published private(set) var showsAdvisoryAge = false
    /// A failed refresh keeps the last confirmed value visible for this profile.
    private enum Access { case hidden, readOnly, editable }
    @Published private var access: Access = .hidden
    var isSupported: Bool {
        access != .hidden || (self === Self.shared && SessionConfiguration.shared.layout.advisorySettings == true)
    }
    var canEdit: Bool { access == .editable && !isSaving && owner == requestIdentity() }
    @Published private(set) var isSaving = false
    /// Why the last save failed, until the next one starts.
    @Published private var writeFailure: SettingsAPIError?
    /// Built when it is read, so it and the switch's name in it follow a
    /// language change.
    var writeError: LocalizedStringResource? { writeFailure.map(Self.writeFailureMessage(for:)) }

    private let transport: ProfileScopedSettingTransport
    private let requestIdentity: @MainActor () -> HTTPRequestIdentity?
    private var owner: HTTPRequestIdentity?
    private var hasHydrated = false
    private var hydrationTask: Task<Void, Never>?
    private var generation: UInt = 0
    private var localMutationRevision: UInt = 0
    /// Bumped by ``markStale()`` so a read already in flight can still show
    /// its answer without counting as the fresh read that was asked for.
    private var staleMarks: UInt = 0
    /// The ``staleMarks`` value the in-flight read started under.
    private var hydrationStaleMark: UInt = 0
    /// The last value the server confirmed; a failed write rolls back to it.
    private var confirmedValue = false

    init(
        transport: ProfileScopedSettingTransport = SiloSettingTransport(),
        requestIdentity: @escaping @MainActor () -> HTTPRequestIdentity? =
            HTTPRequestIdentity.activeProfile
    ) {
        self.transport = transport
        self.requestIdentity = requestIdentity
    }

    func hydrateIfNeeded() async {
        guard !hasHydrated || owner != requestIdentity() else { return }
        await refresh()
    }

    /// Lets the next ``hydrateIfNeeded()`` read again while keeping the last
    /// answer on screen. Called when the app returns to the foreground.
    func markStale() {
        staleMarks &+= 1
        hasHydrated = false
    }

    private var remoteRevision: UInt = 0

    func invalidateRead() {
        remoteRevision &+= 1
        markStale()
    }

    func refresh() async {
        let identity = requestIdentity()
        if owner != nil && owner != identity { clear() }
        guard let identity else { return }
        owner = identity
        let currentGeneration = generation

        // Join a read in flight, and read again once it finishes if the value
        // was marked stale before or while it ran.
        while let hydrationTask {
            let taskStaleMark = hydrationStaleMark
            await hydrationTask.value
            guard taskStaleMark != staleMarks,
                  canApply(generation: currentGeneration, identity: identity) else { return }
        }

        let mutationRevision = localMutationRevision
        let staleMark = staleMarks
        let revision = remoteRevision
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == currentGeneration {
                    self.hydrationTask = nil
                }
            }

            let capabilities = await self.transport.contractCapabilities(requestIdentity: identity)
            guard self.remoteRevision == revision, self.canApply(generation: currentGeneration, identity: identity) else { return }

            let value: Bool?
            switch capabilities {
            case .available(let contract) where contract.supports(.catalogShowAdvisoryAge):
                let response = try? await self.transport.effectiveValues(
                    keys: [.catalogShowAdvisoryAge], requestIdentity: identity
                )
                value = response?.value(for: .catalogShowAdvisoryAge)?.value.boolValue
            case .available, .serverUpgradeRequired:
                guard self.localMutationRevision == mutationRevision else { return }
                if self === Self.shared { SessionConfiguration.shared.record { $0.advisorySettings = false } }
                self.access = .hidden
                self.showsAdvisoryAge = false
                self.confirmedValue = false
                self.hasHydrated = self.staleMarks == staleMark
                return
            case .unavailable, .failed:
                value = nil
            }

            // A write that succeeded while this read ran is newer than its answer.
            guard self.remoteRevision == revision, self.canApply(generation: currentGeneration, identity: identity),
                  self.localMutationRevision == mutationRevision else { return }
            guard let value else {
                if self.isSupported { self.access = .readOnly }
                self.hasHydrated = false
                return
            }
            if self === Self.shared { SessionConfiguration.shared.record { $0.advisorySettings = true } }
            self.confirmedValue = value
            self.access = .editable
            self.hasHydrated = self.staleMarks == staleMark
            // A pending save keeps showing its choice and rolls back to this value on failure.
            if !self.isSaving {
                self.showsAdvisoryAge = value
            }
        }
        hydrationTask = task
        hydrationStaleMark = staleMark
        await task.value
    }

    /// Shows the choice at once and saves it at profile scope. A failed save
    /// rolls back to the last confirmed value and sets ``writeError``.
    func setShowsAdvisoryAge(_ enabled: Bool) async {
        guard canEdit, let identity = owner else { return }
        let currentGeneration = generation
        writeFailure = nil
        showsAdvisoryAge = enabled
        isSaving = true
        defer {
            if generation == currentGeneration {
                isSaving = false
            }
        }
        do {
            try await transport.putProfileValue(
                key: .catalogShowAdvisoryAge, value: .bool(enabled), requestIdentity: identity
            )
            guard canApply(generation: currentGeneration, identity: identity) else { return }
            localMutationRevision &+= 1
            confirmedValue = enabled
            hasHydrated = access == .editable
        } catch {
            guard canApply(generation: currentGeneration, identity: identity) else { return }
            showsAdvisoryAge = confirmedValue
            writeFailure = SettingsAPIError.from(error)
            // A save that timed out may still have landed; the next read
            // reconciles it.
            markStale()
        }
    }

    func clear() {
        generation &+= 1
        hydrationTask?.cancel()
        hydrationTask = nil
        showsAdvisoryAge = false
        confirmedValue = false
        access = .hidden
        owner = nil
        isSaving = false
        writeFailure = nil
        hasHydrated = false
    }

    private func canApply(generation: UInt, identity: HTTPRequestIdentity) -> Bool {
        !Task.isCancelled && self.generation == generation && requestIdentity() == identity
    }

    private static func writeFailureMessage(for failure: SettingsAPIError) -> LocalizedStringResource {
        let setting = AppLanguage.string(.settingsGeneralShowAdvisoryAge)
        switch failure {
        case .transport:
            return .settingsAdvisoryAgeSaveConnection(setting)
        case .serverUpgradeRequired, .unknownSetting:
            return .settingsAdvisoryAgeSaveUnsupported(setting)
        default:
            return .settingsAdvisoryAgeSaveRejected(setting)
        }
    }
}
