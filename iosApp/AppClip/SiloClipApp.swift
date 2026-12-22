import StoreKit
import SwiftUI

/// The Silo App Clip. A setup link from a Silo web page opens it (the App
/// Clip card, or a QR code); it checks the server, leaves it for the full
/// app, and offers the app from the App Store. Installing the app replaces
/// the Clip, and the app's first launch picks the server up.
@main
struct SiloClipApp: App {
    @State private var model = ClipSetupModel()

    var body: some Scene {
        WindowGroup {
            ClipSetupView(model: model)
                .preferredColorScheme(.dark)
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    Task { await model.handle(url) }
                }
                .task {
                    #if DEBUG
                    // Simulators can't deliver an App Clip invocation outside
                    // an Xcode debug launch: `-debugInvocationURL <url>`.
                    if let text = UserDefaults.standard.string(forKey: "debugInvocationURL"),
                       let url = URL(string: text) {
                        await model.handle(url)
                    }
                    #endif
                }
        }
    }
}

struct ClipSetupView: View {
    let model: ClipSetupModel
    @State private var showsAppOffer = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.04, green: 0.05, blue: 0.18), .black],
                           startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                Image("SiloWordmark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 92)
                    .accessibilityLabel(Text(verbatim: "Silo"))
                Spacer(minLength: 24)
                content
                    .frame(maxWidth: 520, alignment: .leading)
                Spacer(minLength: 24)
                    .frame(maxHeight: 160)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .appStoreOverlay(isPresented: $showsAppOffer) {
            SKOverlay.AppClipConfiguration(position: .bottom)
        }
        .task { await model.waitForLink() }
        .onChange(of: model.phase) { _, phase in
            switch phase {
            case .ready, .pending: showsAppOffer = true
            // Another link is being checked, or none works: the offer was for
            // the last one, so it goes until this one is ready.
            case .checking, .invalid, .opening, .waiting: showsAppOffer = false
            }
            // VoiceOver hears the check finish, and a slow one go on.
            if let announcement = phase.announcement {
                AccessibilityNotification.Announcement(String(localized: announcement)).post()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.phase)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .opening:
            // The link is on its way: loading, not "Open the setup link…".
            headline(Text(.appClipOpeningTitle), lead: nil)
            spinner
        case .waiting:
            headline(Text(.appClipWaitingTitle), lead: Text(.appClipWaitingBody))
        case .checking(let host, let slow):
            headline(Text(slow ? .appClipCheckingSlowTitle : .appClipCheckingTitle), lead: Text(verbatim: host))
            spinner
            if slow {
                Text(.appClipCheckingSlowBody)
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
            }
        case .ready(let name, let host):
            headline(Text(.appClipReadyTitle(name)), lead: Text(.appClipReadyBody))
            // The name is the server's own; the address is where Silo will go.
            Label { Text(verbatim: host) } icon: { Image(systemName: "server.rack") }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .padding(.top, 14)
            getSilo
        case .pending(let host):
            headline(Text(.appClipPendingTitle), lead: Text(.appClipPendingBody(host)))
            getSilo
        case .invalid:
            headline(Text(.appClipInvalidTitle), lead: Text(.appClipInvalidBody))
            getSilo
        }
    }

    private func headline(_ title: Text, lead: Text?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            title
                .font(.system(size: 34, weight: .heavy))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let lead {
                lead
                    .font(.system(size: 17))
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var spinner: some View {
        ProgressView()
            .tint(.white)
            .padding(.top, 24)
    }

    /// Brings the App Store card back if it was swiped away.
    private var getSilo: some View {
        Button {
            showsAppOffer = false
            DispatchQueue.main.async { showsAppOffer = true }
        } label: {
            Text(.appClipGetSilo)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Capsule().fill(.white))
        }
        .buttonStyle(.plain)
        .padding(.top, 28)
    }
}
