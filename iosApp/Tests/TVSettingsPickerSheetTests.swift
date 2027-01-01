#if os(tvOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// The Settings option sheet is as tall as its options, up to a limit.
@MainActor
final class TVSettingsPickerSheetTests: XCTestCase {
    func testSteppingUsesCardOrderAndKeepsEmptyAndCustomValuesReachable() {
        let options = ["", "en", "pt-BR"].map { TVSettingsOption(id: $0, label: .verbatim($0)) }
        XCTAssertNil(options.neighbor(of: "", increasing: false))
        XCTAssertEqual(options.neighbor(of: "en", increasing: false), "")
        XCTAssertEqual(options.neighbor(of: "pt-br", increasing: false), "en")
        XCTAssertNil(options.neighbor(of: "pt-BR", increasing: true))
        XCTAssertEqual(options.neighbor(of: "unknown", increasing: true), "")
        XCTAssertEqual(options.neighbor(of: "unknown", increasing: false), "pt-BR")
    }

    func testInheritedPlaybackStepsFromDisplayedValueAndKeepsInheritanceInCard() {
        let profile = TVSettingsOptions.useProfileSetting
        let bitrate = TVSettingsPickerRequest(
            title: .settingsControlBitrate,
            options: [profile] + TVSettingsOptions.maxBitrate([40_000, 20_000, 15_000]),
            selection: .constant(profile.id),
            effectiveID: "20000"
        )
        XCTAssertEqual(bitrate.stepOptions.neighbor(of: bitrate.stepID, increasing: true), "15000")
        XCTAssertEqual(bitrate.stepOptions.neighbor(of: bitrate.stepID, increasing: false), "40000")
        XCTAssertEqual(bitrate.options.first?.id, bitrate.selection.wrappedValue)
        XCTAssertNil(bitrate.stepOptions.neighbor(of: SettingsViewModel.noBitrateLimitTag, increasing: false))

        let resolution = TVSettingsPickerRequest(
            title: .settingsControlResolution,
            options: [profile] + TVSettingsOptions.resolution,
            selection: .constant(profile.id),
            effectiveID: SiloQualityPresets.resolutionAuto
        )
        XCTAssertNil(resolution.stepOptions.neighbor(of: resolution.stepID, increasing: false))
        XCTAssertEqual(resolution.stepOptions.neighbor(of: resolution.stepID, increasing: true), "2160p")
    }

    func testFastSwipePreviewsMultipleOptionsAndCommitsOnlyOnRelease() async throws {
        let previous = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
        }
        var writes: [String] = []
        let request = TVSettingsPickerRequest(
            title: .settingsSubtitlesFontSize,
            options: TVSettingsOptions.subtitleSize,
            selection: Binding(get: { writes.last ?? "small" }, set: { writes.append($0) })
        )
        let root = UIHostingController(rootView: TVSettingsChoiceRow(request: request))
        window.rootViewController = root
        window.makeKeyAndVisible()

        func input(in view: UIView) -> DirectionalPressGestureUIView? {
            (view as? DirectionalPressGestureUIView) ?? view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        for _ in 0..<100 where input(in: root.view) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let control = try XCTUnwrap(input(in: root.view))
        let step = try XCTUnwrap(control.onSwipeStep)
        var swipe = TVSettingsSwipe()
        swipe.move(to: CGPoint(x: 380, y: 0), step: step)
        XCTAssertTrue(writes.isEmpty)
        control.onSwipeEnd(false)
        XCTAssertEqual(writes, ["xlarge"])

        swipe = TVSettingsSwipe()
        swipe.move(to: CGPoint(x: -250, y: 0), step: step)
        control.onSwipeEnd(true)
        XCTAssertEqual(writes, ["xlarge"], "Cancellation must discard the list preview")
    }

    func testShortListsShowEveryOption() async throws {
        let plain = (1...4).map { TVSettingsOption(id: "\($0)", label: .verbatim("Option \($0)")) }
        for count in 2...4 {
            let list = try await optionList(Array(plain.prefix(count)))
            XCTAssertLessThanOrEqual(list.content, list.visible + 0.5, "\(count) options are cut off")
        }
    }

    func testOptionsWithWrappedDetailShowInFull() async throws {
        let detail = String(repeating: "Ausführliche Beschreibung der Einstellung. ", count: 3)
        // The short first row says nothing about the height of the rows after it.
        let options = (1...3).map {
            TVSettingsOption(id: "\($0)", label: .verbatim("Option \($0)"), detail: $0 == 1 ? nil : .verbatim(detail))
        }
        let list = try await optionList(options)
        XCTAssertLessThanOrEqual(list.content, list.visible + 0.5)
    }

    func testLongListsScrollInsideTheScreen() async throws {
        let options = (1...40).map { TVSettingsOption(id: "\($0)", label: .verbatim("Option \($0)")) }
        let list = try await optionList(options)
        XCTAssertGreaterThan(list.content, list.visible)
        // The sheet stops at 760; its header and padding take over 160 of that.
        XCTAssertLessThan(list.visible, 600)
        XCTAssertGreaterThan(list.visible, 400)
    }

    /// The height of the options and of the part of the sheet that shows them.
    private func optionList(_ options: [TVSettingsOption]) async throws -> (content: CGFloat, visible: CGFloat) {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        let root = UIHostingController(rootView: TVSettingsPickerSheet(
            title: .verbatim("Title"), options: options, selection: .constant("1"), onDismiss: {}
        ))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        root.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        root.view.layoutIfNeeded()
        let list = try XCTUnwrap(scrollView(in: root.view), "The sheet has no list.")
        let insets = list.adjustedContentInset
        return (list.contentSize.height + insets.top + insets.bottom, list.bounds.height)
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }
}
#endif
