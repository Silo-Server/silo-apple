import AetherEngine
import Foundation

extension ExpectedVideoPresentation {
    /// The picture `version` puts on the display when the original file plays,
    /// from what the server already said about it. Nil when the server does
    /// not name both the range and the frame rate: a wrong guess costs a
    /// second mode switch, which is slower than not guessing.
    init?(_ version: FileVersion) {
        guard let track = version.videoTracks?.first,
              track.interlaced != true,
              let rate = track.frameRate.flatMap(Self.frameRate), rate > 0 else { return nil }
        let rangeClass = track.videoRangeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let namesDolbyVision = track.dolbyVision?.isEmpty == false || rangeClass.hasPrefix("dovi")
        if namesDolbyVision {
            // The server writes "Profile 8".
            let profile = track.dolbyVision?.split(separator: " ").last.flatMap { Int($0) }
            let compatibility: Int
            switch rangeClass {
            case "doviwithhdr10", "doviwithhdr10plus", "doviwithel", "doviwithelhdr10plus": compatibility = 1
            case "doviwithhlg": compatibility = 4
            case "doviwithsdr": compatibility = 2
            case "dovi": compatibility = 0
            default: return nil
            }
            self.init(format: .dolbyVision, frameRate: rate, dolbyVisionProfile: profile ?? (compatibility == 0 ? 5 : 8),
                      dolbyVisionCompatibilityID: compatibility)
            return
        }
        switch rangeClass {
        case "hdr10": self.init(format: .hdr10, frameRate: rate)
        case "hdr10plus": self.init(format: .hdr10Plus, frameRate: rate)
        case "hlg": self.init(format: .hlg, frameRate: rate)
        case "sdr": self.init(format: .sdr, frameRate: rate)
        default: return nil
        }
    }

    /// The server sends "23.976" or a fraction such as "24000/1001".
    static func frameRate(_ value: String) -> Double? {
        let parts = value.split(separator: "/").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        switch parts.count {
        case 1: return parts[0]
        case 2:
            guard let numerator = parts[0], let denominator = parts[1], denominator > 0 else { return nil }
            return numerator / denominator
        default: return nil
        }
    }
}
