#if DEBUG && (os(iOS) || os(tvOS))
import XCTest
@testable import Silo

/// `scripts/silo-app` reaches a Debug build through files, and names tracks the
/// way a person would.
@MainActor
final class AgentAutomationTests: XCTestCase {
    /// A copy to a device arrives in pieces, and a command may hold a password.
    func testCommandArrivingInPiecesRunsOnceAndLeavesNoFile() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var received: [AgentRequest] = []
        let mailbox = AgentMailbox(root: root) { request in
            received.append(request)
            return .success(["done": true])
        }
        try mailbox.start(about: [:])
        defer { mailbox.stop() }

        let file = root.appending(path: "in/one.json")
        let whole = #"{"command":"login","args":{"password":"secret"}}"#
        try Data(whole.prefix(20).utf8).write(to: file)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(received.isEmpty)

        try Data(whole.utf8).write(to: file)
        let reply = root.appending(path: "out/one.json")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: reply.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(received, [AgentRequest(command: "login", args: ["password": "secret"])])
        XCTAssertEqual(try JSONDecoder().decode(SettingJSONValue.self, from: Data(contentsOf: reply)),
                       ["ok": true, "result": ["done": true]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTrackSelectors() throws {
        let tracks = [
            AgentTrack(id: 2, language: "eng", title: "Signs", flags: ["forced"]),
            AgentTrack(id: 3, language: "eng", title: "Director's Commentary"),
            AgentTrack(id: 4, language: "en", title: "English"),
            AgentTrack(id: 5, language: "en", title: "English", flags: ["sdh"]),
            AgentTrack(id: 6, language: "jpn", title: nil, flags: ["forced"]),
            AgentTrack(id: nil, language: "ger", title: "Deutsch", flags: ["external"]),
        ]
        let expected: [(String, Int?)] = [
            ("4", 4), ("en", 4), ("ENG", 4), ("en:sdh", 5), ("en:forced", 2), ("commentary", 3), ("ja", 6), ("de", nil),
        ]
        for (selector, id) in expected {
            XCTAssertEqual(try AgentTrackSelector.track(selector, in: tracks).id, id, selector)
        }
        for selector in ["fr", "en:french", "9", ""] {
            XCTAssertThrowsError(try AgentTrackSelector.track(selector, in: tracks), selector)
        }
    }
}
#endif
