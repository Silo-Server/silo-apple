import SwiftUI

extension View {
    /// Keeps a mounted Not interested list in step with marks changed
    /// elsewhere: in this app through `.notInterestedMarkChanged`, and on the
    /// profile's other clients through the realtime `user_state.changed`
    /// event with `change: "not_interested"`. The socket stays open only
    /// while the app is active; returning to the app and each new
    /// subscription refresh once to cover what was missed, so the list
    /// catches up even when the socket can't connect. An event names its
    /// title, so a clear (this device's own echoed back included) only drops
    /// the row, and only a mark the list lacks, or one that arrives while a
    /// refresh is reading, reads it again.
    func notInterestedListSync(_ model: NotInterestedListModel) -> some View {
        modifier(NotInterestedListSyncModifier(model: model))
    }
}

private struct NotInterestedListSyncModifier: ViewModifier {
    let model: NotInterestedListModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingRefresh: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .notInterestedMarkChanged)) { note in
                // The list's own Show in Recommendations already applied its outcome.
                guard (note.object as? NotInterestedListModel) !== model,
                      let contentId = note.userInfo?[NotInterestedSync.contentIdKey] as? String,
                      let marked = note.userInfo?[NotInterestedSync.markedKey] as? Bool else { return }
                Task { await model.markChanged(contentId: contentId, marked: marked) }
            }
            // Return to the server even if the socket is unavailable.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { scheduleRefresh() }
            }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await HomeWatchStateRealtime.observe(changes: ["not_interested"]) { change in
                    guard let id = change?.contentID, let marked = change?.notInterested else {
                        scheduleRefresh()
                        return
                    }
                    if !marked {
                        model.clearedElsewhere(contentId: id)
                    } else if model.needsRead(forMarkOf: id) {
                        scheduleRefresh()
                    }
                }
            }
            .onDisappear {
                pendingRefresh?.cancel()
                pendingRefresh = nil
            }
    }

    /// Several events in a burst (a few titles cleared on the web) read the
    /// list once.
    private func scheduleRefresh() {
        guard pendingRefresh == nil else { return }
        pendingRefresh = Task {
            try? await Task.sleep(for: .milliseconds(600))
            pendingRefresh = nil
            guard !Task.isCancelled else { return }
            await model.refresh()
        }
    }
}
