import XCTest
import zlib
@testable import Silo

final class SyncMergeTests: XCTestCase {
    private func vectors(_ resource: String = "SyncMergeVectors") throws -> [SyncJSON] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: resource, withExtension: "json.gz"))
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

    private func read(_ vector: SyncJSON, _ key: String) throws -> SyncJSON {
        try SyncMerge.decode(Data(vector.syncString(key).utf8))
    }

    private func check(_ actual: SyncJSON, _ vector: SyncJSON, _ key: String, _ name: String) throws {
        let expected = try Data(vector.syncString(key).utf8).syncObject
        let differences = try Set(expected.keys).union(actual.keys).filter { field in
            let left: SyncJSON = [field: actual[field] ?? NSNull()]
            let right: SyncJSON = [field: expected[field] ?? NSNull()]
            return try left.syncData != right.syncData
        }
        XCTAssertTrue(differences.isEmpty && Set(expected.keys) == Set(actual.keys), "\(name) \(key) \(differences)")
    }

    func testSharedListValidity() throws {
        // The raw list text matters here. Reencoding a fixture would collapse
        // duplicate keys and discard invalid numbers before intake sees them.
        enum Intake { case writable, readOnly, invalid }
        let cases = try vectors("SyncListValidityVectors")
        XCTAssertEqual(cases.count, 152)
        for vector in cases {
            let name = try vector.syncString("name")
            let valid = try XCTUnwrap(vector["valid"] as? Bool, name)
            let expected: Intake = !valid ? .invalid : vector["read_only"] as? Bool == true ? .readOnly : .writable
            let data = Data(try vector.syncString("list").utf8)
            let actual: Intake
            do {
                _ = try SyncMerge.decode(data)
                actual = .writable
            } catch SyncFailure.unsupported {
                actual = .readOnly
            } catch {
                actual = .invalid
            }
            XCTAssertEqual(actual, expected, name)
        }
    }

    func testSharedTwoCopyVectors() throws {
        let cases = try vectors().filter { $0.mergeText("type") == "list-merge" }
        XCTAssertEqual(cases.count, 485)
        for v in cases {
            let name = v.mergeText("name")
            func merge() throws -> SyncJSON {
                try SyncMerge.combine(local: read(v, "mine"), remote: read(v, "theirs"))
            }
            if v["valid"] as? Bool == true {
                do { try check(merge(), v, "merged", name) }
                catch { XCTFail("\(name) failed to merge") }
            } else {
                XCTAssertThrowsError(try merge(), name) { error in
                    switch v.mergeText("error") {
                    case "read_only": XCTAssertEqual(error as? SyncFailure, .unsupported, name)
                    case "tls_pin_mismatch", "wrap_secret_differs": XCTAssertEqual(error as? SyncFailure, .identity, name)
                    default: break
                    }
                }
            }
        }
    }

    func testSharedThreeCopyRemovalsAndRejoins() throws {
        let cases = try vectors().filter { ["list-merge-three", "list-merge-converge"].contains($0.mergeText("type")) }
        XCTAssertEqual(cases.count, 65)
        let merge = SyncMerge.combine
        for v in cases {
            let name = v.mergeText("name")
            let a = try read(v, "a"), b = try read(v, "b"), c = try read(v, "c")
            let first = try merge(merge(a, b), c)
            let second = try merge(a, merge(b, c))
            let third = try merge(merge(a, c), b)
            try check(first, v, "ab_c", name)
            try check(second, v, "a_bc", name)
            try check(third, v, "ac_b", name)
            if v["converged"] != nil { try check(merge(merge(first, second), third), v, "converged", name) }
        }
    }

    func testSharedGroupingsPreserveRemovalHistory() throws {
        let cases = try vectors().filter { $0.mergeText("type") == "list-merge-groupings" }
        XCTAssertEqual(cases.count, 51)
        for v in cases {
            let name = v.mergeText("name")
            let inputs = try v.mergeStrings("lists").map { try SyncMerge.decode(Data($0.utf8)) }
            func merge(_ shape: Any) throws -> SyncJSON {
                if let i = shape as? Int, inputs.indices.contains(i) { return inputs[i] }
                guard let pair = shape as? [Any], pair.count == 2 else { throw SyncFailure.malformed }
                return try SyncMerge.combine(local: merge(pair[0]), remote: merge(pair[1]))
            }
            var converged: SyncJSON?
            for group in try v.syncObjects("groupings") {
                let merged = try merge(XCTUnwrap(group["shape"]))
                try check(merged, group, "merged", name)
                converged = try SyncMerge.combine(local: converged ?? merged, remote: merged)
            }
            try check(XCTUnwrap(converged), v, "converged", name)
        }
    }

    func testOfflineImportCarriesAccountChoicesWithoutDeviceAccess() throws {
        let vector = try XCTUnwrap(vectors().first)
        var local = try read(vector, "mine")
        var remote = try read(vector, "theirs")
        local["wrap_secret"] = Data(repeating: 5, count: 32).syncEncoded
        local["devices"] = [["id": "old"]]
        local["apps"] = [["id": "old"]]
        local["openers"] = [["type": "app-key", "id": "old"]]
        remote["devices"] = [["id": "new"]]
        remote["openers"] = [SyncJSON]()
        remote["apps"] = [SyncJSON]()
        let account: SyncJSON = ["account_id": "local", "uses_profiles": false, "profile_selection": ["one"]]
        local["servers"] = [["server_id": "local", "addresses": [SyncJSON](), "accounts": [account]] as SyncJSON]
        let result = try SyncMerge.importLocal(local: local, remote: remote)
        XCTAssertEqual(result.mergeRows("devices").map { $0.mergeText("id") }, ["new"])
        XCTAssertTrue(result.mergeRows("openers").isEmpty && result.mergeRows("apps").isEmpty)
        let server = try XCTUnwrap(result.mergeRows("servers").first { $0.mergeText("server_id") == "local" })
        let entry = try XCTUnwrap(server.mergeRows("accounts").first)
        XCTAssertEqual(entry["uses_profiles"] as? Bool, false)
        XCTAssertEqual(entry.mergeStrings("profile_selection"), ["one"])
    }
}

extension SyncMergeTests {
    func testAccountCreationAcrossAllJoinAndRemovalOrders() throws {
        let v = try XCTUnwrap(vectors().first { $0.mergeText("type") == "list-merge-space" })
        let space = v.mergeMap("space")
        let base = try read(space, "base")
        let server = try XCTUnwrap(base.mergeRows("servers").first)
        let id = try space.syncString("account_id")
        let joins = space.mergeStrings("added_at")
        let times = try XCTUnwrap(space["values"] as? [Any]).map { $0 as? String }
        let removals = try XCTUnwrap(space["removals"] as? [Any])
        let expected = v.mergeStrings("outcomes")

        // Intern identical intermediate lists so the 4,960 triples exercise
        // each distinct merge once, including list versions in the cache key.
        var states = [SyncJSON]()
        var indices = [Data: Int]()
        var cache = [Int: [Int: Int]]()
        func intern(_ list: SyncJSON) throws -> Int {
            let key = try list.syncData
            if let i = indices[key] { return i }
            indices[key] = states.count
            states.append(list)
            return states.count - 1
        }
        func merge(_ a: Int, _ b: Int) throws -> Int {
            if let hit = cache[a]?[b] { return hit }
            let i = try intern(SyncMerge.combine(local: states[a], remote: states[b]))
            cache[a, default: [:]][b] = i
            return i
        }
        var inputs = [Int]()
        var options = [[SyncJSON]()]
        for join in joins {
            for time in times {
                var account: SyncJSON = ["account_id": id, "added_at": join]
                account["account_created_at"] = time
                options.append([account])
            }
        }
        for removal in removals {
            for accounts in options {
                var list = base, row = server, removed = base.mergeMap("removed")
                row["accounts"] = accounts
                list["servers"] = [row]
                if let at = removal as? String {
                    removed["accounts"] = [["id": space.mergeText("server_id") + "/" + id, "at": at]]
                    list["removed"] = removed
                }
                let i = try intern(list)
                inputs.append(try merge(i, i))
            }
        }
        var outcomes = [String]()
        for i in inputs.indices {
            for j in i..<inputs.count {
                for k in j..<inputs.count {
                    let a = inputs[i], b = inputs[j], c = inputs[k]
                    let orders = try [merge(merge(a, b), c), merge(merge(a, c), b),
                                      merge(merge(b, c), a), merge(c, merge(b, a))]
                    let rows = orders.map { states[$0].mergeRows("servers").first?.mergeRows("accounts").first }
                    let results = rows.map { account -> String in
                        guard let account else { return "absent" }
                        let join = joins.firstIndex(of: account.mergeText("added_at")) ?? -1
                        let time = times.firstIndex(of: account["account_created_at"] as? String) ?? -1
                        return String(join) + "/" + String(time)
                    }
                    XCTAssertEqual(Set(results).count, 1)
                    outcomes.append(results[0])
                }
            }
        }
        XCTAssertEqual(outcomes.count, 4960)
        XCTAssertTrue(outcomes == expected)
    }
}
