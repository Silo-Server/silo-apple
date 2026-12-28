#if os(iOS)
import SwiftUI
import UIKit

/// The keypad for a TV's PIN prompt, and what became of the request.
struct PhonePINEntryView: View {
    @State var model: PhonePINEntryModel
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            content
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: onClose) { Label(.commonCancel, systemImage: "xmark") }
                    }
                }
                .marqueeTransparentNavigation(showsNavigationBar: true)
        }
        .tint(.siloOnSurface)
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .onDisappear { model.stop() }
        .sensoryFeedback(.error, trigger: model.errorCount)
        .sensoryFeedback(.success, trigger: model.phase) { _, phase in phase == .done }
        .onChange(of: model.message) { _, message in announce(message?.text) }
        .onChange(of: model.phase) { _, phase in announce(Self.result(of: phase)?.text) }
    }

    @ViewBuilder
    private var content: some View {
        if case .entry(let summary) = model.phase {
            keypad(summary)
        } else {
            ZStack {
                MarqueeScrim(style: .ambient)
                Color.black.opacity(0.35).ignoresSafeArea()
                if let result = Self.result(of: model.phase) {
                    resultView(result.text, symbol: result.symbol, tint: result.tint)
                } else {
                    ProgressView()
                }
            }
        }
    }

    private func keypad(_ summary: PINRequestSummary) -> some View {
        // The server names the profile and nothing else about it.
        var view = PINEntryView(
            profile: UserProfile(id: "", name: summary.profileName, avatarEmoji: nil, hasPin: true, isChild: false),
            errorMessage: model.message.map { AppLanguage.string($0.text) },
            errorCount: model.errorCount,
            isVerifying: model.isChecking,
            onCancel: onClose
        ) { pin in
            Task { await model.submit(pin) }
        }
        view.title = .phonePinTitle(summary.profileName)
        view.prompt = .phonePinDescription(summary.deviceName)
        view.isKeypadDisabled = model.isLocked
        return view
    }

    private static func result(of phase: PhonePINEntryModel.Phase)
        -> (text: LocalizedStringResource, symbol: String, tint: Color)? {
        switch phase {
        case .loading, .entry: nil
        case .offline: (.phonePinRequestFailed, "exclamationmark.triangle.fill", .yellow)
        case .failed: (.phonePinFailed, "exclamationmark.triangle.fill", .yellow)
        case .ended: (.phonePinEnded, "exclamationmark.triangle.fill", .yellow)
        case .done: (.phonePinDone, "checkmark.circle.fill", .green)
        }
    }

    private func resultView(_ text: LocalizedStringResource, symbol: String, tint: Color) -> some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 44))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.siloBody)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
            Button {
                if model.phase == .offline { Task { await model.load() } } else { onClose() }
            } label: {
                Text(model.phase == .offline ? LocalizedStringResource.companionTryAgain
                     : model.phase == .done ? .commonDone : .companionClose)
                    .font(.siloHeadline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .pairingPrimaryButton()
            .padding(.top, 28)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: 440)
    }

    private func announce(_ text: LocalizedStringResource?) {
        guard let text else { return }
        AccessibilityNotification.Announcement(AppLanguage.string(text)).post()
    }
}

/// Opens the keypad over whatever is on screen: a page, another sheet or the
/// player. UIKit presents it, since a SwiftUI sheet opens only when the view
/// it belongs to shows no other one.
@MainActor
enum PhonePINPresenter {
    private static weak var shown: UIViewController?

    /// A second request replaces the first.
    static func present(serverURL: String, target: PhonePINTarget) {
        if let shown, let presenter = shown.presentingViewController {
            presenter.dismiss(animated: false) { open(serverURL: serverURL, target: target) }
        } else {
            open(serverURL: serverURL, target: target)
        }
    }

    /// Takes a link to the saved server it means, or to the server's own
    /// page. The active server, account and profile stay as they are.
    static func open(_ link: PhonePINLink) async {
        let server = await link.savedServer(among: ServerRegistry.shared.sortedEntries) {
            await ServerIdentityResolver().probeIdentity(serverURL: $0)
        }
        guard !Task.isCancelled else { return }
        if let server {
            present(serverURL: server.url, target: .code(link.code))
        } else if let page = link.webPage {
            await UIApplication.shared.open(page)
        }
    }

    private static func open(serverURL: String, target: PhonePINTarget) {
        guard let top = SiloRemotePickerPresenter.top else { return }
        let model = PhonePINEntryModel(serverURL: serverURL, target: target)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.rootView = AnyView(
            PhonePINEntryView(model: model) { [weak host] in host?.dismiss(animated: true) }
                .modifier(SiloRemotePickerLanguage())
        )
        host.overrideUserInterfaceStyle = .dark
        host.view.backgroundColor = UIColor(Color.siloBackground)
        host.sheetPresentationController?.detents = [.large()]
        shown = host
        top.present(host, animated: true)
    }
}
#endif
