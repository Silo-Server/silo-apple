#if os(iOS)
import SwiftUI

/// "Unlock Alex on Living room TV?": the nearby-TV card for a TV that waits
/// for a profile's PIN.
struct PhonePINCard: View {
    let offer: PhonePINOffer
    let onEnter: () -> Void
    let onDismiss: () -> Void

    @State private var appeared = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(appeared ? 0.45 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close(onDismiss) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(.companionDismiss)

            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }.scrollBounceBehavior(.basedOnSize)
            }
            .nearbyTVCardSurface()
            .siloFormWidth(540)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .offset(y: appeared ? 0 : 700)
        }
        .onAppear {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { appeared = true }
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Image(systemName: "tv")
                .font(.system(size: 56))
                .frame(width: 104, height: 104)
                .padding(.bottom, 16)
                .accessibilityHidden(true)
            // The names are the server's, not the announcement's.
            Text(.phonePinCardTitle(offer.summary.deviceName, offer.summary.profileName))
                .font(.siloTitle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(.phonePinCardBody)
                .font(.siloCaption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            Button { close(onEnter) } label: {
                Text(.phonePinCardEnter).font(.siloHeadline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .pairingPrimaryButton()
            .padding(.top, 22)
            Button { close(onDismiss) } label: {
                Text(.companionNotNow).font(.siloBody).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.siloSecondaryText)
            .padding(.top, 4)
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 22)
    }

    private func close(_ then: @escaping () -> Void) {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { appeared = false } completion: { then() }
    }
}
#endif
