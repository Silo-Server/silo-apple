#if DEBUG && (os(iOS) || os(tvOS))
import Foundation

/// One command from `scripts/silo-app`. The reply goes to a file of the same name.
struct AgentRequest: Decodable, Equatable {
    let command: String
    var args: [String: SettingJSONValue] = [:]

    private enum CodingKeys: String, CodingKey { case command, args }

    init(command: String, args: [String: SettingJSONValue] = [:]) {
        self.command = command
        self.args = args
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        command = try container.decode(String.self, forKey: .command)
        args = try container.decodeIfPresent([String: SettingJSONValue].self, forKey: .args) ?? [:]
    }
}

struct AgentError: Error, Equatable {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// Files in the app's own container, so a command needs no open port, no
/// local network prompt and no "Open in Silo?" dialog. Only a developer's
/// tools (`simctl`, `devicectl`) can write there. Debug builds only.
///
///     Library/Caches/SiloAgent/ready.json     written at launch
///     Library/Caches/SiloAgent/in/<id>.json   the script writes, the app removes
///     Library/Caches/SiloAgent/out/<id>.json  the app writes, the script reads
@MainActor
final class AgentMailbox {
    /// Raise when the script and the app can no longer understand each other.
    static let version = 1

    typealias Handler = @MainActor (AgentRequest) async -> Result<SettingJSONValue, AgentError>

    private let root: URL
    private let handler: Handler
    private var watcher: DispatchSourceFileSystemObject?
    private var retry: Task<Void, Never>?
    /// When each file that did not decode was first seen. A copy to a device
    /// is not atomic, so a new file gets a moment to arrive whole.
    private var incomplete: [String: ContinuousClock.Instant] = [:]
    private static let arrivalLimit = Duration.seconds(3)

    private var inbox: URL { root.appending(path: "in", directoryHint: .isDirectory) }
    private var outbox: URL { root.appending(path: "out", directoryHint: .isDirectory) }

    init(root: URL = .cachesDirectory.appending(path: "SiloAgent", directoryHint: .isDirectory), handler: @escaping Handler) {
        self.root = root
        self.handler = handler
    }

    func start(about: [String: SettingJSONValue]) throws {
        // Commands and replies of an earlier run mean nothing to this one.
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)

        let descriptor = open(inbox.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readInbox() }
        }
        watcher.setCancelHandler { close(descriptor) }
        watcher.resume()
        self.watcher = watcher

        var ready = about
        ready["protocol"] = .int(Self.version)
        ready["pid"] = .int(Int(getpid()))
        try write(.object(ready), to: root.appending(path: "ready.json"))
    }

    func stop() {
        watcher?.cancel()
        watcher = nil
        retry?.cancel()
    }

    private func readInbox() {
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            let id = file.deletingPathExtension().lastPathComponent
            let request: AgentRequest
            do {
                request = try JSONDecoder().decode(AgentRequest.self, from: Data(contentsOf: file))
            } catch {
                let firstSeen = incomplete[id] ?? .now
                incomplete[id] = firstSeen
                guard ContinuousClock.now - firstSeen > Self.arrivalLimit else { continue }
                finish(file, id: id)
                reply(.failure(AgentError("invalid_request", "The command file is not valid JSON.")), to: id)
                continue
            }
            // Removed before it runs: it may hold a password, and a second
            // event must not run it twice.
            finish(file, id: id)
            Task { reply(await handler(request), to: id) }
        }
        retry?.cancel()
        guard !incomplete.isEmpty else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.readInbox()
        }
    }

    private func finish(_ file: URL, id: String) {
        incomplete[id] = nil
        try? FileManager.default.removeItem(at: file)
    }

    private func reply(_ result: Result<SettingJSONValue, AgentError>, to id: String) {
        let body: SettingJSONValue = switch result {
        case .success(let value): ["ok": true, "result": value]
        case .failure(let error): ["ok": false, "error": ["code": .string(error.code), "message": .string(error.message)]]
        }
        try? write(body, to: outbox.appending(path: "\(id).json"))
    }

    private func write(_ value: SettingJSONValue, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Atomic, so the script never reads half a reply.
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}
#endif
