#if !os(tvOS)
import SwiftUI

/// Download preferences: Wi-Fi-only, default quality, watched cleanup &
/// subscription defaults, and storage management.
struct DownloadsSettingsView: View {
    @Bindable private var settings = DownloadSettings.shared
    @Environment(\.locale) private var locale
    private var manager: DownloadManager { DownloadManager.shared }
    @State private var showDeleteAllConfirm = false
    @State private var pendingOtherRemoval: DownloadStorageReclaim.OtherStorage?

    private var formats: [DownloadFormat] {
        let available = manager.availableFormats
        return available.isEmpty ? [.original] : available
    }

    private var selectedFormatLabel: LocalizedStringResource {
        let selected = DownloadFormat(rawValue: settings.preferredFormat) ?? .original
        return .verbatim(manager.capability?.label(for: selected) ?? selected.displayName)
    }

    private var formatChoices: [SettingsChoice] {
        formats.map { format in
            let label = manager.capability?.label(for: format) ?? format.displayName
            return SettingsChoice(id: format.rawValue, label: .verbatim(label))
        }
    }

    /// The server on this device the group belongs to, if any.
    private func server(for group: DownloadStorageReclaim.OtherStorage) -> ServerEntry? {
        ServerRegistry.shared.entry(with: group.folderName)
    }

    private func title(for group: DownloadStorageReclaim.OtherStorage) -> String {
        server(for: group)?.displayName ?? group.serverURL
            ?? AppLanguage.string(.downloadsSettingsUnrecognizedData, locale: locale)
    }

    private func detail(for group: DownloadStorageReclaim.OtherStorage) -> LocalizedStringResource {
        if group.isActiveServer { return .downloadsSettingsOtherProfiles }
        if server(for: group) != nil { return .downloadsSettingsOtherServer }
        return group.serverURL == nil ? .downloadsSettingsOldVersion : .downloadsSettingsRemovedServer
    }

    /// Spells out when the data belongs to a profile or server the user can
    /// still switch to: its downloads go, and may download again later.
    private func removalMessage(for group: DownloadStorageReclaim.OtherStorage) -> LocalizedStringResource {
        if group.isActiveServer { return .downloadsSettingsRemoveOtherProfilesMessage }
        if server(for: group) != nil { return .downloadsSettingsRemoveOtherServerMessage }
        return .downloadsSettingsRemoveUnusedMessage
    }

    var body: some View {
        TheatreGlassScrollPage {
            transfersSection
            watchedAndSubscriptionsSection
            storageSection

            if !manager.otherDownloadStorage.isEmpty {
                otherStorageSection
            }

            if manager.heldProgressCount > 0 {
                offlineProgressSection
            }
        }
        .settingsPage(title: .settingsCategoryDownloads)
        .task {
            await manager.refreshOtherDownloadStorage()
            // The quality picker is hidden when the cached capability only
            // offers one preset; re-fetch so permission changes show up here
            // without waiting for the next app foreground.
            await manager.refreshCapability()
        }
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .alert(
            Text(.downloadsSettingsRemoveAllTitle),
            isPresented: $showDeleteAllConfirm
        ) {
            Button(role: .destructive) {
                manager.deleteDownloads(ids: manager.records.map(\.id))
            } label: {
                Text(.downloadsSettingsRemoveAllConfirm)
            }
            Button(role: .cancel) {} label: { Text(.commonCancel) }
        }
        .alert(
            pendingOtherRemoval.map { Text(.downloadsSettingsRemoveOtherTitle(title(for: $0))) } ?? Text(verbatim: ""),
            isPresented: Binding(
                get: { pendingOtherRemoval != nil },
                set: { if !$0 { pendingOtherRemoval = nil } }
            ),
            presenting: pendingOtherRemoval
        ) { group in
            Button(role: .destructive) {
                Task { await manager.removeOtherDownloadStorage(group) }
            } label: {
                Text(.downloadsSettingsRemove)
            }
            Button(role: .cancel) {} label: { Text(.commonCancel) }
        } message: { group in
            Text(removalMessage(for: group))
        }
    }

    // MARK: - Transfers

    private var transfersSection: some View {
        TheatreGlassSection(title: .downloadsSettingsTitle) {
            TheatreGlassToggleRow(
                title: .downloadsSettingsWifiOnly,
                isOn: $settings.wifiOnly
            )

            if formats.count > 1 {
                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .downloadsSettingsQuality,
                    subtitle: .settingsDownloadsQualityFooter,
                    value: selectedFormatLabel,
                    options: formatChoices,
                    selection: $settings.preferredFormat
                )
            }
        }
    }

    // MARK: - Watched & subscriptions

    private var watchedAndSubscriptionsSection: some View {
        TheatreGlassSection(title: .downloadsSettingsCleanup) {
            TheatreGlassToggleRow(
                title: .settingsDownloadsSuggestRemovingWatched,
                subtitle: .settingsDownloadsSuggestRemovingWatchedCaption,
                isOn: Binding(
                    get: { !settings.keepWatchedDownloads },
                    set: { settings.keepWatchedDownloads = !$0 }
                )
            )

            if manager.canMonitorSeries {
                TheatreGlassDivider()

                TheatreGlassToggleRow(
                    title: .settingsDownloadsAutoDeleteNewSubscriptions,
                    subtitle: .settingsDownloadsAutoDeleteNewSubscriptionsCaption,
                    isOn: $settings.defaultDeleteWatched
                )

                TheatreGlassDivider()

                storageLimitRow
            }
        }
    }

    private var storageLimitRow: some View {
        HStack(spacing: 12) {
            Group {
                if settings.defaultMaxStorageGB == 0 {
                    Text(.downloadsSettingsStorageLimitUnlimited)
                } else {
                    Text(.downloadsSettingsStorageLimitGb(LocaleFormat.integer(settings.defaultMaxStorageGB)))
                }
            }
            .font(.system(size: 14, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(Color.siloSettingsTextPrimary)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                storageStepButton(
                    systemImage: "minus",
                    disabled: settings.defaultMaxStorageGB <= 0
                ) {
                    settings.defaultMaxStorageGB = max(0, settings.defaultMaxStorageGB - 5)
                }

                storageStepButton(
                    systemImage: "plus",
                    disabled: settings.defaultMaxStorageGB >= 1000
                ) {
                    settings.defaultMaxStorageGB = min(1000, settings.defaultMaxStorageGB + 5)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: 46)
    }

    private func storageStepButton(
        systemImage: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(disabled ? Color.siloSettingsTextTertiary : Color.siloSettingsTextPrimary)
                .frame(width: 28, height: 28)
                .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Storage

    private var storageSection: some View {
        TheatreGlassSection(title: .downloadsSettingsStorage) {
            TheatreGlassInfoRow(
                title: .downloadsSettingsUsed,
                value: .verbatim(DownloadFormatting.bytes(manager.totalBytesUsed))
            )

            if manager.hasRecords {
                TheatreGlassDivider()

                TheatreGlassActionRow(
                    title: .downloadsSettingsRemoveAll,
                    isDestructive: true
                ) {
                    showDeleteAllConfirm = true
                }
            }
        }
    }

    private var otherStorageSection: some View {
        TheatreGlassSection(
            title: .downloadsSettingsOtherData,
            footer: .downloadsSettingsOtherDataFooter
        ) {
            ForEach(Array(manager.otherDownloadStorage.enumerated()), id: \.element.id) { index, group in
                if index > 0 {
                    TheatreGlassDivider()
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(for: group))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(detail(for: group))
                            .font(.system(size: 12))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }
                    Spacer(minLength: 8)
                    Text(DownloadFormatting.bytes(group.bytes))
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                    Button(role: .destructive) {
                        pendingOtherRemoval = group
                    } label: {
                        Text(.downloadsSettingsRemove)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.siloSettingsDanger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.siloSettingsDanger.opacity(0.14), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
        }
    }

    private var offlineProgressSection: some View {
        TheatreGlassSection(
            title: .downloadsSettingsOfflineProgress,
            footer: .downloadsSettingsHeldProgressFooter(
                count: manager.heldProgressCount,
                LocaleFormat.integer(manager.heldProgressCount)
            )
        ) {
            TheatreGlassActionRow(
                title: .downloadsSettingsDiscardHeld,
                isDestructive: true
            ) {
                manager.discardHeldProgress()
            }
        }
    }
}
#endif
