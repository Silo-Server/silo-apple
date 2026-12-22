import SwiftUI

/// What a scanned or pasted text gives server setup.
enum SetupInput: Equatable {
    /// A server address to connect to. `appCode` is the one-time code a
    /// scan code carried; the sign-in screen offers "Continue as …" with it
    /// when the server signs in with setup codes.
    case server(address: String, appCode: String?)
    /// Text for the address field, checked when it connects.
    case typed(String)
    /// A scanned code that isn't a Silo setup code.
    case notSilo
    /// A pasted setup link whose server isn't a valid address: refused, as a
    /// scan that isn't a Silo code is.
    case refusedLink

    /// A camera scan: a scan code, or a QR code holding just a server's
    /// origin (`https://media.example.com`). Anything else, including a link
    /// to a page, is refused so a stray QR code never fills the field.
    static func scanned(_ text: String) -> SetupInput {
        if case .success(let code) = ScanCode.parse(text) {
            return .server(address: code.serverAddress, appCode: code.appCode)
        }
        if let origin = serverOrigin(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return .server(address: origin, appCode: nil)
        }
        return .notSilo
    }

    /// A paste: a scan code, a setup link (`https://…/setup?server=…#code=…`),
    /// or a whole `http(s)://` server address, is that exact address. A setup
    /// link is used as a scanned code is: its server, and its code for
    /// "Continue as …". Any other text goes into the address field as if
    /// typed, so the usual checks and errors apply.
    static func pasted(_ text: String) -> SetupInput {
        // A paste is one address; only its first line counts, without the
        // white space around it (Live Text and notes add both).
        let firstLine = text.split(whereSeparator: \.isNewline)
            .lazy.map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        if case .success(let code) = ScanCode.parse(firstLine) {
            return .server(address: code.serverAddress, appCode: code.appCode)
        }
        if let url = URL(string: firstLine), isSetupLink(url) {
            guard let link = SetupLink(url) else { return .refusedLink }
            return .server(address: link.server, appCode: link.code)
        }
        if let address = serverAddress(firstLine) {
            return .server(address: address, appCode: nil)
        }
        return firstLine.isEmpty ? .notSilo : .typed(firstLine)
    }

    /// Whether a URL is shaped like a setup link (a `/setup` page naming a
    /// `server`), so a bad one is refused rather than read as an address.
    private static func isSetupLink(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              components.path == "/setup" || components.path == "/setup/" else { return false }
        return components.queryItems?.contains { $0.name == "server" } == true
    }

    /// An `http(s)` URL with a host, an optional port and an optional path
    /// prefix (a server behind a reverse proxy), and nothing else.
    private static func serverAddress(_ text: String) -> String? {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        var address = URLComponents()
        address.scheme = scheme
        address.host = host
        address.port = components.port
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        address.percentEncodedPath = path
        return address.string
    }

    /// The origin an `http(s)` URL names when it is nothing more: a host and
    /// an optional port, no user, path, query or fragment.
    private static func serverOrigin(_ text: String) -> String? {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil, components.fragment == nil
        else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        return origin.string
    }
}

#if os(iOS)
import AVFoundation
import VisionKit

/// The in-app scanner for the code a Silo web page shows ("Scan setup code").
/// Reads QR codes only, hands the first Silo code to `onScan`, and says so
/// in place when a code isn't Silo's, leaving the camera running.
struct SetupCodeScannerSheet: View {
    /// Only a setup code will do (the sign-in screen): a QR code holding
    /// just an address is refused in place, like one that isn't Silo's.
    var requiresCode = false
    let onScan: (SetupInput) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var notSilo = false
    /// The camera could not start scanning (in use elsewhere, say).
    @State private var startFailed = false
    @State private var cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
    @Environment(\.scenePhase) private var scenePhase

    /// Whether a scan closes the sheet and goes on, rather than being
    /// refused in place with the camera still running.
    static func accepts(_ input: SetupInput, requiresCode: Bool) -> Bool {
        switch input {
        case .notSilo: return false
        case .server(_, let code): return code != nil || !requiresCode
        default: return true
        }
    }

    /// Whether this device can scan at all. Simulators can't.
    @MainActor static var isAvailable: Bool {
        #if DEBUG
        if DebugScanCode.injected != nil { return true }
        #endif
        return DataScannerViewController.isSupported
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(Text(.setupScanTitle))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonCancel) { dismiss() }
                    }
                }
        }
        // Back from Settings with camera access turned on.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { cameraAccess = AVCaptureDevice.authorizationStatus(for: .video) }
        }
        .task {
            #if DEBUG
            if let text = DebugScanCode.injected {
                // Let the sheet finish presenting before it is dismissed.
                try? await Task.sleep(for: .milliseconds(600))
                handle(text)
                return
            }
            #endif
            if cameraAccess == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch cameraAccess {
        case .authorized where DataScannerViewController.isAvailable && !startFailed:
            ZStack(alignment: .bottom) {
                QRScannerView(onPayload: { handle($0) }, onStartFailure: { startFailed = true })
                    .ignoresSafeArea(edges: .bottom)
                Text(notSilo ? LocalizedStringResource.setupScanNotSilo : .setupScanHint)
                    .font(.callout.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 16)
                    .padding(.bottom, 32)
                    .animation(.easeInOut(duration: 0.2), value: notSilo)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        case .denied, .restricted:
            unavailable(.setupScanCameraDenied, showsSettings: true)
        case .notDetermined:
            ProgressView()
        default:
            unavailable(.setupScanUnavailable, showsSettings: false)
        }
    }

    private func unavailable(_ message: LocalizedStringResource, showsSettings: Bool) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(message)
                .multilineTextAlignment(.center)
            if showsSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Button(.setupScanOpenSettings) { openURL(url) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handle(_ text: String) {
        let input = SetupInput.scanned(text)
        if !Self.accepts(input, requiresCode: requiresCode) {
            notSilo = true
            return
        }
        onScan(input)
        dismiss()
    }
}

/// VisionKit's live scanner, QR codes only, reporting each new payload.
private struct QRScannerView: UIViewControllerRepresentable {
    let onPayload: (String) -> Void
    let onStartFailure: () -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    /// Scanning starts once the controller is in a window; starting it
    /// earlier can fail.
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        context.coordinator.onPayload = onPayload
        context.coordinator.onFailure = onStartFailure
        guard !controller.isScanning, !context.coordinator.startAttempted else { return }
        context.coordinator.startAttempted = true
        let failed = onStartFailure
        DispatchQueue.main.async {
            do { try controller.startScanning() } catch { failed() }
        }
    }

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPayload: onPayload, onFailure: onStartFailure) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onPayload: (String) -> Void
        /// Scanning couldn't start, or stopped (the camera was taken away).
        var onFailure: () -> Void
        var startAttempted = false
        /// The last payload handed over, so a code held in view reports once.
        private var lastPayload: String?

        init(onPayload: @escaping (String) -> Void, onFailure: @escaping () -> Void) {
            self.onPayload = onPayload
            self.onFailure = onFailure
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onFailure()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                guard case .barcode(let barcode) = item, let payload = barcode.payloadStringValue,
                      payload != lastPayload else { continue }
                lastPayload = payload
                onPayload(payload)
                return
            }
        }
    }
}

/// Apple's paste control styled as a first-run glass pill, at the Marquee
/// button height. It reads the clipboard only when pressed, so iOS shows no
/// paste prompt. Its colors are opaque: the system checks that the control
/// stays legible before it allows the paste.
struct MarqueePasteButton: UIViewRepresentable {
    let onPaste: (String) -> Void

    func makeUIView(context: Context) -> PasteHost {
        let host = PasteHost()
        host.onPaste = onPaste
        return host
    }

    func updateUIView(_ host: PasteHost, context: Context) {
        host.onPaste = onPaste
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteHost, context: Context) -> CGSize? {
        CGSize(width: uiView.control.intrinsicContentSize.width + 2 * MarqueeMetrics.buttonPadding * 0.6,
               height: MarqueeMetrics.buttonHeight)
    }

    final class PasteHost: UIView {
        var onPaste: ((String) -> Void)?
        let control: UIPasteControl

        init() {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = .iconAndLabel
            configuration.cornerStyle = .capsule
            // The glass pill's look over the dark first-run background.
            configuration.baseBackgroundColor = UIColor(white: 0.17, alpha: 1)
            configuration.baseForegroundColor = .white
            control = UIPasteControl(configuration: configuration)
            super.init(frame: .zero)
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
            control.target = self
            control.translatesAutoresizingMaskIntoConstraints = false
            addSubview(control)
            NSLayoutConstraint.activate([
                control.leadingAnchor.constraint(equalTo: leadingAnchor),
                control.trailingAnchor.constraint(equalTo: trailingAnchor),
                control.topAnchor.constraint(equalTo: topAnchor),
                control.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String else { return }
                DispatchQueue.main.async { self?.onPaste?(text) }
            }
        }
    }
}

#if DEBUG
/// `-debugScanCode <text>`: the scanner reports `<text>` as if the camera read
/// it, so simulators (which have no camera) can exercise the flow.
enum DebugScanCode {
    @MainActor static var injected: String? {
        UserDefaults.standard.string(forKey: "debugScanCode")
    }
}
#endif
#endif
