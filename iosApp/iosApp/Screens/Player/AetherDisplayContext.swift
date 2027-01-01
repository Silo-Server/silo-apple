import Foundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum AetherDisplayContext {
    /// A panel sitting in SDR reports a headroom of exactly 1.0. Aether's own
    /// post-handshake check uses the same tolerance, so host and engine agree
    /// on the same panel rather than disagreeing on a float comparison.
    private static let hdrHeadroomFloor: CGFloat = 1.001

    @MainActor
    static var matchContentEnabled: Bool {
        #if os(tvOS)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            let window = windowScene.windows.first(where: \.isKeyWindow)
                ?? windowScene.windows.first
            if let displayManager = window?.avDisplayManager {
                return displayManager.isDisplayCriteriaMatchingEnabled
            }
        }
        return false
        #else
        return true
        #endif
    }

    #if os(tvOS)
    /// The TV is in a picture mode that a stream has asked for.
    @MainActor
    static var holdsPictureMode: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .contains { $0.avDisplayManager.preferredDisplayCriteria != nil }
    }
    #endif

    /// Mirror of the panel's live EDR headroom, which is what
    /// `LoadOptions.panelIsInHDRMode` documents itself as
    /// (`currentEDRHeadroom > 1`, api.md).
    ///
    /// It must be sampled before `load`: Aether runs the display-criteria
    /// handshake synchronously inside the load and falls back to this
    /// pre-load snapshot on any path that has no handshake of its own to
    /// observe. Passing the default `false` there makes an HDR panel look
    /// like an SDR one and declines the HDR10-to-Dolby Vision upgrade.
    ///
    /// Potential EDR headroom describes what a display could make available;
    /// this snapshot describes what it is presenting now.
    @MainActor
    static var panelIsInHDRMode: Bool {
        #if canImport(UIKit)
        guard let screen = activeWindowScene?.screen else { return false }
        return screen.currentEDRHeadroom > hdrHeadroomFloor
        #elseif canImport(AppKit)
        guard let screen = NSScreen.main else { return false }
        return screen.maximumExtendedDynamicRangeColorComponentValue > hdrHeadroomFloor
        #else
        return false
        #endif
    }

    #if canImport(UIKit)
    /// Headroom is a property of the display the app is actually on, so a
    /// backgrounded or unattached scene must not answer for a foreground one.
    @MainActor
    fileprivate static var activeWindowScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }
    #endif
}

#if os(tvOS)
import AVKit

/// tvOS takes the rate and range in a single request. Keep the unselected
/// value at the display's starting mode for the whole run of channels.
struct ChannelDisplayMode: Equatable {
    enum Range { case sdr, hdr10, hlg, dolbyVision }
    let rate: Double
    let range: Range

    static func outputFormat(_ raw: String?, baseOnly: Bool, compatibility: Int?, profile: Int?) -> String? {
        guard baseOnly, SubtitleDynamicRange.from(plannedDynamicRange: raw) == .dolbyVision else { return raw }
        switch compatibility {
        case 1, 6: return "hdr10"
        case 2: return "sdr"
        case 4: return "hlg"
        default: return profile == 7 ? "hdr10" : nil
        }
    }

    func matching(rate matchRate: Bool, range matchRange: Bool, fps: Double?, format: String?) -> Self? {
        guard matchRate || matchRange else { return nil }
        let outputRange: Range
        if matchRange {
            switch format?.lowercased() {
            case "dolby_vision", "dv": outputRange = .dolbyVision
            case "hdr10", "hdr10_plus", "hdr10+": outputRange = .hdr10
            case "hlg": outputRange = .hlg
            case "sdr": outputRange = .sdr
            default: return nil
            }
        } else {
            outputRange = range
        }
        if matchRate {
            guard let fps, fps.isFinite, (1...240).contains(fps) else { return nil }
            return Self(rate: fps, range: outputRange)
        }
        return Self(rate: rate, range: outputRange)
    }

    var criteria: AVDisplayCriteria? {
        var properties: [CFString: CFString] = [:]
        if range != .sdr {
            properties[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            properties[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
            properties[kCMFormatDescriptionExtension_TransferFunction] = range == .hlg
                ? kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
                : kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        }
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: range == .dolbyVision ? 0x64766831 : kCMVideoCodecType_HEVC,
            width: 3840, height: 2160, extensions: properties as CFDictionary, formatDescriptionOut: &description
        )
        guard let description else { return nil }
        return AVDisplayCriteria(refreshRate: Float(rate), formatDescription: description)
    }
}

@MainActor
final class ChannelDisplay: NSObject {
    private var sample: CADisplayLink?
    private var pending: (rate: Bool, range: Bool, fps: Double?, format: String?, asksForBoth: Bool)?

    // Measure the current output while the channel is tuning. A screen's
    // maximum refresh rate need not be the rate the viewer chose.
    func sampleOutput() {
        guard baseline == nil, sample == nil,
              let screen = AetherDisplayContext.activeWindowScene?.screen else { return }
        sample = screen.displayLink(withTarget: self, selector: #selector(capture(_:)))
        sample?.add(to: .main, forMode: .common)
    }

    @objc private func capture(_ link: CADisplayLink) {
        link.invalidate()
        sample = nil
        let duration = link.targetTimestamp - link.timestamp
        guard duration > 0 else { return }
        // tvOS reports current HDR headroom but no output Dolby Vision flag.
        baseline = ChannelDisplayMode(
            rate: 1 / duration, range: AetherDisplayContext.panelIsInHDRMode ? .hdr10 : .sdr
        )
        if let pending {
            configure(rate: pending.rate, range: pending.range, fps: pending.fps, format: pending.format,
                      asksForBoth: pending.asksForBoth)
        }
    }

    private var baseline: ChannelDisplayMode?
    private var applied: ChannelDisplayMode?
    private weak var window: UIWindow?
    private var request: AVDisplayCriteria?
    private(set) var controlsDisplay = false

    /// Aether matches rate and range by itself when both are wanted, unless `asksForBoth`.
    func configure(rate: Bool, range: Bool, fps: Double?, format: String?, asksForBoth: Bool = false) {
        pending = nil
        controlsDisplay = asksForBoth || !rate || !range
        guard controlsDisplay, rate || range,
              let window = AetherDisplayContext.activeWindowScene?.keyWindow,
              window.avDisplayManager.isDisplayCriteriaMatchingEnabled else {
            clear()
            return
        }
        guard let baseline else {
            pending = (rate, range, fps, format, asksForBoth)
            sampleOutput()
            return
        }
        guard let target = baseline.matching(rate: rate, range: range, fps: fps, format: format) else {
            clear()
            return
        }
        if applied == target, self.window === window,
           window.avDisplayManager.preferredDisplayCriteria === request { return }
        guard let criteria = target.criteria else { clear(); return }
        self.window = window
        applied = target
        request = criteria
        window.avDisplayManager.preferredDisplayCriteria = criteria
    }

    func clear() {
        pending = nil
        sample?.invalidate()
        sample = nil
        if let request, let window, window.avDisplayManager.preferredDisplayCriteria === request {
            window.avDisplayManager.preferredDisplayCriteria = nil
        }
        request = nil
        applied = nil
        baseline = nil
    }
}
#endif
