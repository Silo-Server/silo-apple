import Foundation

/// Product-level descriptor for an external subtitle artifact.
struct SidecarSubtitleDescriptor: Hashable {
    let index: Int
    let language: String?
    let codec: String?
    let label: String?
    let source: String?
    let forced: Bool?
    var isDefault: Bool?
    var isHearingImpaired: Bool?
    var fontBundleUrl: URL?
    let url: URL
}
