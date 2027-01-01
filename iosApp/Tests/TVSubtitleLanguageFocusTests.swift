#if os(tvOS)
import SwiftUI
import XCTest
@testable import Silo

/// Choosing Always without a language opens the language list after the mode card closes.
/// Closing the list, with or without a choice, must return focus to that row.
@MainActor
final class TVSubtitleLanguageFocusTests: XCTestCase {
    @Observable
    final class Page {
        var request: Request?
        var focus: TVSettingsDetailFocus?
        var onRail = false
    }

    struct Request: Identifiable {
        let id = "picker"
        let picker: TVSettingsPickerRequest
    }

    private struct PageView: View {
        let viewModel: SettingsViewModel
        let page: Page
        @FocusState private var focus: TVSettingsDetailFocus?
        @FocusState private var railFocused: Bool

        var body: some View {
            ScrollView {
                TVSubtitleSettingsPane(
                    viewModel: viewModel,
                    previewRange: .constant(.sdr),
                    detailFocus: $focus,
                    presentPicker: { page.request = Request(picker: $0) },
                    presentResetConfirmation: {}
                )
            }
            .background {
                Button("Rail") {}
                    .focused($railFocused)
            }
            .onChange(of: page.onRail) { _, onRail in
                if onRail { railFocused = true } else { focus = .subtitleBehavior }
            }
            .defaultFocus($focus, .subtitleBehavior)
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
        let (transport, prefs, page, root) = try await openPage()
        func serve(_ language: SettingJSONValue, _ mode: String) { Self.serve(language, mode, on: transport) }

        // Close the list without a choice.
        try await choose(.always, showing: .optionsAuto, in: root)
        await wait { root.presentedViewController != nil && page.focus == nil }
        XCTAssertNotNil(root.presentedViewController, "The list never opened.")
        XCTAssertNil(page.focus)
        page.request = nil
        await wait { root.presentedViewController == nil && page.focus != nil }
        XCTAssertEqual(page.focus, .subtitleBehavior)
        XCTAssertEqual(prefs.subtitleMode, "auto")

        // Canceling Always still leaves Off directly selectable.
        serve(.null, "off")
        try await choose(.off, showing: .optionsAuto, in: root)
        await wait { prefs.subtitleMode == "off" }
        XCTAssertEqual(prefs.subtitleMode, "off")
        XCTAssertNil(page.request)

        // Off takes the note below the row away and Auto brings it back. The
        // row keeps focus.
        let viewModel = SettingsViewModel(prefs: prefs)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(viewModel.subtitleLanguageNote)
        XCTAssertEqual(page.focus, .subtitleBehavior)
        serve(.null, "auto")
        try await choose(.auto, showing: .optionsOff, in: root)
        await wait { prefs.subtitleMode == "auto" }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(viewModel.subtitleLanguageNote)
        XCTAssertEqual(page.focus, .subtitleBehavior)

        // Choose a language.
        try await choose(.always, showing: .optionsAuto, in: root)
        await wait { root.presentedViewController != nil }
        let picker = try XCTUnwrap(page.request?.picker, "The list never opened again.")
        XCTAssertFalse(picker.options.contains { $0.id == PlaybackPrefSentinel.none })
        serve(.string("nl"), "always")
        picker.selection.wrappedValue = "nl"
        page.request = nil
        await wait { prefs.subtitleMode == "always" && page.focus != nil }
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertFalse(prefs.lacksSubtitleLanguage)
        XCTAssertEqual(page.focus, .subtitleBehavior)

        // The note below the row went away with the choice. It comes back
        // without moving focus.
        serve(.null, "always")
        await prefs.load()
        XCTAssertTrue(prefs.lacksSubtitleLanguage)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.focus, .subtitleBehavior)
    }

    func testLeavingBehaviorCancelsPendingLanguagePrompt() async throws {
        let (transport, prefs, page, root) = try await openPage(load: false)
        let gate = ProfileSettingsWriteGate()
        await gate.block(.null)
        transport.duringNextRead = { await gate.waitIfBlocked(.null) }

        try await choose(.always, showing: .optionsAuto, in: root)
        await wait { !transport.effectiveCalls().isEmpty && page.focus == .subtitleBehavior }
        XCTAssertFalse(transport.effectiveCalls().isEmpty)
        page.onRail = true
        await wait { page.focus == nil }
        XCTAssertNil(page.focus)
        await gate.release(.null)
        await wait { prefs.lacksSubtitleLanguage }
        XCTAssertTrue(prefs.lacksSubtitleLanguage)
        page.onRail = false
        await wait { page.focus == .subtitleBehavior || page.request != nil }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(page.request, "Re-entering Subtitles reopened a cancelled language prompt")
        XCTAssertEqual(page.focus, .subtitleBehavior)
        XCTAssertEqual(prefs.subtitleMode, "auto")
    }

    /// Always on waits behind the language that is still being saved. Another
    /// press meanwhile must not turn it into Off or open the list.
    func testPressingAgainWhileAlwaysOnWaitsChangesNothing() async throws {
        let (transport, prefs, page, root) = try await openPage()
        await transport.writeGate.block(.string("nl"))
        let language = Task { await prefs.setSubtitleLanguage("nl") }
        await transport.writeGate.waitUntilEntered(.string("nl"))

        for _ in 0..<2 {
            try await choose(.always, showing: .optionsAuto, in: root)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(prefs.isSavingAlwaysOn)
        XCTAssertNil(page.request)

        Self.serve(.string("nl"), "always", on: transport)
        await transport.writeGate.release(.string("nl"))
        await language.value
        XCTAssertEqual(transport.writes().map(\.value), [.string("nl")])
        XCTAssertEqual(transport.alwaysOnLanguages(), ["nl"])
        XCTAssertEqual(prefs.subtitleMode, "always")
        XCTAssertFalse(prefs.isSavingAlwaysOn)
    }

    private static func serve(
        _ language: SettingJSONValue, _ mode: String, on transport: FakeProfileSettingsTransport
    ) {
        transport.effective = [
            .init(key: SettingKey.playbackSubtitleLanguage.rawValue, value: language,
                  source: .scope(.profile), scope: .profile),
            .init(key: SettingKey.playbackSubtitleMode.rawValue, value: .string(mode),
                  source: .scope(.profile), scope: .profile),
        ]
    }

    /// The settings page in Auto without a language, with focus on Behavior.
    private func openPage(load: Bool = true) async throws -> (FakeProfileSettingsTransport, ProfilePrefsEditor, Page, UIViewController) {
        try XCTSkipIf(PlayerSettings.shared.subtitleMatchesSystemAppearance, "The row is off under system captions.")
        let transport = FakeProfileSettingsTransport()
        Self.serve(.null, "auto", on: transport)
        let prefs = ProfilePrefsEditor(writer: ProfileSettingsWriter(transport: transport))
        if load { await prefs.load() }

        let page = Page()
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let root = UIHostingController(rootView: PageView(viewModel: SettingsViewModel(prefs: prefs), page: page)
            .environment(\.locale, Locale(identifier: "en")))
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        await wait { page.focus == .subtitleBehavior }
        XCTAssertEqual(page.focus, .subtitleBehavior, "Behavior never took focus.")
        return (transport, prefs, page, root)
    }

    private func choose(_ choice: SubtitleMode, showing mode: LocalizedStringResource, in root: UIViewController) async throws {
        let locale = Locale(identifier: "en")
        let title = AppLanguage.string(.settingsControlBehavior, locale: locale)
        let value = AppLanguage.string(mode, locale: locale)
        func row() -> NSObject? {
            Self.elements(in: root.view).first {
                $0.isAccessibilityElement && $0.accessibilityTraits.contains(.button)
                    && $0.accessibilityLabel == title && $0.accessibilityValue == value
            }
        }
        await wait { row() != nil }
        let found = try XCTUnwrap(row(), "Behavior doesn't show \(value).")
        XCTAssertTrue(found.accessibilityActivate(), "The Behavior row can't be pressed.")
        let optionLabel: LocalizedStringResource = switch choice {
        case .off: .optionsOff
        case .auto: .optionsAuto
        case .always: .diagnosticsCrashReportsAlways
        }
        let name = AppLanguage.string(optionLabel, locale: locale)
        func option() -> NSObject? {
            guard let sheet = root.presentedViewController else { return nil }
            return Self.elements(in: sheet.view).first {
                $0.isAccessibilityElement && $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel == name
            }
        }
        await wait { option() != nil }
        let item = try XCTUnwrap(option(), "The mode card did not show the requested choice.")
        XCTAssertTrue(item.accessibilityActivate())
        await wait { option() == nil }
    }

    /// VoiceOver's elements and the ones UI tests read.
    private static func elements(in root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        var stack = [root]
        var visited = Set<ObjectIdentifier>()
        while let node = stack.popLast() {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            found.append(node)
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
        return found
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<150 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
