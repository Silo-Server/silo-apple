#if !os(tvOS)
import SwiftUI

/// Keep the current login in view, then show the results while the
/// encrypted list is saved. Only activation can turn Sync on.
struct SyncEnrollmentProgress: View {
    let coordinator: SyncEnrollmentCoordinator
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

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
        let progress = coordinator.progress(limit: typeSize.isAccessibilitySize ? 1 : 3)
        VStack(alignment: .leading, spacing: 20) {
            header(progress)
            if !progress.rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(progress.rows) { row in
                        if row.id != progress.rows.first?.id { Divider().padding(.leading, 68) }
                        account(row)
                    }
                }
                .background(.white.opacity(0.08), in: .rect(cornerRadius: 20))
                .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.14)) }
            }
            if progress.attention > 0 {
                let title = AppLanguage.string(.siloSyncAttention, locale: locale)
                let count = LocaleFormat.integer(progress.attention, locale: locale)
                Label {
                    Text(verbatim: title + " · " + count)
                } icon: { Image(systemName: "exclamationmark.circle.fill") }
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            } else if !typeSize.isAccessibilitySize || progress.rows.isEmpty {
                Label(.siloSyncSetupPrivacy, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func header(_ progress: SyncEnrollmentCoordinator.Progress) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 12) {
                Image("SiloMark")
                    .resizable().scaledToFit().frame(height: 34)
                    .accessibilityHidden(true)
                Text(progress.index == nil ? LocalizedStringResource.settingsSaving : .siloSyncAddingLogin)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if let index = progress.index, progress.total > 1 {
                    Text(verbatim: "\(LocaleFormat.integer(index + 1, locale: locale)) / \(LocaleFormat.integer(progress.total, locale: locale))")
                } else if progress.index == nil {
                    if progress.total > progress.rows.count {
                        Label {
                            Text(verbatim: LocaleFormat.integer(progress.total, locale: locale))
                        } icon: { Image(systemName: "person.2") }
                        .accessibilityLabel(Text(.siloSyncSetupIncluded))
                        .accessibilityValue(Text(verbatim: LocaleFormat.integer(progress.total, locale: locale)))
                    }
                    ProgressView().tint(.white).accessibilityHidden(true)
                }
            }
            .font(.subheadline.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.8))
            .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func account(_ row: SyncEnrollmentAccountRow) -> some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize {
                Text(verbatim: String(row.username.prefix(1)).uppercased())
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .background(Color.siloIconTile.gradient, in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.14)) }
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.username).font(.headline)
                Text(verbatim: row.serverName).font(.subheadline).foregroundStyle(.white.opacity(0.76))
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            status(row).frame(minWidth: 24).font(.title3)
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
                Image(systemName: "clock").accessibilityLabel(Text(.requestsShortPending))
            case nil:
                Image(systemName: "circle").foregroundStyle(.white.opacity(0.5))
                    .accessibilityLabel(Text(.downloadsStatusQueued))
            default:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    .accessibilityLabel(Text(.siloSyncAttention))
            }
        }
    }
}
#endif
