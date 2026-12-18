#if !os(tvOS)
import SwiftUI

/// Show which account is being added, then keep the results visible while
/// the encrypted list is saved. Only the last step can turn Sync on.
struct SyncEnrollmentProgress: View {
    let coordinator: SyncEnrollmentCoordinator
    @Environment(\.locale) private var locale

    static var backdrop: some View {
        ZStack {
            Color.black
            BrandLightLayer(stage: 0.42, drifts: false)
            MarqueeGrain()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    var body: some View {
        let rows = coordinator.trackedRows
        let index = coordinator.activeIndex
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image("SiloMark")
                    .resizable().scaledToFit().frame(height: 34)
                    .accessibilityHidden(true)
                Text(index == nil ? LocalizedStringResource.settingsSaving : .siloSyncAddingLogin)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let index, rows.count > 1 {
                    Text(verbatim: "\(LocaleFormat.integer(index + 1, locale: locale)) / \(LocaleFormat.integer(rows.count, locale: locale))")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                } else if index == nil {
                    ProgressView().tint(.white).accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if !rows.isEmpty {
                // Keep the current account in view without scrolling past
                // finished rows on a phone or when the text size is large.
                let start = max(0, min((index ?? rows.count) - 1, rows.count - 3))
                let visible = rows.dropFirst(start).prefix(3)
                VStack(spacing: 0) {
                    ForEach(visible) { row in
                        if row.id != visible.first?.id { Divider().padding(.leading, 68) }
                        account(row)
                    }
                }
                .background(.white.opacity(0.08), in: .rect(cornerRadius: 20))
                .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.14)) }
            }

            Label(.siloSyncSetupPrivacy, systemImage: "lock.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func account(_ row: SyncEnrollmentAccountRow) -> some View {
        HStack(spacing: 12) {
            MarqueeServerMark(name: row.serverName, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.username).font(.headline)
                Text(verbatim: row.serverName).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            status(row).frame(width: 24).font(.title3)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func status(_ row: SyncEnrollmentAccountRow) -> some View {
        if coordinator.currentRow?.id == row.id {
            ProgressView().tint(.white).accessibilityLabel(Text(.siloSyncAddingLogin))
        } else {
            switch coordinator.memberships[row.id] {
            case .enrolled:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityLabel(Text(.siloSyncRestoreReady))
            case .addressOnly:
                Image(systemName: "mappin.circle.fill")
                    .accessibilityLabel(Text(.siloSyncAddressSaved))
            case .publishing:
                Image(systemName: "clock").accessibilityLabel(Text(.siloSyncPendingChanges))
            case nil:
                Image(systemName: "circle").foregroundStyle(.tertiary)
                    .accessibilityLabel(Text(.siloSyncRestorePending))
            default:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    .accessibilityLabel(Text(.siloSyncAttention))
            }
        }
    }
}
#endif
