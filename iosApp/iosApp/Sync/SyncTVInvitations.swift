#if os(tvOS)
import SwiftUI

/// One pending Silo Sync TV invitation uniquely identified across all live inbox slots.
struct SyncTVInvitationItem: Identifiable, Equatable, Hashable {
    let slotID: String
    let offer: SyncTVSlot.Offer

    var id: String { "\(slotID)/\(offer.id)" }
    var dialogTitle: String { offer.label + " · " + offer.endpoint }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.slotID == rhs.slotID && lhs.offer == rhs.offer
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(slotID)
        hasher.combine(offer.id)
    }
}

/// Pure tvOS Silo Sync status and invitation focus-recovery helpers.
enum SyncTVSyncStatus {
    /// Active invitations from open inbox slots, preserving slot order.
    static func invitations(from slots: [SyncTVSlot]) -> [SyncTVInvitationItem] {
        slots.filter { $0.closed != true }.flatMap { slot in
            slot.offers.map { SyncTVInvitationItem(slotID: slot.id, offer: $0) }
        }
    }

    /// True only while at least one non-closed inbox slot still owns live sessions.
    static func hasLivePairing(in slots: [SyncTVSlot]) -> Bool {
        slots.contains { $0.closed != true && !$0.sessions.isEmpty }
    }

    /// Closing an invitation reader does not sign out its existing accounts.
    static func hasClosedPairing(in slots: [SyncTVSlot]) -> Bool {
        slots.contains { $0.closed == true && !$0.sessions.isEmpty }
    }

    /// Summary label for the Apple TV Settings Server pane.
    static func settingsValue(slots: [SyncTVSlot], refreshFailed: Bool = false) -> LocalizedStringResource {
        if !invitations(from: slots).isEmpty { return .siloSyncTvInvitations }
        if refreshFailed { return .siloSyncTvInvitationsUnavailable }
        if hasLivePairing(in: slots) { return .siloSyncTvConnected }
        return hasClosedPairing(in: slots) ? .siloSyncTvInvitationsUnavailable : .settingsGeneralNotPaired
    }

    /// When a focused invitation disappears, choose the adjacent surviving invitation
    /// (same index if available, else the previous one), or nil if none remain.
    static func fallbackInvitationID(
        afterRemoving removedID: String,
        previous: [SyncTVInvitationItem],
        remaining: [SyncTVInvitationItem]
    ) -> String? {
        guard !remaining.isEmpty else { return nil }
        if remaining.contains(where: { $0.id == removedID }) { return removedID }
        if let oldIndex = previous.firstIndex(where: { $0.id == removedID }) {
            let clamped = min(oldIndex, remaining.count - 1)
            return remaining[clamped].id
        }
        return remaining.first?.id
    }
}

private struct SyncTVInvitationDialogModifier: ViewModifier {
    @Binding var selection: SyncTVInvitationItem?
    let inboxes: SyncTVInboxes
    let onAccepted: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            Text(verbatim: selection?.dialogTitle ?? ""),
            isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } }),
            titleVisibility: .visible,
            presenting: selection
        ) { item in
            Button(.siloSyncAccept) {
                Task {
                    await inboxes.decide(item.slotID, offer: item.offer, accept: true)
                    onAccepted()
                }
            }
            Button(.siloSyncDecline, role: .destructive) {
                Task {
                    await inboxes.decide(item.slotID, offer: item.offer, accept: false)
                }
            }
            Button(.siloSyncSetupLater, role: .cancel) {}
        }
    }
}

extension View {
    func syncTVInvitationDialog(
        selection: Binding<SyncTVInvitationItem?>,
        inboxes: SyncTVInboxes,
        onAccepted: @escaping () -> Void
    ) -> some View {
        modifier(SyncTVInvitationDialogModifier(selection: selection, inboxes: inboxes, onAccepted: onAccepted))
    }
}
#endif
