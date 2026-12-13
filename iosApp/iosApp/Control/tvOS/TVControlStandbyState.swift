#if os(tvOS)
import Foundation

/// Active remote-playback start or item switch on Apple TV. Lives on
/// `TVControlReceiver` so it renders immediately (no 500ms stall-spinner
/// delay) and bridges cross-profile player swaps without flashing Home or
/// idle Standby in between.
struct TVRemotePlaybackTransition: Equatable {
    enum Kind: Equatable {
        case starting
        case switching
    }

    let id: UUID
    let kind: Kind
    var title: String?
    let controllerId: UUID?
    let controllerName: String?
    var contentId: String?

    init(
        id: UUID = UUID(),
        kind: Kind,
        title: String? = nil,
        controllerId: UUID? = nil,
        controllerName: String? = nil,
        contentId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.controllerId = controllerId
        self.controllerName = controllerName
        self.contentId = contentId
    }
}

struct TVControlStandbyState: Equatable {
    struct Preparing: Equatable {
        let title: String?
        let controllerName: String?
        let isSwitching: Bool
    }

    var controllerName: String?
    var serverName: String?
    /// Other controllers also waiting, besides `controllerName`.
    var otherControllerCount = 0
    /// Non-nil while a phone is starting or switching playback and no player
    /// is presenting yet.
    var preparing: Preparing? = nil

    /// The waiting controller's name, "iPhone" when it sent none.
    var displayName: String {
        controllerName.flatMap { $0.isEmpty ? nil : $0 } ?? "iPhone"
    }

    /// The standby heading: "Ready for <name>", counting other waiting
    /// controllers.
    var heading: LocalizedStringResource {
        otherControllerCount > 0
            ? .castStandbyReadyForOthers(otherControllerCount, displayName)
            : .castStandbyReadyFor(displayName)
    }

    /// English label the standby tests check; the screen shows `heading`.
    var controllerLabel: String {
        let name = displayName
        switch otherControllerCount {
        case ...0: return name
        case 1: return "\(name) and 1 other device"
        default: return "\(name) and \(otherControllerCount) other devices"
        }
    }
}
#endif
