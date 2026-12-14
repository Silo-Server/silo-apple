import Network
import XCTest
@testable import Silo

final class SyncLANTests: XCTestCase {
    func testAddressSpellings() {
        for host in ["0x7f.0.0.1", "server.1", "127.1", "abc.0x", "192.168.00.1", "[fe80::2]",
                     "[fd00:0::4]", "[::ffff:7f00:1]", "[fc00::5%en0]", "phone.", "ſerver"] {
            XCTAssertNil(SyncLANAddress(host + ":123"), host)
        }
        XCTAssertNil(SyncLANAddress("server:01"))
        XCTAssertNil(SyncLANAddress("server:65536"))
        XCTAssertEqual(SyncLANAddress("[FD12::20]:65535")?.host, "fd12::20")
        XCTAssertEqual(SyncLANAddress("MY_TV.local:1")?.host, "my_tv.local")
        XCTAssertEqual(SyncLANAddress("192.168.1.9:123")?.port, 123)
    }

    @MainActor func testRouteSelection() throws {
        let codec = try SyncFrame(key: .syncRandom(), salt: .syncRandom(16), label: "s2r")
        let nonce = try Data.syncRandom(16)
        let fields: SyncJSON = ["v": 2, "type": "select", "route": "qr", "ack": 0, "nonce": nonce.syncEncoded, "version": 2]
        let frame = try codec.seal(fields, number: 1)
        XCTAssertEqual(try SyncRelay.selection(frame, codec: codec, route: "qr"), nonce)
        XCTAssertThrowsError(try SyncRelay.selection(frame, codec: codec, route: "relay"))
        XCTAssertThrowsError(try SyncRelay.selection(codec.seal(fields, number: 2), codec: codec, route: "qr"))
    }

    func testFoundWire() throws {
        let select = PairingMessage.found(.init(seq: 1, ack: 1), .select)
        let bytes = try JSONEncoder().encode(select)
        XCTAssertEqual(try bytes.syncObject.syncString("route"), "found")
        XCTAssertEqual(try JSONDecoder().decode(PairingMessage.self, from: bytes), select)
        var buffer = SiloFrameBuffer()
        XCTAssertThrowsError(try buffer.append(Data.syncBE(UInt32(65_537)), limit: 65_536))
    }
}

extension SyncLANTests {
    @MainActor func testListenerRejectsExcessCandidatesAndReusesReleasedSlot() async throws {
        let listener = try SyncLANListener()
        defer { listener.stop() }
        let address = await listener.start(host: "127.0.0.1")
        let endpoint = try XCTUnwrap(SyncLANAddress(XCTUnwrap(address)))
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: endpoint.port))
        func client() -> SyncLANSocket {
            SyncLANSocket(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        }
        func waitForCount(_ count: Int) async throws {
            for _ in 0..<100 where listener.pendingCount != count {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(listener.pendingCount, count)
        }
        var clients = [SyncLANSocket]()
        defer { clients.forEach { $0.connection.cancel() } }
        for _ in 0..<SyncLANListener.maximumPending {
            let socket = client()
            clients.append(socket)
            try await socket.open()
        }
        try await waitForCount(clients.count)
        let extra = client()
        let timeout = extra.deadline(3)
        defer { timeout.cancel() }
        do {
            try await extra.open()
            _ = try await extra.receive()
            XCTFail("Excess connection received a frame")
        } catch SyncLANSocket.Failure.disconnected {}
        XCTAssertEqual(listener.pendingCount, clients.count)
        clients.removeLast().connection.cancel()
        try await waitForCount(clients.count)
        let replacement = client()
        clients.append(replacement)
        try await replacement.open()
        try await waitForCount(clients.count)
    }

    @MainActor func testRelaySelectionRetriesTransientReadAtSameCursorAndStopsOnTerminalError() async throws {
        var cursors = [String]()
        var response: SyncJSON = [:]
        let receiver = try SyncRelay { _, headers in
            cursors.append(headers["Pair-After"] ?? "")
            if cursors.count == 1 { throw URLError(.networkConnectionLost) }
            return response
        }
        let nonce = try Data.syncRandom(16)
        let frame = SyncFrame(key: receiver.key, salt: receiver.id, label: "s2r")
        let fields: SyncJSON = ["v": 2, "type": "select", "route": "relay", "ack": 0, "nonce": nonce.syncEncoded, "version": 2]
        let bytes = try frame.seal(fields, number: 1)
        response = ["frames": [["position": 1, "frame": bytes.syncEncoded] as SyncJSON]]
        let selected = try await receiver.acceptSelection()
        XCTAssertEqual(selected, nonce)
        XCTAssertEqual(cursors, ["0", "0"])
        var reads = 0
        let closed = try SyncRelay { _, _ in
            reads += 1
            throw SyncFailure.server(410)
        }
        do {
            _ = try await closed.acceptSelection()
            XCTFail("Closed relay accepted selection")
        } catch SyncFailure.server(410) {}
        XCTAssertEqual(reads, 1)
    }

    @MainActor func testLostHelloAfterLANSelectionRequiresNewCode() async throws {
        let listener = try SyncLANListener()
        defer { listener.stop() }
        let address = await listener.start(host: "127.0.0.1")
        let key = try Data.syncRandom()
        let id = try Data.syncRandom(16)
        let link = try SyncRelay.prefix + id.syncEncoded + "." + key.syncEncoded + "." + XCTUnwrap(address)
        let phone = try SyncRelay(scanned: link)
        let codec = SyncFrame(key: key, salt: id, label: "s2r")
        var accepted = false
        listener.onFrame = { socket, frame in
            accepted = (try? SyncRelay.selection(frame, codec: codec, route: "qr")) != nil
            socket.connection.cancel()
            return true
        }
        do {
            _ = try await phone.select("device")
            XCTFail("A lost hello cannot complete pairing")
        } catch SyncFailure.pairExpired {}
        XCTAssertTrue(accepted)
    }

    @MainActor func testLoopbackSealedSelectAndDone() async throws {
        let listener = try SyncLANListener()
        defer { listener.stop() }
        let address = await listener.start(host: "127.0.0.1")
        let key = try Data.syncRandom()
        let id = try Data.syncRandom(16)
        let link = try SyncRelay.prefix + id.syncEncoded + "." + key.syncEncoded + "." + XCTUnwrap(address)
        let phone = try SyncRelay(scanned: link)
        let fromPhone = SyncFrame(key: key, salt: id, label: "s2r")
        let toPhone = SyncFrame(key: key, salt: id, label: "r2s")
        var receiver: Task<Void, Error>?
        listener.onFrame = { socket, frame in
            guard let nonce = try? SyncRelay.selection(frame, codec: fromPhone, route: "qr") else { return false }
            receiver = Task {
                let watchdog = socket.deadline(5)
                defer { watchdog.cancel() }
                let fields: SyncJSON = ["v": 2, "type": "hello", "selectNonce": nonce.syncEncoded,
                                        "ack": 1, "intent": "device", "supportedVersions": [2]]
                try await socket.send(toPhone.seal(fields, number: 1))
                let (seq, done) = try fromPhone.open(await socket.receive())
                XCTAssertEqual(seq, 2)
                XCTAssertEqual(done["type"] as? String, "done")
                XCTAssertNil(done["seq"])
                XCTAssertEqual(try done.syncNumber("ack"), 1)
                try await socket.send(toPhone.seal(["type": "done", "v": 2, "ack": 2], number: 2))
            }
            return true
        }
        _ = try await phone.select("device")
        try await phone.finish()
        let reply = try XCTUnwrap(receiver)
        try await reply.value
    }
}
