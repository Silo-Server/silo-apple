#if os(iOS)
import SwiftUI

/// The top bar's Remote button. It opens the sheet with what plays and the
/// TVs. At rest it is a bare glyph; while a TV is engaged it is a filled disc,
/// so the bar shows at a glance that Play goes to the TV.
struct SiloControlModeButton: View {
    let controller: SiloControlClient
    let onChooseTarget: () -> Void

    var body: some View {
        Button(action: onChooseTarget) {
            buttonLabel(isActive: controller.remotePlaybackEngaged)
        }
        .buttonStyle(.plain)
        .siloControlAccessibility(controller)
    }

    private func buttonLabel(isActive: Bool) -> some View {
        Image(systemName: isActive ? "appletvremote.gen4.fill" : "appletvremote.gen4")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(isActive ? Color.siloBackground : Color.siloOnSurface)
            .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
            .background {
                if isActive {
                    Circle()
                        .fill(Color.siloOnSurface)
                        .frame(width: Self.activeDiscSize, height: Self.activeDiscSize)
                }
            }
            .contentShape(Rectangle())
    }

    /// Smaller than the 44pt hit area, so the disc sits level with the
    /// profile picture beside it.
    private static let activeDiscSize: CGFloat = 34
}

extension SiloControlClient {
    /// "Connected to Living Room", or "Reconnecting to Living Room…" while
    /// the link is down. Nil when no TV is engaged.
    var engagedStatus: LocalizedStringResource? {
        guard remotePlaybackEngaged, let name = engagedTargetName else { return nil }
        return isReconnecting ? .remoteReconnectingTo(name) : .castRemoteConnectedTo(name)
    }
}

extension View {
    /// VoiceOver reads an engaged Remote button with its TV: "Connected to
    /// Living Room".
    func siloControlAccessibility(_ controller: SiloControlClient) -> some View {
        accessibilityLabel(Text(.castPickerRemoteControl))
            .accessibilityValue(controller.engagedStatus.map { Text($0) } ?? Text(verbatim: ""))
    }
}

#if DEBUG
#Preview {
    HStack(spacing: 20) {
        SiloControlModeButton(controller: SiloControlClient(), onChooseTarget: {})
    }
    .padding()
    .background(Color.siloBackground)
}
#endif
#endif
