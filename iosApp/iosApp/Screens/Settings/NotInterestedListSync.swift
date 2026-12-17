import SwiftUI

extension View {
    /// Keeps a mounted Not interested list in step with marks changed
    /// elsewhere: in this app through `.notInterestedMarkChanged`, and on the
    /// profile's other clients through the realtime `user_state.changed`
    /// event with `change: "not_interested"`. The socket stays open only
    /// while the app is active; returning to the app and each new
    /// subscription refresh once to cover what was missed, so the list
    /// catches up even when the socket can't connect. Drop cleared rows
    /// immediately, then reconcile affected snapshots in one batched read.
    func notInterestedListSync(_ model: NotInterestedListModel) -> some View {
        modifier(NotInterestedListSyncModifier(model: model))
    }
}

private struct NotInterestedListSyncModifier: ViewModifier {
    let model: NotInterestedListModel
    @Environment(\.scenePhase) private var scenePhase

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
                if phase == .active { model.scheduleRefresh() }
            }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await HomeWatchStateRealtime.observe(changes: ["not_interested"]) { change in
                    guard let id = change?.contentID, let marked = change?.notInterested else {
                        model.scheduleRefresh()
                        return
                    }
                    if !marked {
                        model.clearedElsewhere(contentId: id)
                    } else if model.needsRead(forMarkOf: id) {
                        model.scheduleRefresh()
                    }
                }
            }
            .onDisappear { model.cancelScheduledRefresh() }
    }
}
