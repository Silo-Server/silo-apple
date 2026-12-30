import Foundation
import XCTest
@testable import Silo

/// Admin session commands for volume and tracks reach the player over the
/// control socket; these cover how their payloads are read.
final class PlaybackRealtimeCommandTests: XCTestCase {
    private func command(_ name: String, payload: String) throws -> PlaybackRealtimeCommandEnvelope {
        let json = """
        {"type":"command","command_id":"c1","session_id":"s1","name":"\(name)",
         "issued_by":{"kind":"admin"},"payload":\(payload)}
        """
        guard case .command(let command)? = parsePlaybackRealtimeInboundMessage(Data(json.utf8)) else {
            XCTFail("command did not decode")
            throw CancellationError()
        }
        return command
    }

    private func rejection(_ body: () throws -> Any) -> String? {
        do {
            _ = try body()
            return nil
        } catch let error as PlaybackRealtimeCommandExecutionError {
            return error.rejectionReason
        } catch {
            return "\(error)"
        }
    }

    func testTheHelloAdvertisesVolumeAndTrackCommands() throws {
        let data = try JSONEncoder().encode(makePlaybackRealtimeHello(sessionId: "s1"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let commands = try XCTUnwrap((object["capabilities"] as? [String: Any])?["commands"] as? [String])
        XCTAssertTrue(Set(["set_volume", "set_audio_track", "set_subtitle_track"]).isSubset(of: commands))
        XCTAssertFalse(commands.contains("play_media"))
    }

    func testSetVolumeReadsVolumeOrLevelAndClampsToTheUnitRange() throws {
        XCTAssertEqual(try command("set_volume", payload: #"{"volume":0.4}"#).requestedVolume(), 0.4)
        XCTAssertEqual(try command("set_volume", payload: #"{"level":0.25}"#).requestedVolume(), 0.25)
        XCTAssertEqual(try command("set_volume", payload: #"{"volume":3}"#).requestedVolume(), 1)
        XCTAssertEqual(try command("set_volume", payload: #"{"volume":-1}"#).requestedVolume(), 0)
        let missing = try command("set_volume", payload: #"{"volume":"loud"}"#)
        XCTAssertEqual(rejection { try missing.requestedVolume() }, "missing_volume")
    }

    func testSetAudioTrackReadsTheSessionIndexOrIndex() throws {
        XCTAssertEqual(try command("set_audio_track", payload: #"{"audio_track_index":2}"#).requestedAudioTrackIndex(), 2)
        XCTAssertEqual(try command("set_audio_track", payload: #"{"index":1}"#).requestedAudioTrackIndex(), 1)
        let negative = try command("set_audio_track", payload: #"{"audio_track_index":-1}"#)
        XCTAssertEqual(rejection { try negative.requestedAudioTrackIndex() }, "missing_track_index")
        let missing = try command("set_audio_track", payload: "{}")
        XCTAssertEqual(rejection { try missing.requestedAudioTrackIndex() }, "missing_track_index")
    }

    func testSetSubtitleTrackTreatsMinusOneAsOff() throws {
        XCTAssertEqual(
            try command("set_subtitle_track", payload: #"{"subtitle_track_index":3}"#).requestedSubtitleTarget(),
            .index(3)
        )
        XCTAssertEqual(try command("set_subtitle_track", payload: #"{"index":0}"#).requestedSubtitleTarget(), .index(0))
        XCTAssertEqual(
            try command("set_subtitle_track", payload: #"{"subtitle_track_index":-1}"#).requestedSubtitleTarget(),
            .off
        )
        let missing = try command("set_subtitle_track", payload: "{}")
        XCTAssertEqual(rejection { try missing.requestedSubtitleTarget() }, "missing_track_index")
    }
}
