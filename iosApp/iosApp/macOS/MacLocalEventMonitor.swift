#if os(macOS)
import AppKit
import SwiftUI

/// An `NSEvent` local monitor whose handler runs on the main actor. Return
/// the event to pass it on, or nil to use it up.
@MainActor
final class MacLocalEventMonitor {
    private var token: Any?

    init(matching mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> NSEvent?) {
        token = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            let input = MainThreadEvent(value: event)
            return MainActor.assumeIsolated {
                MainThreadEvent(value: input.value.flatMap(handler))
            }.value
        }
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }

    /// AppKit runs local monitors on the main thread, so the event never
    /// leaves it; the box only carries it into the main-actor closure.
    private struct MainThreadEvent: @unchecked Sendable {
        let value: NSEvent?
    }
}

/// Owns a local event monitor while attached to a window. Return true from
/// the handler to consume an event belonging to that window.
struct MacWindowEventMonitor: NSViewRepresentable {
    let matching: NSEvent.EventTypeMask
    let handle: @MainActor (NSEvent, NSWindow) -> Bool

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.handle = handle
        nsView.matching = matching
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    final class MonitorView: NSView {
        var handle: @MainActor (NSEvent, NSWindow) -> Bool = { _, _ in false }
        var matching: NSEvent.EventTypeMask = [] {
            didSet { if oldValue != matching { updateMonitor() } }
        }
        private var monitor: MacLocalEventMonitor?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMonitor()
        }

        private func updateMonitor() {
            stopMonitoring()
            guard window != nil, !matching.isEmpty else { return }
            monitor = MacLocalEventMonitor(matching: matching) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                return self.handle(event, window) ? nil : event
            }
        }

        func stopMonitoring() {
            monitor?.stop()
            monitor = nil
        }
    }
}
#endif
