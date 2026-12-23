#if os(iOS)
import Foundation
import Network
import OSLog

struct SiloControlTarget: Identifiable, Equatable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    let serverId: String
    let serverName: String?
    let protocolVersion: Int
    /// The TV's advertised "currently playing" flag (Bonjour TXT `playing`).
    /// False for TVs running an older build that doesn't advertise it.
    var isPlaying: Bool = false
    /// The deployment identity behind the TV's server (Bonjour TXT
    /// `serverIdentity`). Nil for older TVs or servers.
    var serverIdentity: String? = nil
    var transport: SiloControlTransport = .tls
    /// With `.sealed`, the ID of the Roku's current pairing key (TXT `kid`).
    var keyId: String? = nil
    /// The remote went there by itself, along with playback that moved. The
    /// viewer never chose this TV, so the phone does not sign it in. A real one
    /// is signed in already, or playback could not have moved there. Only
    /// picking it ends this.
    var isFollowed = false

    /// Keep the room name local to the picker, out of saved connection records.
    var pickerTitle: String {
        guard !transport.isRoku, name == "Apple TV",
              case let .service(instance, _, _, _) = endpoint else { return name }
        let room = instance.trimmingCharacters(in: .whitespacesAndNewlines)
        return room.isEmpty || room.hasPrefix("SiloCast-") ? name : room
    }

    var deviceLabel: String? { pickerTitle.hasPrefix(name) ? nil : name }

    /// Keep a short, stable distinction even if several TVs have the
    /// same room name. Extend the suffix only when the last four match.
    func distinguishingSuffix(in targets: [Self]) -> String? {
        let others = targets.filter { $0.pickerTitle == pickerTitle && $0.id != id }
        guard !others.isEmpty else { return nil }
        var length = 4
        while length < id.count && others.contains(where: { $0.id.suffix(length) == id.suffix(length) }) {
            length += 1
        }
        return String(id.suffix(length))
    }

    static func == (lhs: SiloControlTarget, rhs: SiloControlTarget) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.pickerTitle == rhs.pickerTitle
            && lhs.serverName == rhs.serverName && lhs.isPlaying == rhs.isPlaying
            && lhs.serverId == rhs.serverId && lhs.protocolVersion == rhs.protocolVersion
            && lhs.serverIdentity == rhs.serverIdentity
            && lhs.transport == rhs.transport && lhs.keyId == rhs.keyId
    }

    /// Whether this TV is signed in to the phone's active server, by
    /// registry origin or by verified deployment identity.
    @MainActor
    var targetsActiveServer: Bool {
        let active = ServerRegistry.shared.activeServer
        return ServerRegistry.serversMatch(
            serverId: serverId, verifiedServerId: serverIdentity,
            serverId: active?.id, verifiedServerId: active?.verifiedServerId
        )
    }
}

/// Browses `_silocast._tcp` (Apple and Android TVs) and
/// `_silocast-roku._tcp` (Rokus) for TVs the phone can control, and lists
/// them together.
///
/// Self-healing: a failed `NWBrowser` (for example after a post-suspension
/// network-stack reset) restarts itself until `stop()`, so the picker and the
/// auto-resume probe don't stay empty while TVs are advertising.
@MainActor
@Observable
final class SiloControlBrowser {
    private let changes = SiloControlChangeSignal()
    /// Set from outside only by tests.
    var found: [SiloControlTarget] = [] {
        didSet { changes.notify() }
    }

    /// The picker and resume probe share this browser until the app backgrounds.
    func playingTarget(id: String, transport: SiloControlTransport?, within timeout: Duration) async -> SiloControlTarget? {
        await target(within: timeout) { found in
            found.first {
                $0.id == id && $0.isPlaying && $0.targetsActiveServer &&
                $0.transport == (transport ?? .tls)
            }
        }
    }

    /// The first target `match` picks out of what is found within `timeout`.
    func target(within timeout: Duration, match: ([SiloControlTarget]) -> SiloControlTarget?) async -> SiloControlTarget? {
        start()
        let deadline = ContinuousClock.now + timeout
        while !Task.isCancelled && selfHeal.isActive {
            if let target = match(found) { return target }
            guard ContinuousClock.now < deadline else { break }
            await changes.nextChange(before: deadline)
        }
        return nil
    }
    private var browsers: [NWBrowser] = []
    private var foundByType: [String: [SiloControlTarget]] = [:]
    private nonisolated static let serviceTypes = [SiloControlProtocol.serviceType, SiloControlProtocol.rokuServiceType]
    private let selfHeal: BonjourSelfHeal
    private nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "control.browser"
    )

    init(selfHeal: BonjourSelfHeal = BonjourSelfHeal()) {
        self.selfHeal = selfHeal
    }

    func start() {
        guard browsers.isEmpty else { return }
        startBrowsers()
    }

    private func startBrowsers() {
        let gen = selfHeal.activate()
        browsers = Self.serviceTypes.map { type in
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: params)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor in
                    // A cancelled browser can still deliver results before
                    // the restart moves the generation on.
                    guard let self, self.selfHeal.isCurrent(gen), !self.browsers.isEmpty else { return }
                    self.foundByType[type] = results.compactMap { result in
                        guard case let .bonjour(txt) = result.metadata else { return nil }
                        return Self.makeTarget(txt: txt.dictionary, endpoint: result.endpoint, serviceType: type)
                    }
                    self.found = Self.merged(self.foundByType)
                }
            }
            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    self?.handleStateUpdate(state, generation: gen)
                }
            }
            browser.start(queue: .main)
            return browser
        }
    }

    /// Restarts discovery after a browser fails. Only `.failed` is terminal;
    /// `NWBrowser` recovers from `.waiting` on its own. Either type failing
    /// restarts both, so the two lists never fall out of step.
    func handleStateUpdate(_ state: NWBrowser.State, generation: Int) {
        guard selfHeal.isCurrent(generation), case .failed(let error) = state else { return }
        Self.logger.error("browser failed: \(String(describing: error), privacy: .public)")
        cancelBrowsers()
        selfHeal.scheduleRestart { [weak self] in
            guard let self, self.browsers.isEmpty else { return }
            self.startBrowsers()
        }
    }

    func stop() {
        selfHeal.deactivate()
        cancelBrowsers()
    }

    private func cancelBrowsers() {
        browsers.forEach { $0.cancel() }
        browsers = []
        foundByType = [:]
        found = []
    }

    /// The one TV that can be `device`, which just began to play. The server
    /// and Bonjour share only a name and platform, and TVs may share a name
    /// too, so a second candidate means no answer.
    nonisolated static func match(_ device: SiloRemoteDevice, in targets: [SiloControlTarget],
                                  leaving source: String? = nil) -> SiloControlTarget? {
        let candidates = targets.filter {
            $0.id != source && $0.isPlaying && ($0.name == device.name || $0.pickerTitle == device.name) &&
                $0.transport.isRoku == (device.platform == "roku")
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Every type's TVs in one list by name, each device once.
    nonisolated static func merged(_ byType: [String: [SiloControlTarget]]) -> [SiloControlTarget] {
        var seen = Set<String>()
        return serviceTypes
            .flatMap { byType[$0] ?? [] }
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.pickerTitle.localizedStandardCompare($1.pickerTitle) == .orderedAscending }
    }

    /// The target a TXT record describes. A Roku's transport comes from
    /// `sec`; one naming a level this build can't speak isn't listed.
    nonisolated static func makeTarget(txt: [String: String], endpoint: NWEndpoint, serviceType: String) -> SiloControlTarget? {
        guard let serverId = txt["server"], !serverId.isEmpty else { return nil }
        var transport = SiloControlTransport.tls
        var keyId: String?
        if serviceType == SiloControlProtocol.rokuServiceType {
            switch txt["sec"] ?? "plain" {
            case "plain":
                transport = .plain
            case "sealed":
                guard let kid = txt["kid"], !kid.isEmpty else { return nil }
                transport = .sealed
                keyId = kid.lowercased()
            default:
                return nil
            }
        }
        return SiloControlTarget(
            id: txt["id"] ?? "\(endpoint)",
            name: txt["name"] ?? (transport.isRoku ? "Roku" : "Silo TV"),
            endpoint: endpoint,
            serverId: serverId,
            serverName: txt["serverName"],
            protocolVersion: Int(txt["v"] ?? "1") ?? 1,
            isPlaying: txt["playing"] == "1",
            serverIdentity: ServerIdentity.usable(txt["serverIdentity"]),
            transport: transport,
            keyId: keyId
        )
    }
}
#endif
