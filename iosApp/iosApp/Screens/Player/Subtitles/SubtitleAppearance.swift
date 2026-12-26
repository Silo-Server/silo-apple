import Foundation
import CoreText

enum SubtitleFontSizePreset: String, Codable, CaseIterable, Identifiable {
    case small
    case medium
    case large
    case xlarge
    case xxlarge

    var id: String { rawValue }

    /// The name a picker shows; `rawValue` is what is stored and synced.
    var labelResource: LocalizedStringResource {
        switch self {
        case .small: return .playerSubtitlesSizeSmall
        case .medium: return .playerSubtitlesSizeMedium
        case .large: return .playerSubtitlesSizeLarge
        case .xlarge: return .playerSubtitlesSizeXLarge
        case .xxlarge: return .playerSubtitlesSizeXxLarge
        }
    }

    var label: String { AppLanguage.string(labelResource) }

    /// Point sizes at the overlay's 1080-line reference, scaled with the
    /// displayed video rect. Each platform's ladder is tuned for its viewing
    /// distance.
    var pointSize: Double {
        #if os(iOS)
        switch self {
        case .small: return 43
        case .medium: return 48
        case .large: return 54
        case .xlarge: return 65
        case .xxlarge: return 77
        }
        #elseif os(tvOS)
        switch self {
        case .small: return 43
        case .medium: return 51
        case .large: return 58
        case .xlarge: return 74
        case .xxlarge: return 88
        }
        #else
        // macOS sits at the web player's viewing distance, so it uses the
        // web ladder: 20/26/32/40/48 px at 720 lines, with Medium and Small
        // closer to Large so the smaller sizes stay readable on a laptop.
        switch self {
        case .small: return 36
        case .medium: return 42
        case .large: return 48
        case .xlarge: return 60
        case .xxlarge: return 72
        }
        #endif
    }
}

struct SubtitleFontFamilyPreset: RawRepresentable, Codable, CaseIterable, Hashable, Identifiable {
    let rawValue: String

    init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        self.rawValue = trimmed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawValue = trimmed.isEmpty ? Self.sansSerif.rawValue : trimmed
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static let sansSerif = SubtitleFontFamilyPreset(rawValue: "sans-serif")!
    static let serif = SubtitleFontFamilyPreset(rawValue: "serif")!
    static let monospace = SubtitleFontFamilyPreset(rawValue: "monospace")!

    /// Computed once: the installed font families don't change while the app runs.
    static let allCases: [SubtitleFontFamilyPreset] = {
        let legacy = [
            SubtitleFontFamilyPreset.sansSerif,
            SubtitleFontFamilyPreset.serif,
            SubtitleFontFamilyPreset.monospace,
        ]
        let legacyValues = Set(legacy.map(\.rawValue))
        let systemFamilies = CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []
        let systemPresets = systemFamilies
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .filter { !legacyValues.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .compactMap(SubtitleFontFamilyPreset.init(rawValue:))
        return legacy + systemPresets
    }()

    var id: String { rawValue }

    /// The catalog name of a generic family; nil for an installed family,
    /// whose own name is shown as is.
    var labelResource: LocalizedStringResource? {
        switch rawValue {
        case Self.sansSerif.rawValue: return .playerSubtitlesFontSansSerif
        case Self.serif.rawValue: return .playerSubtitlesFontSerif
        case Self.monospace.rawValue: return .playerSubtitlesFontMonospace
        default: return nil
        }
    }

    var label: String { labelResource.map { AppLanguage.string($0) } ?? rawValue }

    var assFontName: String {
        switch rawValue {
        case Self.sansSerif.rawValue: return "Arial"
        case Self.serif.rawValue: return "Times New Roman"
        case Self.monospace.rawValue: return "Menlo"
        default: return rawValue
        }
    }
}

enum SubtitleBackgroundStylePreset: String, Codable, CaseIterable, Identifiable {
    case box
    case shadow
    /// The outline background draws an edge even when textOutline is false.
    case outline
    case none

    var id: String { rawValue }

    /// The choices the pickers offer, matching the settings contract.
    static var selectableCases: [SubtitleBackgroundStylePreset] {
        [.box, .shadow, .outline, .none]
    }

    var labelResource: LocalizedStringResource {
        switch self {
        case .box: return .playerSubtitlesBackgroundBox
        case .shadow: return .playerSubtitlesBackgroundDropShadow
        case .outline: return .playerSubtitlesBackgroundOutline
        case .none: return .playerSubtitlesBackgroundNone
        }
    }

    var label: String { AppLanguage.string(labelResource) }
}

enum SubtitlePositionPreset: String, Codable, CaseIterable, Identifiable {
    case bottom
    case lowerThird = "lower-third"
    case top

    var id: String { rawValue }

    var labelResource: LocalizedStringResource {
        switch self {
        case .bottom: return .playerSubtitlesPositionBottom
        case .lowerThird: return .playerSubtitlesPositionLowerThirdTitleCase
        case .top: return .playerSubtitlesPositionTop
        }
    }

    var label: String { AppLanguage.string(labelResource) }
}

/// Apple exposes five distinct caption edge treatments. This value is
/// runtime-only: it is populated from MediaAccessibility and deliberately
/// excluded from the server-backed Silo appearance JSON.
enum SystemCaptionTextEdgeStyle: Equatable {
    case none
    case raised
    case depressed
    case uniform
    case dropShadow
}

struct SystemCaptionContentOverrides: OptionSet, Equatable {
    let rawValue: Int

    static let font = SystemCaptionContentOverrides(rawValue: 1 << 0)
    static let size = SystemCaptionContentOverrides(rawValue: 1 << 1)
    static let foregroundColor = SystemCaptionContentOverrides(rawValue: 1 << 2)
    static let foregroundOpacity = SystemCaptionContentOverrides(rawValue: 1 << 3)
    static let backgroundColor = SystemCaptionContentOverrides(rawValue: 1 << 4)
    static let backgroundOpacity = SystemCaptionContentOverrides(rawValue: 1 << 5)
    static let edge = SystemCaptionContentOverrides(rawValue: 1 << 6)
    static let windowColor = SystemCaptionContentOverrides(rawValue: 1 << 7)
    static let windowOpacity = SystemCaptionContentOverrides(rawValue: 1 << 8)
    static let windowCornerRadius = SystemCaptionContentOverrides(rawValue: 1 << 9)

    static let colors: SystemCaptionContentOverrides = [
        .foregroundColor,
        .foregroundOpacity,
        .backgroundColor,
        .backgroundOpacity,
    ]
    static let window: SystemCaptionContentOverrides = [
        .windowColor,
        .windowOpacity,
        .windowCornerRadius,
    ]
}

struct SubtitleAppearance: Codable, Equatable {
    var fontSize: SubtitleFontSizePreset
    var fontFamily: SubtitleFontFamilyPreset
    var fontColor: String
    var backgroundColor: String
    var backgroundStyle: SubtitleBackgroundStylePreset
    var backgroundOpacity: Int
    /// Opacity of the subtitle text itself, 1-100. Independent of
    /// `backgroundOpacity` and distinct from the runtime-only `fontOpacity`
    /// below: this one is a synced, server-backed user preference.
    var textOpacity: Int
    var textOutline: Bool
    var textOutlineColor: String
    /// Where text sits while ``positionY`` is absent. A value with a height
    /// also carries its nearest preset here, for apps that only know presets.
    var position: SubtitlePositionPreset
    /// Shift of the text's centre in percent of the player's width, positive
    /// to the right in every language. Absent means 0.
    var positionX: Int?
    /// Height of the text, 0 (lowest) to 100 (highest). Absent means
    /// ``position`` decides, which is why no default fills it in.
    var positionY: Int?

    // Runtime-only MediaAccessibility details. These are intentionally not
    // CodingKeys: a device caption profile must never leak into the user's
    // server-synced Silo appearance or another platform.
    var fontOpacity: Int
    var systemRelativeFontScale: Double?
    var systemTextEdgeStyle: SystemCaptionTextEdgeStyle?
    var captionWindowColor: String
    var captionWindowOpacity: Int
    var captionWindowCornerRadius: Double
    var systemContentOverrides: SystemCaptionContentOverrides

    init(
        fontSize: SubtitleFontSizePreset,
        fontFamily: SubtitleFontFamilyPreset,
        fontColor: String,
        backgroundColor: String,
        backgroundStyle: SubtitleBackgroundStylePreset,
        backgroundOpacity: Int,
        textOpacity: Int = 100,
        textOutline: Bool,
        textOutlineColor: String,
        position: SubtitlePositionPreset,
        positionX: Int? = nil,
        positionY: Int? = nil,
        fontOpacity: Int = 100,
        systemRelativeFontScale: Double? = nil,
        systemTextEdgeStyle: SystemCaptionTextEdgeStyle? = nil,
        captionWindowColor: String = "#000000",
        captionWindowOpacity: Int = 0,
        captionWindowCornerRadius: Double = 0,
        systemContentOverrides: SystemCaptionContentOverrides = []
    ) {
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.fontColor = fontColor
        self.backgroundColor = backgroundColor
        self.backgroundStyle = backgroundStyle
        self.backgroundOpacity = backgroundOpacity
        self.textOpacity = textOpacity
        self.textOutline = textOutline
        self.textOutlineColor = textOutlineColor
        self.position = position
        self.positionX = positionX
        self.positionY = positionY
        self.fontOpacity = fontOpacity
        self.systemRelativeFontScale = systemRelativeFontScale
        self.systemTextEdgeStyle = systemTextEdgeStyle
        self.captionWindowColor = captionWindowColor
        self.captionWindowOpacity = captionWindowOpacity
        self.captionWindowCornerRadius = captionWindowCornerRadius
        self.systemContentOverrides = systemContentOverrides
    }

    static let `default` = SubtitleAppearance(
        fontSize: .large,
        fontFamily: .sansSerif,
        fontColor: "#ffffff",
        backgroundColor: "#000000",
        backgroundStyle: .box,
        backgroundOpacity: 75,
        textOutline: false,
        textOutlineColor: "#000000",
        position: .bottom
    )

    /// The swatches a picker offers. The hex is stored and synced; the label
    /// is resolved in the app's language each time the list is read.
    static let fontColorChoices: [(hex: String, label: LocalizedStringResource)] = [
        ("#ffffff", .playerSubtitlesColorWhite),
        ("#facc15", .playerSubtitlesColorYellow),
        ("#22c55e", .playerSubtitlesColorGreen),
        ("#06b6d4", .playerSubtitlesColorCyan),
        ("#d946ef", .playerSubtitlesColorMagenta),
        ("#ef4444", .playerSubtitlesColorRed),
        ("#3b82f6", .playerSubtitlesColorBlue),
        ("#9ca3af", .playerSubtitlesColorGray),
        ("#000000", .playerSubtitlesColorBlack),
    ]

    static let backgroundColorChoices: [(hex: String, label: LocalizedStringResource)] = [
        ("#000000", .playerSubtitlesColorBlack),
        ("#374151", .playerSubtitlesColorDarkGrayTitleCase),
        ("#1e3a5f", .playerSubtitlesColorNavy),
        ("#7f1d1d", .playerSubtitlesColorDarkRedTitleCase),
        ("#14532d", .playerSubtitlesColorDarkGreenTitleCase),
    ]

    static var fontColors: [(hex: String, label: String)] {
        fontColorChoices.map { ($0.hex, AppLanguage.string($0.label)) }
    }

    static var backgroundColors: [(hex: String, label: String)] {
        backgroundColorChoices.map { ($0.hex, AppLanguage.string($0.label)) }
    }

    static var outlineColors: [(hex: String, label: String)] { backgroundColors }

    private enum CodingKeys: String, CodingKey {
        case fontSize
        case fontFamily
        case fontColor
        case backgroundColor
        case backgroundStyle
        case backgroundOpacity
        case textOpacity
        case textOutline
        case textOutlineColor
        case position
        case positionX
        case positionY
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fontSize = try container.decodeIfPresent(SubtitleFontSizePreset.self, forKey: .fontSize) ?? Self.default.fontSize
        self.fontFamily = try container.decodeIfPresent(SubtitleFontFamilyPreset.self, forKey: .fontFamily) ?? Self.default.fontFamily
        self.fontColor = try container.decodeIfPresent(String.self, forKey: .fontColor) ?? Self.default.fontColor
        self.backgroundColor = try container.decodeIfPresent(String.self, forKey: .backgroundColor) ?? Self.default.backgroundColor
        self.backgroundStyle = try container.decodeIfPresent(SubtitleBackgroundStylePreset.self, forKey: .backgroundStyle) ?? Self.default.backgroundStyle
        self.backgroundOpacity = try container.decodeIfPresent(Int.self, forKey: .backgroundOpacity) ?? Self.default.backgroundOpacity
        self.textOpacity = try container.decodeIfPresent(Int.self, forKey: .textOpacity) ?? Self.default.textOpacity
        self.textOutline = try container.decodeIfPresent(Bool.self, forKey: .textOutline) ?? Self.default.textOutline
        self.textOutlineColor = try container.decodeIfPresent(String.self, forKey: .textOutlineColor) ?? Self.default.textOutlineColor
        self.position = try container.decodeIfPresent(SubtitlePositionPreset.self, forKey: .position) ?? Self.default.position
        self.positionX = try container.decodeIfPresent(Int.self, forKey: .positionX)
        self.positionY = try container.decodeIfPresent(Int.self, forKey: .positionY)
        self.fontOpacity = 100
        self.systemRelativeFontScale = nil
        self.systemTextEdgeStyle = nil
        self.captionWindowColor = "#000000"
        self.captionWindowOpacity = 0
        self.captionWindowCornerRadius = 0
        self.systemContentOverrides = []
    }

    static func decode(from json: String?) -> SubtitleAppearance {
        guard let json, let data = json.data(using: .utf8) else { return .default }
        do {
            return try JSONDecoder().decode(SubtitleAppearance.self, from: data).sanitized()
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

    func sanitized() -> SubtitleAppearance {
        var copy = self
        if !Self.isValidHex(copy.fontColor) { copy.fontColor = Self.default.fontColor }
        if !Self.isValidHex(copy.backgroundColor) { copy.backgroundColor = Self.default.backgroundColor }
        if !Self.isValidHex(copy.textOutlineColor) { copy.textOutlineColor = Self.default.textOutlineColor }
        if !Self.isValidHex(copy.captionWindowColor) { copy.captionWindowColor = "#000000" }
        copy.backgroundOpacity = max(0, min(100, copy.backgroundOpacity))
        copy.textOpacity = max(1, min(100, copy.textOpacity))
        copy.positionX = copy.positionX.map(SubtitlePlacement.clampedX)
        copy.positionY = copy.positionY.map(SubtitlePlacement.clampedY)
        copy.fontOpacity = max(0, min(100, copy.fontOpacity))
        copy.captionWindowOpacity = max(0, min(100, copy.captionWindowOpacity))
        if let scale = copy.systemRelativeFontScale {
            copy.systemRelativeFontScale = scale.isFinite ? max(0.1, min(5, scale)) : nil
        }
        copy.captionWindowCornerRadius = copy.captionWindowCornerRadius.isFinite
            ? max(0, min(200, copy.captionWindowCornerRadius))
            : 0
        return copy
    }

    /// True when either the independent text outline switch or the `Outline`
    /// background style is active, so Outline color stays visible and rendered.
    var hasOutline: Bool {
        get { textOutline || backgroundStyle == .outline }
        set {
            textOutline = newValue
            if !newValue && backgroundStyle == .outline { backgroundStyle = .none }
        }
    }

    /// Values for a stepped opacity picker: `lowest` up to 100 in `step`
    /// increments, plus `current` when another client stored a value between
    /// them. Without `current`, a D-pad picker shows no selection, focus lands
    /// on the first option, and Select silently overwrites the real value.
    ///
    /// `lowest` must be a multiple of `step` so 100 stays reachable.
    static func opacityPickerValues(current: Int, lowest: Int, step: Int) -> [Int] {
        var values = Array(stride(from: lowest, through: 100, by: step))
        if !values.contains(current) {
            values.append(current)
            values.sort()
        }
        return values
    }

    /// One-word style descriptor for summary rows ("Large · Box · Height 20").
    var styleDescription: String {
        let resource: LocalizedStringResource
        if backgroundStyle == .box {
            resource = .playerSubtitlesBackgroundBox
        } else if textOutline || backgroundStyle == .outline {
            resource = .playerSubtitlesBackgroundOutline
        } else if backgroundStyle == .shadow {
            resource = .playerSubtitlesBackgroundDropShadow
        } else {
            resource = .playerSubtitlesBackgroundPlain
        }
        return AppLanguage.string(resource)
    }

    /// True when the configuration risks unreadable text: a dark font color
    /// with no box behind it and no outline around it, or text faint enough
    /// that no background style would save it.
    var isLowLegibilityRisk: Bool {
        // Below this, text is faint enough to risk illegibility regardless of
        // what's behind it — a box or outline gives the shape contrast, not
        // the fill itself back its opacity.
        if textOpacity < 30 { return true }
        guard backgroundStyle != .box || backgroundOpacity == 0 else { return false }
        guard !textOutline && backgroundStyle != .outline else { return false }
        let trimmed = fontColor.hasPrefix("#") ? String(fontColor.dropFirst()) : fontColor
        guard trimmed.count == 6, let value = UInt32(trimmed, radix: 16) else { return false }
        let red = Double((value >> 16) & 0xFF)
        let green = Double((value >> 8) & 0xFF)
        let blue = Double(value & 0xFF)
        let luminance = (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
        return luminance / 255.0 < 0.25
    }

    private static func isValidHex(_ value: String) -> Bool {
        let trimmed = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard trimmed.count == 6 else { return false }
        return UInt32(trimmed, radix: 16) != nil
    }
}
