#if DEBUG && (os(iOS) || os(tvOS))
import Foundation

/// The playback commands an audiobook understands. It has its own player, so
/// they apply only while no video is open.
extension AgentCommands {
    private var book: AudioPlayerViewModel { root.audio.player }

    func playAudiobook(_ id: String, _ args: AgentArguments) async throws -> SettingJSONValue {
        // The same book may be playing already, which would look like success.
        if book.hasActiveSession { await root.audio.close() }
        // An error from an earlier book stays until the new start begins.
        let earlier = book.activeSessionGeneration
        root.audio.play(contentId: id, restart: args.flag("restart"), startPosition: args.double("at"))
        let limit = args.timeout(45)
        guard try await AgentAutomation.wait(limit, until: {
            guard book.activeSessionGeneration != earlier else { return false }
            return try audiobookPhase() == "playing" && book.context?.contentId == id
        }) else {
            throw AgentError("timeout", "The audiobook did not start within \(limit.components.seconds) seconds.")
        }
        return AgentState.audiobook(root.audio) ?? .null
    }

    func controlAudiobook(_ command: String, _ args: AgentArguments) async throws -> SettingJSONValue {
        switch command {
        case "pause":
            book.pause()
            try await expect("pause") { try audiobookPhase() == "paused" }
        case "resume":
            book.play()
            try await expect("play", within: 20) { try audiobookPhase() == "playing" }
        case "seek":
            let target = try args.requiredDouble("seconds")
            book.seek(to: target)
            try await expect("seek", within: 20) {
                try audiobookPhase() != "loading" && abs(book.currentTime - min(target, book.duration)) < 5
            }
        case "speed": book.setPlaybackRate(try args.requiredDouble("speed"))
        case "stop":
            await root.audio.close()
            return AgentState.snapshot(root, player: nil)
        default:
            throw AgentError("unsupported", "An audiobook is playing. It takes pause, resume, seek, speed and stop.")
        }
        return AgentState.audiobook(root.audio) ?? .null
    }

    /// The same words as `AgentState.phase` uses for video.
    func audiobookPhase() throws -> String {
        if let error = book.error { throw AgentError("playback_failed", error.message) }
        guard book.hasActiveSession || book.isLoading else { return "none" }
        if book.isLoading { return "loading" }
        return switch book.engineState {
        case .playing: "playing"
        case .ended: "ended"
        case .paused: "paused"
        default: "loading"
        }
    }
}
#endif
