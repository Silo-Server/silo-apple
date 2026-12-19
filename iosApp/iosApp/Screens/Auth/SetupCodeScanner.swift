import SwiftUI

/// What a scanned or pasted text gives server setup.
enum SetupInput: Equatable {
    /// A server address to connect to. `appCode` is the one-time code a
    /// scan code carried; nothing redeems it yet, so setup uses the address
    /// and the sign-in screen asks as usual.
    case server(address: String, appCode: String?)
    /// Text for the address field, checked when it connects.
    case typed(String)
    /// A scanned code that isn't a Silo setup code.
    case notSilo

    /// A camera scan: a scan code, or a plain `http(s)://` server address.
    /// Anything else is refused so a stray QR code never fills the field.
    static func scanned(_ text: String) -> SetupInput {
        if case .success(let code) = ScanCode.parse(text) {
            return .server(address: code.serverAddress, appCode: code.appCode)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let address = plainServerAddress(trimmed) {
            return .server(address: address, appCode: nil)
        }
        return .notSilo
    }

    /// A paste: a scan code gives its address; any other text goes into the
    /// address field as if typed, so the usual checks and errors apply.
    static func pasted(_ text: String) -> SetupInput {
        if case .success(let code) = ScanCode.parse(text) {
            return .server(address: code.serverAddress, appCode: code.appCode)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A paste is one address; only its first line counts.
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return firstLine.isEmpty ? .notSilo : .typed(firstLine)
    }

    /// An `http(s)` URL with a host and nothing but an optional port and
    /// path: no user, query or fragment.
    private static func plainServerAddress(_ text: String) -> String? {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        return text
    }
}

#if os(iOS)
import AVFoundation
import VisionKit

/// The in-app scanner for the code a Silo web page shows ("Scan setup code").
/// Reads QR codes only, hands the first Silo code to `onScan`, and says so
/// in place when a code isn't Silo's, leaving the camera running.
struct SetupCodeScannerSheet: View {
    let onScan: (SetupInput) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var notSilo = false
    @State private var cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)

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
        .task {
            #if DEBUG
            if let text = DebugScanCode.injected {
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
        case .authorized where DataScannerViewController.isAvailable:
            ZStack(alignment: .bottom) {
                QRScannerView { handle($0) }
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
        if input == .notSilo {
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

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        context.coordinator.onPayload = onPayload
    }

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPayload: onPayload) }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onPayload: (String) -> Void
        /// The last payload handed over, so a code held in view reports once.
        private var lastPayload: String?

        init(onPayload: @escaping (String) -> Void) { self.onPayload = onPayload }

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
