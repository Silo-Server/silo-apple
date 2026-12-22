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

    /// A title with one pending request the profile made and can still edit.
    private func loadedModel() async throws -> RequestDetailViewModel {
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
        stub.reply(path: "/api/v2/requests/options/movie/949", 200,
                   #"{"offer":"","options":[],"selections":[\#(Self.selection)]}"#)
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

    #if os(iOS)
    func testAFailedEditReadStillOffersTheWayBack() async throws {
        ArtworkPlaceholderAccessibilityTests.setAccessibilityRuntimeEnabled?(true)
        defer { ArtworkPlaceholderAccessibilityTests.setAccessibilityRuntimeEnabled?(false) }
        let model = try await loadedModel()
        let window = show(model)
        func node(_ text: String) -> NSObject? {
            window.layoutIfNeeded()
            return ArtworkPlaceholderAccessibilityTests.labelledNodes(window).first { $0.label.contains(text) }?.node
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
        let landed = try await wait { focused() != nil }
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
