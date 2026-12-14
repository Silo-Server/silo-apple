#if !os(tvOS)
import XCTest
@testable import Silo

final class SyncApprovalTests: XCTestCase {
    func testSavedAccountEnrollmentUsesSessionAccessBeforeProfileApproval() throws {
        // approve describes the selected profile, not the login's authority to enroll.
        try SyncSignIn.requireEnrollmentAccess(["manage": true, "approve": false, "sign_in_again": false])
        XCTAssertThrowsError(try SyncSignIn.requireEnrollmentAccess(["manage": false, "sign_in_again": true])) {
            XCTAssertEqual($0 as? SyncFailure, .sessionCannotManageKeys)
        }
        XCTAssertThrowsError(try SyncSignIn.requireEnrollmentAccess(["manage": false, "sign_in_again": false])) {
            XCTAssertEqual($0 as? SyncFailure, .server(403))
        }
        for invalid: SyncJSON in [[:], ["manage": 1, "sign_in_again": false], ["manage": false, "sign_in_again": "yes"]] {
            XCTAssertThrowsError(try SyncSignIn.requireEnrollmentAccess(invalid)) {
                XCTAssertEqual($0 as? SyncFailure, .malformed)
            }
        }
    }

    func testEnrollmentDistinguishesSessionDenialFromProfileVerification() {
        func failure(_ identifier: String, path: String = "/api/v2/auth/keys/enroll") -> SyncFailure {
            let body = #"{"type":"/problems/\#(identifier)","status":403,"title":"Refused","detail":"Test"}"#
            return SyncTransport.serverFailure(path: path, status: 403, bytes: Data(body.utf8))
        }
        XCTAssertEqual(failure("permission_denied"), .sessionCannotManageKeys)
        XCTAssertEqual(failure("profile_verification_required"), .profilePINRequired)
        XCTAssertEqual(failure("main_profile_required"), .primaryRequired)
        XCTAssertEqual(failure("origin_mismatch"), .identity)
        XCTAssertEqual(failure("not_permitted"), .providerDenied)
        XCTAssertEqual(failure("permission_denied", path: "/api/v2/profiles"), .server(403))
        XCTAssertEqual(SyncTransport.serverFailure(path: "/api/v2/auth/keys/enroll", status: 403, bytes: Data()), .server(403))
    }

    func testPendingDeviceIsBoundToRequestAndKey() throws {
        var row: SyncJSON = [
            "id": UUID().uuidString, "kid": Data(repeating: 1, count: 16).syncEncoded,
            "kind": "device", "status": "pending", "enrolled_by": "introduce",
            "name": "Tablet", "platform": "ios", "enrolled_at": "2026-12-13T14:11:23.787Z"
        ]
        let request = try SyncPendingSignIn(row)
        XCTAssertThrowsError(try SyncPendingSignIn.list(["items": [row, row]]))
        row["kid"] = Data(repeating: 2, count: 16).syncEncoded
        XCTAssertNotEqual(request, try SyncPendingSignIn(row))
        row["status"] = "active"
        XCTAssertThrowsError(try SyncPendingSignIn(row))
        row["status"] = "pending"
        row["kind"] = "app"
        XCTAssertThrowsError(try SyncPendingSignIn(row))
        row["kind"] = "device"
        row["id"] = "../devices"
        XCTAssertThrowsError(try SyncPendingSignIn(row))
    }

    @MainActor
    func testRecordProofBindsRawChallengeAndOnlyRetriesExplicitRefusal() async throws {
        let challenge = Data([0, 250, 251, 252])
        for hosted in [false, true] {
            let base = hosted ? SyncPlatform.hosted : "https://test.invalid"
            var calls = 0
            var proofs = 0
            let response = try await SyncStore.createRecord(at: base, challenge: challenge, body: ["record_id": "test"],
                attest: { hash in
                    proofs += 1
                    XCTAssertEqual(hash, challenge.syncHash)
                    return ["platform": "ios"]
                }, send: { body in
                    calls += 1
                    XCTAssertEqual(body["record_id"] as? String, "test")
                    guard let proof = body["app_check"] as? SyncJSON else { throw SyncFailure.appCheckRequired }
                    XCTAssertEqual(proof["platform"] as? String, "ios")
                    return ["version": 1]
                })
            XCTAssertEqual(response["version"] as? Int, 1)
            XCTAssertEqual(calls, hosted ? 1 : 2)
            XCTAssertEqual(proofs, 1)
        }

        for refused in [false, true] {
            do {
                _ = try await SyncStore.createRecord(at: "https://test.invalid", challenge: challenge, body: [:],
                    attest: { _ in XCTFail("Unexpected app proof"); return [:] },
                    send: { _ in
                        if refused { throw SyncFailure.server(403) }
                        return [:]
                    })
                XCTAssertFalse(refused)
            } catch SyncFailure.server(403) { XCTAssertTrue(refused) }
        }
    }
}
#endif
