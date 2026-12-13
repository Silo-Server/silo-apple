#if os(tvOS)
import SwiftUI

struct TVControlStandbyView: View {
    let receiver: TVControlReceiver
    let state: TVControlStandbyState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isDisconnectFocused: Bool

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if state.preparing != nil {
                RadialGradient(
                    colors: [Color.siloPrimary.opacity(0.18), .clear],
                    center: .center,
                    startRadius: 40,
                    endRadius: 540
                )
                .ignoresSafeArea()
                .transition(.opacity)
            }

            VStack(spacing: 34) {
                emblem

                if let preparing = state.preparing {
                    preparingCopy(preparing)
                        .transition(.opacity)
                } else {
                    idleCopy
                        .transition(.opacity)
                }

                Button {
                    receiver.disconnectRemoteControl()
                } label: {
                    Label(.castStandbyDisconnect, systemImage: "tv.slash")
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Color.siloBackground)
                .controlSize(.large)
                .focused($isDisconnectFocused)
            }
            .padding(.horizontal, 120)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: state.preparing)
        .onAppear {
            isDisconnectFocused = true
        }
        .preferredColorScheme(.dark)
    }

    private var emblem: some View {
        ZStack {
            if state.preparing != nil {
                SiloControlPulseHalo(diameter: 150, color: .siloPrimary)
                    .transition(.opacity)
            }

            Circle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 150, height: 150)

            if state.preparing != nil {
                SiloControlLoadingRing(
                    diameter: 150,
                    lineWidth: 5,
                    color: .siloPrimary,
                    trackColor: Color.white.opacity(0.14)
                )
                .transition(.opacity)
            } else {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
                    .frame(width: 150, height: 150)
            }

            Image(systemName: "appletvremote.gen4")
                .font(.system(size: state.preparing != nil ? 64 : 86, weight: .medium))
                .foregroundStyle(Color.siloOnSurface)
        }
        .frame(width: 196, height: 196)
    }

    private var idleCopy: some View {
        VStack(spacing: 12) {
            Text(state.heading)
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface)
                .multilineTextAlignment(.center)

            (state.serverName.map { Text(verbatim: $0) } ?? Text(.castStandbyActive))
                .font(.title3)
                .foregroundStyle(Color.siloSecondaryText)
                .multilineTextAlignment(.center)
        }
    }

    private func preparingCopy(_ preparing: TVControlStandbyState.Preparing) -> some View {
        VStack(spacing: 18) {
            TVRemoteTransitionStatusPill(isSwitching: preparing.isSwitching)

            Group {
                if let title = preparing.title, !title.isEmpty {
                    Text(verbatim: title)
                } else {
                    Text(.watchPartyHeroLoading)
                }
            }
            .font(.system(size: 52, weight: .semibold))
            .foregroundStyle(Color.siloOnSurface)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .contentTransition(.opacity)

            sourceText(for: preparing.controllerName ?? state.controllerName)
                .font(.title3)
                .foregroundStyle(Color.siloSecondaryText)
                .multilineTextAlignment(.center)

            SiloControlShimmerProgressBar(height: 6)
                .frame(width: 420)
                .padding(.top, 8)
        }
    }

    private func sourceText(for controllerName: String?) -> Text {
        let trimmed = controllerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return Text(.castStandbyFrom(trimmed))
        }
        return Text(.castStandbyFromYourPhone)
    }
}

/// Non-interactive cinematic overlay presented immediately inside `PlayerView`
/// when a phone starts or switches playback on Apple TV. Covers any frozen
/// outgoing frame and replaces the delayed bare spinner until the first frame
/// of the incoming title renders.
struct TVRemotePlaybackTransitionOverlay: View {
    let transition: TVRemotePlaybackTransition
    /// Title resolved from the player only after confirming the player is
    /// already loading `transition.contentId`; never pass an outgoing title.
    let verifiedIncomingTitle: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var resolvedTitle: String? {
        if let title = transition.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title != "Loading" {
            return title
        }
        if let incoming = verifiedIncomingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incoming.isEmpty, incoming != "Loading" {
            return incoming
        }
        return nil
    }

    private var sourceText: Text {
        let trimmed = transition.controllerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return Text(.castStandbyFrom(trimmed))
        }
        return Text(.castStandbyFromYourPhone)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.92)
                .ignoresSafeArea()

            RadialGradient(
                colors: [Color.siloPrimary.opacity(0.2), .clear],
                center: .center,
                startRadius: 30,
                endRadius: 560
            )
            .ignoresSafeArea()

            VStack(spacing: 28) {
                ZStack {
                    SiloControlPulseHalo(diameter: 132, color: .siloPrimary)

                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 132, height: 132)

                    SiloControlLoadingRing(
                        diameter: 132,
                        lineWidth: 5,
                        color: .siloPrimary,
                        trackColor: Color.white.opacity(0.14)
                    )

                    Image(systemName: "appletvremote.gen4")
                        .font(.system(size: 54, weight: .medium))
                        .foregroundStyle(Color.siloOnSurface)
                }
                .frame(width: 176, height: 176)

                VStack(spacing: 14) {
                    TVRemoteTransitionStatusPill(isSwitching: transition.kind == .switching)

                    Group {
                        if let resolvedTitle {
                            Text(verbatim: resolvedTitle)
                        } else {
                            Text(.watchPartyHeroLoading)
                        }
                    }
                    .font(.system(size: 50, weight: .semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .contentTransition(.opacity)

                    sourceText
                        .font(.title3)
                        .foregroundStyle(Color.siloSecondaryText)
                        .multilineTextAlignment(.center)
                }

                SiloControlShimmerProgressBar(height: 6)
                    .frame(width: 440)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 120)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: resolvedTitle)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

private struct TVRemoteTransitionStatusPill: View {
    let isSwitching: Bool

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.siloPrimary)
                .frame(width: 10, height: 10)
            Text(isSwitching ? LocalizedStringResource.playerHudQualitySwitching : .downloadsActiveRowStarting)
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
        .background {
            Capsule()
                .fill(Color.siloPrimary.opacity(0.2))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.siloPrimary.opacity(0.42), lineWidth: 1.5)
        }
    }
}
#endif
