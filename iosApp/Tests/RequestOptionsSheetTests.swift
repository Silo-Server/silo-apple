#if !os(macOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// The request options sheet on screen, for behavior only the view has.
@MainActor
final class RequestOptionsSheetTests: XCTestCase {
    private let stub = APIv2TestStub()

    private static let selection = #"{"id":"one","version":"automatic","result_labels":["Dub","Original"],"status":"pending","requested_by_viewer":true,"following":true,"can_cancel":true}"#

    private static let versions = #"""
    {"offer":"","options":[],"versions":[
      {"version":"standard","offer":"hd","options":[],"requires_approval":false},
      {"version":"uhd","offer":"4k","options":[],"requires_approval":false}]}
    """#

    /// A title with one pending request the profile made and can still edit.
    private func loadedModel(
        offering offer: String = #"{"offer":"","options":[],"selections":[\#(selection)]}"#
    ) async throws -> RequestDetailViewModel {
        let name = "RequestOptionsSheetTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let shared = SharedDefaults.shared
        let savedProfile = shared.string(forKey: SharedStorage.profileIdKey)
        shared.set("profile-one", forKey: SharedStorage.profileIdKey)
        RequestsEventBus.shared.reset()
        addTeardownBlock { @MainActor in
            UserDefaults().removePersistentDomain(forName: name)
            shared.set(savedProfile, forKey: SharedStorage.profileIdKey)
            RequestsEventBus.shared.reset()
        }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://requests.example")
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId("profile-one")
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        let features = RequestsFeatureStore(api: api)
        stub.reply(200, #"""
        {"requests_enabled":true,"state":"available","allowed":true,
         "request_options_supported":true,"request_selections_supported":true}
        """#)
        await features.refresh()
        stub.reply(path: "/api/v2/requests/detail/movie/949", 200, #"""
        {"media_type":"movie","tmdb_id":949,"title":"Heat","availability":"missing",
         "request":{"status":"pending","requestable":false,"reason":"already_requested","request_id":"one"}}
        """#)
        stub.reply(path: "/api/v2/requests/options/movie/949", 200, offer)
        stub.reply(path: "/api/v2/requests/mine", 200, #"""
        {"items":[{"id":"one","media_type":"movie","tmdb_id":949,"title":"Heat","status":"pending","outcome":"active",
          "requested_by_profile_id":"profile-one","targets":[],
          "created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}]}
        """#)
        let model = RequestDetailViewModel(mediaType: .movie, tmdbId: 949, api: api,
                                           cache: RequestDetailCache(), features: features)
        await model.load()
        return model
    }

    private func show(_ model: RequestDetailViewModel) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: RequestOptionsView(model: model))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }
        return window
    }

    private func wait(for condition: () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    /// The options read again while a choice is being sent: the sheet keeps
    /// showing, and accepting nothing but, what was sent.
    func testTheDraftStaysAsSentUntilTheAnswer() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel(offering: Self.versions)
        let window = show(model)
        func choice(_ version: String) -> NSObject? {
            window.layoutIfNeeded()
            let label = RequestVersionLabel.text(version)
            return HostedAccessibility.labelledNodes(window).first {
                $0.label == label && $0.node.accessibilityTraits.contains(.button)
            }?.node
        }
        func isChosen(_ version: String) -> Bool { choice(version)?.accessibilityTraits.contains(.selected) == true }
        let shown = try await wait { choice("uhd") != nil }
        XCTAssertTrue(shown)
        _ = choice("uhd")?.accessibilityActivate()
        let chosen = try await wait { isChosen("uhd") }
        XCTAssertTrue(chosen)

        stub.reply(path: "/api/v2/requests", 429, "{}")
        stub.hold(path: "/api/v2/requests")
        let settings = try XCTUnwrap(model.offer?.settings(version: "uhd"))
        let submit = Task { await model.submit(settings: settings, seasons: []) }
        await stub.waitUntilHeld()
        await model.load()
        XCTAssertTrue(model.isSubmitting)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(isChosen("uhd"), "a new offer must not replace the draft being sent")
        _ = choice("standard")?.accessibilityActivate()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(isChosen("uhd"), "a press must not change the draft being sent")

        stub.release()
        await submit.value
        for _ in 0..<100 where model.isSubmitting { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(isChosen("uhd"), "the new offer still allows the refused choice")
    }

    /// The title is read again while the person is still choosing.
    func testANewOfferKeepsTheChoicesItStillAllows() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel(offering: Self.versions)
        let window = show(model)
        func node(_ label: String) -> NSObject? {
            window.layoutIfNeeded()
            return HostedAccessibility.labelledNodes(window).first { $0.label == label }?.node
        }
        let uhd = RequestVersionLabel.text("uhd")
        let changed = AppLanguage.string(.errorPreconditionFailed)
        func isChosen() -> Bool { node(uhd)?.accessibilityTraits.contains(.selected) == true }
        let shown = try await wait { node(uhd) != nil }
        XCTAssertTrue(shown)
        _ = node(uhd)?.accessibilityActivate()
        let chosen = try await wait { isChosen() }
        XCTAssertTrue(chosen)

        stub.reply(path: "/api/v2/requests/options/movie/949", 200,
                   Self.versions.replacingOccurrences(of: #""offer":"4k""#, with: #""offer":"4k-new""#))
        await model.load()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(isChosen())
        XCTAssertNil(node(changed))

        stub.reply(path: "/api/v2/requests/options/movie/949", 200, #"""
        {"offer":"","options":[],"versions":[{"version":"standard","offer":"hd","options":[],"requires_approval":false}]}
        """#)
        await model.load()
        let dropped = try await wait { node(uhd) == nil && node(changed) != nil }
        XCTAssertTrue(dropped, "the sheet says that a choice is gone")
    }

    func testBackFromAnEditThatIsStillLoadingReturnsToTheChoices() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel(offering: Self.versions)
        let window = show(model)
        func button(_ label: String) -> NSObject? {
            window.layoutIfNeeded()
            return HostedAccessibility.labelledNodes(window).first {
                $0.label.contains(label) && $0.node.accessibilityTraits.contains(.button)
            }?.node
        }
        let uhd = RequestVersionLabel.text("uhd")
        let shown = try await wait { button(uhd) != nil }
        XCTAssertTrue(shown)
        stub.hold(path: "/api/v2/requests/one/options")
        _ = button(AppLanguage.string(.requestsPlanSettings))?.accessibilityActivate()
        await stub.waitUntilHeld()
        let editing = try await wait { button(uhd) == nil && button(AppLanguage.string(.commonBack)) != nil }
        XCTAssertTrue(editing)
        _ = button(AppLanguage.string(.commonBack))?.accessibilityActivate()
        let returned = try await wait { button(uhd) != nil }
        XCTAssertTrue(returned)
        stub.release()
    }

    /// A withdrawn copy leaves the sheet; one an admin closed stays listed.
    func testAWithdrawnCopyIsNotListed() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel(offering: Self.versions)
        func record(_ id: String, folder: String, targets: String) -> String {
            #"""
            {"id":"\#(id)","media_type":"movie","tmdb_id":949,"title":"Heat","status":"pending","outcome":"cancelled",
             "requested_by_profile_id":"profile-one","targets":\#(targets),
             "options":[{"label":"Library folder","value_label":"\#(folder)"}],
             "created_at":"2026-01-02T03:04:05.000Z","updated_at":"2026-01-02T03:04:05.000Z"}
            """#
        }
        let closed = record("closed", folder: "Closed folder", targets: #"[{"status":"failed","closed":true}]"#)
        stub.reply(path: "/api/v2/requests/mine", 200,
                   #"{"items":[\#(record("withdrawn", folder: "Withdrawn folder", targets: "[]")),\#(closed)]}"#)
        await model.load()
        XCTAssertEqual(model.titleRecords.count, 2)
        let window = show(model)
        func shows(_ text: String) -> Bool {
            window.layoutIfNeeded()
            return HostedAccessibility.labelledNodes(window).contains { $0.label.contains(text) }
        }
        let listed = try await wait { shows("Closed folder") }
        XCTAssertTrue(listed)
        XCTAssertFalse(shows("Withdrawn folder"))
    }

    /// The options already omit the withdrawn copy, but its record remains.
    func testACopyWhoseCancelIsInDoubtShowsNoSettings() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel()
        let window = show(model)
        func offers(_ action: LocalizedStringResource) -> Bool {
            window.layoutIfNeeded()
            let text = AppLanguage.string(action)
            return HostedAccessibility.labelledNodes(window).contains {
                $0.label.contains(text) && $0.node.accessibilityTraits.contains(.button)
            }
        }
        let shown = try await wait { offers(.requestsPlanSettings) && offers(.requestsActionCancel) }
        XCTAssertTrue(shown)
        stub.sequence(path: "/api/v2/requests/selections/one/cancel", [.failure(URLError(.networkConnectionLost))])
        stub.reply(path: "/api/v2/requests/options/movie/949", 200, Self.versions)
        stub.hold(path: "/api/v2/requests/mine")
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        let cancel = Task { await model.changeSelection(selection) }
        await stub.waitUntilHeld()
        let refreshed = try await wait { !model.isSubmitting && model.offer != nil }
        XCTAssertTrue(refreshed)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(offers(.requestsPlanSettings))
        XCTAssertFalse(offers(.requestsActionCancel))
        stub.release()
        await cancel.value
        let settled = try await wait { offers(.requestsPlanSettings) }
        XCTAssertTrue(settled, "the list still shows the copy active")
    }

    #if os(iOS)
    func testAFailedEditReadStillOffersTheWayBack() async throws {
        HostedAccessibility.setAccessibilityRuntimeEnabled?(true)
        defer { HostedAccessibility.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel()
        let window = show(model)
        func node(_ text: String) -> NSObject? {
            window.layoutIfNeeded()
            return HostedAccessibility.labelledNodes(window).first { $0.label.contains(text) }?.node
        }
        let settings = AppLanguage.string(.requestsPlanSettings)
        let shown = try await wait { node(settings) != nil }
        XCTAssertTrue(shown)
        XCTAssertNotNil(node("Dub + Original"), "a provider result is named, not called Automatic")

        stub.reply(path: "/api/v2/requests/one/options", 409, #"""
        {"type":"https://siloserver.org/docs/api/v2/problems/conflict","title":"T","status":409,
         "detail":"Already sent","instance":"urn:silo:request:1"}
        """#)
        XCTAssertEqual(node(settings)?.accessibilityActivate(), true)
        let failed = try await wait { node("Already sent") != nil }
        XCTAssertTrue(failed)
        XCTAssertNotNil(node(AppLanguage.string(.commonBack)))
    }
    #endif

    #if os(tvOS)
    func testTheSheetKeepsFocusWhileARequestIsSent() async throws {
        let model = try await loadedModel()
        let window = show(model)
        func focused() -> UIFocusItem? { UIFocusSystem.focusSystem(for: window)?.focusedItem }
        // A scene has one focused item across its windows, and the host app's
        // own controls would compete with the sheet for it.
        let others = window.windowScene?.windows.filter { $0 !== window && !$0.isHidden } ?? []
        others.forEach { $0.isHidden = true }
        addTeardownBlock { @MainActor in others.forEach { $0.isHidden = false } }
        let landed = try await wait { focused().map(window.contains) == true }
        XCTAssertTrue(landed)
        let before = try XCTUnwrap(focused())
        stub.reply(path: "/api/v2/requests/selections/one/cancel", 500, "{}")
        stub.hold(path: "/api/v2/requests/selections/one/cancel")
        let selection = try XCTUnwrap(model.offer?.selections?.first)
        let cancel = Task { await model.changeSelection(selection) }
        await stub.waitUntilHeld()
        XCTAssertTrue(model.isSubmitting)
        // Focus rests on a disabled control until the next update, so ask for
        // one once the sheet has redrawn.
        try await Task.sleep(for: .milliseconds(500))
        window.rootViewController?.setNeedsFocusUpdate()
        window.rootViewController?.updateFocusIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let during = focused()
        XCTAssertTrue(during === before, "\(String(describing: during)) took focus from \(before)")
        XCTAssertEqual(during?.canBecomeFocused, true)
        stub.release()
        await cancel.value
    }
    #endif
}
#endif
