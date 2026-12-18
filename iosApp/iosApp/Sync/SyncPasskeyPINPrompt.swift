#if !os(tvOS)
import SwiftUI

/// Only the explicit passkey operation that owns this sheet can request a
/// PIN. Background cleanup never displays a prompt or retains an answer.
@MainActor @Observable
final class SyncPasskeyPINPrompt {
    struct Request: Identifiable {
        let id = UUID()
        let label: String
    }

    @TaskLocal static var current: SyncPasskeyPINPrompt?
    private(set) var challenge: Request?
    private var continuation: CheckedContinuation<String?, Never>?
    private var active = false

    func perform<Value>(_ operation: @MainActor () async throws -> Value) async rethrows -> Value {
        active = true
        defer { cancel() }
        return try await Self.$current.withValue(self, operation: operation)
    }

    func request(_ account: SyncAccount) async throws -> String {
        try Task.checkCancellation()
        guard active, continuation == nil else { throw CancellationError() }
        let request = Request(label: account.displayLabel)
        let pin = await withTaskCancellationHandler {
            await withCheckedContinuation { response in
                continuation = response
                challenge = request
            }
        } onCancel: {
            Task { @MainActor in self.resolve(nil, id: request.id) }
        }
        guard let pin, active, !Task.isCancelled else { throw CancellationError() }
        return pin
    }

    func resolve(_ pin: String?, id: UUID) {
        guard challenge?.id == id else { return }
        let response = continuation
        continuation = nil
        challenge = nil
        response?.resume(returning: pin)
    }

    func cancel() {
        active = false
        if let request = challenge { resolve(nil, id: request.id) }
    }
}

private struct SyncPasskeyPINSheet: View {
    let prompt: SyncPasskeyPINPrompt
    let request: SyncPasskeyPINPrompt.Request
    @State private var pin = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: request.label)
                    SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
            }
            .formStyle(.grouped)
            .navigationTitle(.siloSyncProfileVerifyMain)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) { prompt.resolve(nil, id: request.id) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.commonDone) {
                        prompt.resolve(pin, id: request.id)
                        pin = ""
                    }
                    .disabled(!SyncProfiles.validPIN(pin))
                }
            }
        }
        .privacySensitive()
        .environment(\.isEnabled, true)
        .onDisappear {
            pin = ""
            prompt.resolve(nil, id: request.id)
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 240)
        #endif
    }
}

private struct SyncPasskeyPINPresenter: ViewModifier {
    let prompt: SyncPasskeyPINPrompt
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { prompt.challenge }, set: { _ in })) { request in
                SyncPasskeyPINSheet(prompt: prompt, request: request)
            }
            .onChange(of: phase) { _, newValue in if newValue == .background { prompt.cancel() } }
            .onDisappear { prompt.cancel() }
    }
}

extension View {
    func syncPasskeyPINPrompt(_ prompt: SyncPasskeyPINPrompt) -> some View {
        modifier(SyncPasskeyPINPresenter(prompt: prompt))
    }
}
#endif
