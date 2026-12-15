#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class MarqueeStageTests: XCTestCase {
    private final class Probe {
        var builds = 0
        var fieldY: CGFloat?
    }

    func testChangingAvailableHeightMovesFieldsWithoutRebuildingTheForm() async throws {
        let probe = Probe()
        func form() -> some View {
            probe.builds += 1
            return TextField("Server URL", text: .constant("https://example.invalid"))
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midY } action: {
                    probe.fieldY = $0
                }
        }

        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 466, height: 678))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let host = UIHostingController(rootView: MarqueeStage { form() })
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let initialY = try XCTUnwrap(probe.fieldY)
        let initialBuilds = probe.builds

        // Model successive frames of a change in keyboard height.
        for inset in stride(from: 40, through: 240, by: 40) {
            host.additionalSafeAreaInsets.bottom = CGFloat(inset)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }

        XCTAssertLessThan(try XCTUnwrap(probe.fieldY), initialY)
        XCTAssertEqual(probe.builds, initialBuilds)
    }
}
#endif
