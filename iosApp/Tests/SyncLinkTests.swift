#if !os(tvOS)
import XCTest
import zlib
@testable import Silo

/// Combined cases from silo-sync vectors/v2/links.json and typed-addresses.json.
final class SyncLinkTests: XCTestCase {
    private func vectors() throws -> [SyncJSON] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "SyncLinkVectors", withExtension: "json.gz"))
        let file = try XCTUnwrap(gzopen(url.path, "rb"))
        defer { gzclose(file) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { gzread(file, $0.baseAddress, UInt32($0.count)) }
            guard count >= 0 else { throw SyncFailure.malformed }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(Int(count)))
        }
        return try data.syncObject.syncObjects("cases")
    }

    @MainActor func testLinksAndAddresses() throws {
        let rows = try vectors()
        XCTAssertEqual(rows.count, 301)
        // JSONSerialization on Darwin discards a leading BOM even in
        // JSON escapes. Each input/string field is packed as "!" + text.
        let inputs = try rows.map { row -> String in
            let source = try row.syncString("source")
            XCTAssertEqual(source.first, "!")
            return String(source.dropFirst())
        }
        XCTAssertEqual(inputs.filter { $0.unicodeScalars.first == "\u{FEFF}" }.count, 2)
        for (row, input) in zip(rows, inputs) {
            let name = try row.syncString("name")
            let kind = try row.syncString("type")
            let valid = row["valid"] as? Bool == true
            do {
                switch kind {
                case "typed-address":
                    let value = try SyncWireAddress.typed(input)
                    XCTAssertEqual(value, row["address"] as? String, name)
                case "origin":
                    let value = try SyncWireAddress(input).origin
                    XCTAssertEqual(value, row["origin"] as? String, name)
                case "server-address":
                    let value = try SyncWireAddress(input).serverAddress()
                    XCTAssertEqual(value, row["address"] as? String, name)
                    XCTAssertEqual(try SyncTransport(serverAddress: value).base, value, name)
                case "join-link", "scan-code":
                    let parsed = try kind == "scan-code" ? SyncJoin(scan: input) : SyncJoin(input)
                    XCTAssertEqual(parsed.address, row["address"] as? String, name)
                    XCTAssertEqual(parsed.code, row["app_code"] as? String, name)
                case "pairing-qr":
                    let parsed = try SyncRelay(scanned: input)
                    XCTAssertEqual(parsed.id.syncEncoded, row["session_id"] as? String, name)
                    XCTAssertEqual(parsed.key.syncEncoded, row["key"] as? String, name)
                    let lan = parsed.address.map { item in
                        let host = item.host.contains(":") ? "[\(item.host)]" : item.host
                        return "\(host):\(item.port)"
                    } ?? ""
                    XCTAssertEqual(lan, row["lan"] as? String, name)
                case "allow-link":
                    let expected = row["request"] as? SyncJSON
                    let relay = expected?["relay"] as? SyncJSON
                    let services = SyncServices(store: SyncPlatform.hosted,
                        relay: relay?["url"] as? String ?? "https://pair.siloserver.org",
                        page: row["page_origin"] as? String ?? "")
                    let grant = try SyncGrantRequest(input, services: services)
                    let scanned = try SyncPairingView.appRequest(input, expected: nil, services: services)
                    XCTAssertEqual(scanned?.name, grant.name, name)
                    for purpose in [SyncPairIntent.tv, .device, .page] {
                        XCTAssertNil(try SyncPairingView.appRequest(input, expected: purpose, services: services), name)
                    }
                    XCTAssertEqual(grant.name, expected?["name"] as? String, name)
                    XCTAssertEqual(grant.callback?.absoluteString, expected?["return"] as? String, name)
                    XCTAssertEqual(grant.viaRelay, relay != nil, name)
                    XCTAssertEqual(grant.keys.map(\.syncEncoded), [expected?["key"] as? String ?? ""] +
                                   (expected?["keys"] as? [String] ?? []), name)
                    if let relay {
                        let code = try SyncRelay(scanned: XCTUnwrap(grant.relay))
                        XCTAssertEqual(code.id.syncEncoded, relay["session"] as? String, name)
                        XCTAssertEqual(code.key.syncEncoded, relay["key"] as? String, name)
                    }
                default: XCTFail(kind)
                }
                XCTAssertTrue(valid, name)
            } catch {
                XCTAssertFalse(valid, "\(name) failed: \(error)")
            }
        }
    }
}
#endif
