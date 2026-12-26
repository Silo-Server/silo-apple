#if !os(tvOS)
import SwiftUI

/// Download preferences: Wi-Fi-only, default quality, watched cleanup &
/// subscription defaults, and storage management.
struct DownloadsSettingsView: View {
    @Bindable private var settings = DownloadSettings.shared
    @Environment(\.locale) private var locale
    private var manager: DownloadManager { DownloadManager.shared }
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showStorageLimits = false
    @State private var pendingStorageLimit = 0
    #endif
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
        .onChange(of: settings.deviceStorageGB) { _, _ in manager.storageLimitChanged() }
        .task {
            await manager.refreshSpace()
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
            }
        }
    }

    private var storageLimitRow: some View {
        #if os(iOS)
        Button {
            pendingStorageLimit = settings.deviceStorageGB
            showStorageLimits = true
        } label: {
            SettingsLabelValue {
                Text(.downloadsDeviceStorageLimit)
                    .font(.body.weight(.medium))
            } value: {
                HStack(spacing: 6) {
                    storageLimitLabel(settings.deviceStorageGB)
                        .monospacedDigit()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            .foregroundStyle(Color.siloSettingsTextPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showStorageLimits) {
            NavigationStack {
                storageLimitPicker(selection: $pendingStorageLimit)
                    .pickerStyle(.wheel)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { SettingsBackdrop() }
                    .navigationTitle(Text(.downloadsDeviceStorageLimit))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(.commonCancel) { showStorageLimits = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(.commonDone) {
                                settings.deviceStorageGB = pendingStorageLimit
                                showStorageLimits = false
                            }
                        }
                    }
            }
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(300)])
            .presentationDragIndicator(.visible)
        }
        #else
        storageLimitPicker(selection: $settings.deviceStorageGB)
            .pickerStyle(.menu)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
        #endif
    }

    private func storageLimitPicker(selection: Binding<Int>) -> some View {
        Picker(selection: selection) {
            ForEach(DownloadSettings.storageLimitsGB(including: settings.deviceStorageGB), id: \.self) { limit in
                storageLimitLabel(limit).tag(limit)
            }
        } label: {
            Text(.downloadsDeviceStorageLimit)
        }
    }

    private func storageLimitLabel(_ gigabytes: Int) -> Text {
        if gigabytes == 0 { return Text(.downloadsDeviceStorageUnlimited) }
        return Text(verbatim: AutoDownloadRules.limitText(Int64(gigabytes) * DownloadSettings.bytesPerGB))
    }

    // MARK: - Storage

    private var storageFooter: LocalizedStringResource {
        manager.space.map { .downloadsDeviceStorageHelpReserve(DownloadFormatting.bytes($0.reserve)) } ?? .downloadsDeviceStorageHelp
    }

    private var storageSection: some View {
        TheatreGlassSection(title: .downloadsSettingsStorage, footer: storageFooter) {
            storageLimitRow
            TheatreGlassDivider()

            TheatreGlassInfoRow(
                title: .downloadsSettingsUsed,
                value: .verbatim(DownloadFormatting.bytes(manager.otherDownloadStorage.reduce(manager.totalBytesUsed) { $0 + $1.bytes }))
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
                SettingsLabelValue {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(for: group))
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(detail(for: group))
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }
                } value: {
                    HStack(spacing: 8) {
                        Text(DownloadFormatting.bytes(group.bytes))
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                        Button(role: .destructive) {
                            pendingOtherRemoval = group
                        } label: {
                            Text(.downloadsSettingsRemove)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.siloSettingsDanger)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.siloSettingsDanger.opacity(0.14), in: Capsule(style: .continuous))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(.downloadsSettingsRemove) + Text(" ") + Text(title(for: group)))
                    }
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
