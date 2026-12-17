import XCTest
@testable import Silo

final class ClientLocalSettingsTests: XCTestCase {
    func testDownloadContractPreferencesPersistAndDriveTheirPolicies() throws {
        let suiteName = "client-local-download-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        let settings = DownloadSettings(defaults: defaults)
        XCTAssertEqual(settings.preferredFormat, DownloadFormat.original.rawValue)
        XCTAssertTrue(settings.wifiOnly)
        XCTAssertFalse(settings.keepWatchedDownloads)
        XCTAssertEqual(settings.defaultMaxStorageGB, 0)

        settings.preferredFormat = DownloadFormat.fiveMbps.rawValue
        settings.wifiOnly = false
        settings.keepWatchedDownloads = true
        settings.defaultMaxStorageGB = 375

        let restored = DownloadSettings(defaults: defaults)
        XCTAssertEqual(restored.preferredFormat, DownloadFormat.fiveMbps.rawValue)
        XCTAssertFalse(restored.wifiOnly)
        XCTAssertTrue(restored.keepWatchedDownloads)
        XCTAssertEqual(restored.defaultMaxStorageGB, 375)
        restored.defaultMaxStorageGB = 0
        XCTAssertEqual(DownloadSettings(defaults: defaults).defaultMaxStorageGB, 0)
        XCTAssertEqual(
            restored.resolvedFormat(allowedFormats: [DownloadFormat.fiveMbps.rawValue]),
            DownloadFormat.fiveMbps.rawValue
        )
        XCTAssertEqual(
            restored.resolvedFormat(allowedFormats: [DownloadFormat.original.rawValue]),
            DownloadFormat.original.rawValue,
            "an unavailable saved quality must fall back to a request the server offers"
        )
    }

    func testStorageLimitChoicesPreserveExistingLimitsWithoutDuplicatingUnlimited() {
        let limits = DownloadSettings.storageLimitsGB(including: 0)
        XCTAssertEqual(limits, Array(stride(from: 0, through: 1000, by: 5)))
        XCTAssertEqual(DownloadSettings.storageLimitsGB(including: 1000), limits)
        XCTAssertEqual(DownloadSettings.storageLimitsGB(including: 17).prefix(6), [0, 5, 10, 15, 17, 20])
    }

    func testShowAudiobooksPersistsAtItsInjectedProfileScope() throws {
        let suiteName = "client-local-nav-suite-\(UUID().uuidString)"
        let standardName = "client-local-nav-standard-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let standard = try XCTUnwrap(UserDefaults(suiteName: standardName))
        defer {
            UserDefaults().removePersistentDomain(forName: suiteName)
            UserDefaults().removePersistentDomain(forName: standardName)
        }
        let defaults = SharedDefaults(suite: suite, standard: standard)
        let key = "ios.nav.showAudiobooks.test-server.test-profile"

        let settings = AppNavPreferences(defaults: defaults, storageKey: { key })
        XCTAssertTrue(settings.showAudiobooks, "manifest rev 37 defaults audiobook navigation to on")
        settings.setShowAudiobooks(false)

        let restored = AppNavPreferences(defaults: defaults, storageKey: { key })
        XCTAssertFalse(restored.showAudiobooks)
        XCTAssertTrue(defaults.containsObject(forKey: key))
    }

    @MainActor
    func testMatchDeviceCaptionsOverridesServerAppearanceAndManualEditingTakesBackControl() async throws {
        let harness = try PlayerSettingsHarness()
        var systemAppearance = SubtitleAppearance.default
        systemAppearance.fontSize = .xxlarge
        systemAppearance.fontColor = "#facc15"
        systemAppearance.position = .top
        harness.settings.setSubtitleMatchesSystemAppearance(true)
        harness.settings.subtitleSystemAppearance = systemAppearance
        XCTAssertTrue(harness.settings.subtitleMatchesSystemAppearance)
        XCTAssertEqual(harness.settings.effectiveSubtitleAppearance, systemAppearance)

        var customAppearance = SubtitleAppearance.default
        customAppearance.fontSize = .small
        await harness.settings.setSubtitleAppearance(customAppearance)

        XCTAssertFalse(harness.settings.subtitleMatchesSystemAppearance)
        XCTAssertEqual(harness.settings.effectiveSubtitleAppearance, customAppearance)
    }
}
