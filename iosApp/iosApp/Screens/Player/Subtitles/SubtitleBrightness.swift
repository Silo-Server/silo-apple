import AetherEngine
import Foundation

/// Dynamic range bucket used to pick the active subtitle brightness.
/// HDR10, HDR10+, and HLG share the `hdr` bucket; Dolby Vision has its own.
enum SubtitleDynamicRange: String, CaseIterable, Hashable, Identifiable, Sendable {
    case sdr
    case hdr
    case dolbyVision

    var id: String { rawValue }

    var shortLabelResource: LocalizedStringResource {
        switch self {
        case .sdr: return .playerSubtitlesBrightnessSdr
        case .hdr: return .playerSubtitlesBrightnessHdr
        case .dolbyVision: return .playerSubtitlesBrightnessDolbyVision
        }
    }

    var shortLabel: String { AppLanguage.string(shortLabelResource) }

    var settingsLabelResource: LocalizedStringResource {
        switch self {
        case .sdr: return .settingsSubtitlesBrightnessSdr
        case .hdr: return .settingsSubtitlesBrightnessHdr
        case .dolbyVision: return .settingsSubtitlesBrightnessDolbyVision
        }
    }

    /// Maps an Aether output format onto the three subtitle brightness buckets.
    static func from(videoFormat: VideoFormat) -> SubtitleDynamicRange {
        switch videoFormat {
        case .sdr:
            return .sdr
        case .hdr10, .hdr10Plus, .hlg:
            return .hdr
        case .dolbyVision:
            return .dolbyVision
        }
    }

    /// Maps a Playback V3 plan dynamic-range token (`sdr`, `hdr10`, `hdr10_plus`,
    /// `hlg`, `dolby_vision`) onto the three subtitle brightness buckets.
    static func from(plannedDynamicRange value: String?) -> SubtitleDynamicRange? {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        switch normalized {
        case "sdr":
            return .sdr
        case "hdr10", "hdr10_plus", "hdr10+", "hlg":
            return .hdr
        case "dolby_vision", "dv":
            return .dolbyVision
        default:
            return nil
        }
    }

    private var tierRank: Int {
        switch self {
        case .sdr: return 0
        case .hdr: return 1
        case .dolbyVision: return 2
        }
    }

    /// Resolves the active dynamic range for subtitle dimming from Aether's
    /// route-driven state, capped by the negotiated plan's output range when
    /// the server downgraded the stream's dynamic range.
    ///
    /// Note on tvOS forced HDMI mode: when Match Dynamic Range is off, tvOS
    /// does not report the display's active HDMI range to apps. SDR content on
    /// a forced-HDR/DV Apple TV stays `.sdr`, and HDR/DV content on an
    /// SDR-locked Apple TV connected to an HDR display may publish
    /// `.unconfirmedSent(...)` and apply HDR/DV brightness.
    static func resolve(
        engineState: VideoDynamicRangeState,
        plannedSourceDynamicRange: String?,
        plannedOutputDynamicRange: String?
    ) -> SubtitleDynamicRange {
        let engineRange = from(videoFormat: engineState.videoFormat)
        if let source = plannedSourceDynamicRange?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let output = plannedOutputDynamicRange?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !source.isEmpty, !output.isEmpty, source != output,
           let planned = from(plannedDynamicRange: output),
           planned.tierRank < engineRange.tierRank {
            return planned
        }
        return engineRange
    }
}

/// Per-dynamic-range subtitle luminance scaling (10–100%), synced via
/// `playback.subtitle_brightness`.
///
/// Brightness scales RGB channels in sRGB UI compositing space while preserving
/// alpha opacity, so lowering brightness dims subtitles without letting bright
/// HDR video bleed through glyphs.
struct SubtitleBrightness: Codable, Equatable, Sendable {
    static let minPercent = 10
    static let maxPercent = 100
    static let lowLegibilityThreshold = 30

    var sdr: Int
    var hdr: Int
    var dolbyVision: Int

    static let `default` = SubtitleBrightness(sdr: 100, hdr: 100, dolbyVision: 100)

    init(sdr: Int = 100, hdr: Int = 100, dolbyVision: Int = 100) {
        self.sdr = Self.clamp(sdr)
        self.hdr = Self.clamp(hdr)
        self.dolbyVision = Self.clamp(dolbyVision)
    }

    private enum CodingKeys: String, CodingKey {
        case sdr
        case hdr
        case dolbyVision
    }

    /// Sparse server payloads such as `{"hdr": 70}` merge missing ranges over 100.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sdr = Self.clamp(try container.decodeIfPresent(Int.self, forKey: .sdr) ?? Self.maxPercent)
        hdr = Self.clamp(try container.decodeIfPresent(Int.self, forKey: .hdr) ?? Self.maxPercent)
        dolbyVision = Self.clamp(try container.decodeIfPresent(Int.self, forKey: .dolbyVision) ?? Self.maxPercent)
    }

    subscript(_ range: SubtitleDynamicRange) -> Int {
        get {
            switch range {
            case .sdr: return sdr
            case .hdr: return hdr
            case .dolbyVision: return dolbyVision
            }
        }
        set {
            let clamped = Self.clamp(newValue)
            switch range {
            case .sdr: sdr = clamped
            case .hdr: hdr = clamped
            case .dolbyVision: dolbyVision = clamped
            }
        }
    }

    func sanitized() -> SubtitleBrightness {
        SubtitleBrightness(sdr: sdr, hdr: hdr, dolbyVision: dolbyVision)
    }

    /// Floating-point RGB channel multiplier in `0.10...1.00`.
    static func scale(forPercent percent: Int) -> Double {
        Double(clamp(percent)) / 100.0
    }

    /// 8-bit RGB channel multiplier in `26...255` for `ASSImageCompositor`.
    static func byteScale(forPercent percent: Int) -> Int {
        let clamped = clamp(percent)
        if clamped == maxPercent { return 255 }
        return Int((Double(clamped) * 255.0 / 100.0).rounded())
    }

    var isLowLegibilityRisk: Bool {
        sdr < Self.lowLegibilityThreshold
            || hdr < Self.lowLegibilityThreshold
            || dolbyVision < Self.lowLegibilityThreshold
    }

    func isLowLegibilityRisk(for range: SubtitleDynamicRange) -> Bool {
        self[range] < Self.lowLegibilityThreshold
    }

    static func clamp(_ value: Int) -> Int {
        max(minPercent, min(maxPercent, value))
    }

    static func decode(from json: String?) -> SubtitleBrightness {
        guard let json, let data = json.data(using: .utf8) else { return .default }
        do {
            return try JSONDecoder().decode(SubtitleBrightness.self, from: data).sanitized()
        } catch {
            return .default
        }
    }

    var jsonString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sanitized()),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    /// Stepped values from 10% through 100%, retaining an off-step value written
    /// by another client so D-pad pickers never lose or overwrite it.
    static func pickerValues(current: Int, step: Int = 10) -> [Int] {
        SubtitleAppearance.opacityPickerValues(current: clamp(current), lowest: minPercent, step: step)
    }
}
