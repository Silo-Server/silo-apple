import Darwin
import Foundation
import Network

struct SyncLANAddress: Equatable {
    let host: String
    let port: UInt16

    init?(_ input: String) {
        guard input.utf8.allSatisfy({ $0 < 128 }), let split = input.lastIndex(of: ":"),
              let number = UInt16(input[input.index(after: split)...]), number > 0,
              input[split...] == ":\(number)" else { return nil }
        port = number
        let name = input[..<split].lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") {
            let literal = String(name.dropFirst().dropLast())
            guard !literal.contains("%"), !literal.contains("."), let address = IPv6Address(literal),
                  let first = address.rawValue.first, first & 0xe0 == 0x20 || first & 0xfe == 0xfc,
                  String(describing: address) == literal else { return nil }
            host = literal
        } else {
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard name.count <= 253, let tail = labels.last, labels.allSatisfy({ label in
                (1...63).contains(label.count) && label.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }
            }) else { return nil }
            if tail.allSatisfy(\.isNumber) || (tail.hasPrefix("0x") && tail.dropFirst(2).allSatisfy(\.isHexDigit)) {
                guard labels.count == 4, labels.allSatisfy({ UInt8($0).map(String.init) == String($0) }) else { return nil }
            }
            host = name
        }
    }

    static func localHost() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return nil }
        defer { freeifaddrs(head) }
        var fallback: String?
        for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard String(cString: interface.ifa_name).hasPrefix("en"),
                  interface.ifa_flags & UInt32(IFF_UP) != 0, let address = interface.ifa_addr else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let host = String(cString: buffer)
            if Int32(address.pointee.sa_family) == AF_INET { return host }
            if SyncLANAddress("[\(host)]:1") != nil { fallback = "[\(host)]" }
        }
        return fallback
    }
}

/// A dedicated plaintext TCP connection. Only complete sealed frames cross it.
@MainActor
final class SyncLANSocket {
    enum Failure: Error { case disconnected }
    let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }
    deinit { connection.cancel() }

    func open() async throws {
        let states = AsyncStream<Bool>.makeStream()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: states.continuation.yield(true)
            case .failed, .cancelled: states.continuation.finish()
            default: break
            }
        }
        connection.start(queue: .main)
        for await _ in states.stream { return }
        throw Failure.disconnected
    }

    func deadline(_ seconds: Int) -> Task<Void, Never> {
        Task { [connection] in
            do { try await Task.sleep(for: .seconds(seconds)); connection.cancel() } catch {}
        }
    }

    func send(_ frame: Data) async throws {
        guard frame.count <= 16_384 else { throw SyncFailure.tooLarge }
        let bytes = Data.syncBE(UInt32(frame.count)) + frame
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                connection.send(content: bytes, completion: .contentProcessed { error in
                    if error != nil { c.resume(throwing: Failure.disconnected) }
                    else { c.resume() }
                })
            }
        } onCancel: { [connection] in connection.cancel() }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    guard error == nil, let data, data.count == count else {
                        c.resume(throwing: Failure.disconnected)
                        return
                    }
                    c.resume(returning: data)
                }
            }
        } onCancel: { [connection] in connection.cancel() }
    }

    func receive() async throws -> Data {
        let prefix = try await read(4)
        let size = Int(prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (72...16_384).contains(size) else { throw SyncFailure.malformed }
        return try await read(size)
    }
}

@MainActor
final class SyncLANListener {
    private let listener: NWListener
    private var sockets = [ObjectIdentifier: SyncLANSocket]()
    private var stopped = false
    var onFrame: ((SyncLANSocket, Data) -> Bool)?

    init() throws { listener = try NWListener(using: .tcp) }
    deinit { listener.cancel() }

    func start(host: String? = SyncLANAddress.localHost()) async -> String? {
        guard let host else { return nil }
        let ready = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port { ready.continuation.yield(port.rawValue) }
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped else { connection.cancel(); return }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
        let timer = Task {
            try await Task.sleep(for: .seconds(2))
            ready.continuation.finish()
        }
        defer { timer.cancel() }
        for await port in ready.stream { return "\(host):\(port)" }
        return nil
    }

    private func accept(_ connection: NWConnection) {
        let socket = SyncLANSocket(connection)
        sockets[ObjectIdentifier(socket)] = socket
        Task { [weak self] in
            let timer = socket.deadline(10)
            defer { timer.cancel(); self?.sockets[ObjectIdentifier(socket)] = nil }
            do {
                try await socket.open()
                let frame = try await socket.receive()
                if self?.onFrame?(socket, frame) != true { connection.cancel() }
            } catch { connection.cancel() }
        }
    }

    func stop(keeping winner: SyncLANSocket? = nil) {
        stopped = true
        listener.cancel()
        onFrame = nil
        for socket in sockets.values where socket !== winner { socket.connection.cancel() }
        sockets.removeAll()
    }
}
