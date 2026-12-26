#if os(macOS)
import AppKit

/// Holds a quit for the playing title's position and its plan's summary.
/// Players send both as the app is asked to quit, and the app waits up to
/// ``PlanSummaryJournal/quitWait`` for what is on its way. A summary that
/// doesn't make it is kept on the device and sent at the next launch.
@MainActor
final class SiloMacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // The main window is the only window (see `MacAppCommands`); window
        // tabs would add a New Tab button that opens a second one.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NotificationCenter.default.post(name: PlanSummaryJournal.appWillQuit, object: nil)
        let journal = PlanSummaryJournal.shared
        guard journal.holdsQuit else { return .terminateNow }
        Task {
            await journal.waitToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
#endif
