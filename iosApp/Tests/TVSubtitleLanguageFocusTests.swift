#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// Always on without a language opens the language list from the Behavior row.
/// Closing the list, with or without a choice, must return focus to that row.
@MainActor
final class TVSubtitleLanguageFocusTests: XCTestCase {
    @Observable
    final class Page {
        var request: Request?
        var focus: TVSettingsDetailFocus?
    }

    struct Request: Identifiable {
        let id = "picker"
        let picker: TVSettingsPickerRequest
    }

    private struct PageView: View {
        let viewModel: SettingsViewModel
        let page: Page
        @FocusState private var focus: TVSettingsDetailFocus?

        var body: some View {
            TVSubtitleSettingsPane(
                viewModel: viewModel,
                previewRange: .constant(.sdr),
                detailFocus: $focus,
                presentPicker: { page.request = Request(picker: $0) },
                presentResetConfirmation: {}
            )
            .onAppear { focus = .subtitleBehavior }
            .onChange(of: focus, initial: true) { _, value in page.focus = value }
            .tvFocusCover(item: page.request) { request in
                TVSettingsPickerSheet(
                    title: request.picker.title,
                    options: request.picker.options,
                    selection: request.picker.selection,
                    onDismiss: { page.request = nil }
                )
            }
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        AccessibilityRuntime.setEnabled?(true)
    }

    /// Off again, so later tests don't run with accessibility trees active.
    override func tearDown() async throws {
        AccessibilityRuntime.setEnabled?(false)
        try await super.tearDown()
    }

    func testFocusReturnsToBehaviorAfterTheLanguageList() async throws {
        try XCTSkipIf(PlayerSettings.shared.subtitleMatchesSystemAppearance, "The row is off under system captions.")
        let transport = FakeProfileSettingsTransport()
        func serve(_ language: SettingJSONValue, _ mode: String) {
            transport.effective = [
                .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: language,
                      source: .scope(.profile), scope: .profile),
                .init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string(mode),
                      source: .scope(.profile), scope: .profile),
            ]
        }
        serve(.null, "auto")
        let prefs = ProfilePrefsEditor(writer: ProfileSettingsWriter(transport: transport))
        await prefs.load()

        let page = Page()
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let root = UIHostingController(rootView: PageView(viewModel: SettingsViewModel(prefs: prefs), page: page)
            .environment(\.locale, Locale(identifier: "en")))
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        await wait { page.focus == .subtitleBehavior }
        XCTAssertEqual(page.focus, .subtitleBehavior, "Behavior never took focus.")

        // Close the list without a choice.
        try await pressBehavior(in: root.view)
        await wait { root.presentedViewController != nil && page.focus == nil }
        XCTAssertNotNil(root.presentedViewController, "The list never opened.")
        XCTAssertNil(page.focus)
        page.request = nil
        await wait { root.presentedViewController == nil && page.focus != nil }
        XCTAssertEqual(page.focus, .subtitleBehavior)
        XCTAssertEqual(prefs.subtitleMode, "auto")

        // The next press goes on to Off instead of asking again.
        serve(.null, "off")
        try await pressBehavior(in: root.view)
        await wait { prefs.subtitleMode == "off" }
        XCTAssertEqual(prefs.subtitleMode, "off")
        XCTAssertNil(page.request)

        serve(.null, "auto")
        try await pressBehavior(in: root.view)
        await wait { prefs.subtitleMode == "auto" && prefs.saveState == .saved }

        // Choose a language.
        try await pressBehavior(in: root.view)
        await wait { root.presentedViewController != nil }
        let picker = try XCTUnwrap(page.request?.picker, "The list never opened again.")
        XCTAssertFalse(picker.options.contains { $0.id == PlaybackPrefSentinel.none })
        serve(.string("nl"), "always")
        picker.selection.wrappedValue = "nl"
        page.request = nil
        await wait { prefs.subtitleMode == "always" && page.focus != nil }
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(page.focus, .subtitleBehavior)

        // The note comes and goes below the row without moving focus.
        serve(.null, "always")
        await prefs.load()
        XCTAssertTrue(prefs.alwaysOnLacksSubtitleLanguage)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.focus, .subtitleBehavior)
    }

    private func pressBehavior(in view: UIView) async throws {
        let id = LocalizedStringResource.settingsControlBehavior.key
        await wait { Self.element(id, in: view) != nil }
        let row = try XCTUnwrap(Self.element(id, in: view), "The Behavior row isn't there.")
        XCTAssertTrue(row.accessibilityActivate(), "The Behavior row can't be pressed.")
    }

    /// Looks through VoiceOver's elements and the ones UI tests read.
    private static func element(_ identifier: String, in root: NSObject) -> NSObject? {
        var stack = [root]
        var visited = Set<ObjectIdentifier>()
        while let node = stack.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if (node as? UIAccessibilityIdentification)?.accessibilityIdentifier == identifier { return node }
            // Asking for the count first makes a SwiftUI host build its tree.
            let count = node.accessibilityElementCount()
            stack += node.automationElements as? [NSObject] ?? []
            if let elements = node.accessibilityElements as? [NSObject] {
                stack += elements
            } else if count != NSNotFound, count > 0 {
                stack += (0..<count).compactMap { node.accessibilityElement(at: $0) as? NSObject }
            }
            stack += (node as? UIView)?.subviews ?? []
        }
        return nil
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<150 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
