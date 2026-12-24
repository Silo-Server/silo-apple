#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

@MainActor
final class PhoneDetailSplitPageLayoutTests: XCTestCase {
    /// On a 2× 11-inch iPad Pro in landscape (1210 × 802 sheet),
    /// `artworkHeight * 0.66` is 449.2125pt (non-pixel-aligned). When a
    /// series lead section pulls `contentTop` up between `paneTop` and
    /// `fadeTop`, subpixel disagreement between the top padding and the
    /// named coordinate space must not trap SwiftUI in a preference cycle.
    func testSplitPageLeadEndSettlesOnNonPixelAlignedFadeTop() async throws {
        let counter = RenderCounter()
        let scrollState = PhoneDetailScrollState()
        let layout = PhoneDetailPageLayout(
            scrollState: scrollState,
            column: { EmptyView() },
            paneArtwork: { Color.clear },
            paneSidebar: { Color.clear.frame(height: 100) },
            paneContent: {
                let count = MainActor.assumeIsolated { () -> Int in
                    counter.evaluations += 1
                    return counter.evaluations
                }
                SplitPaneLeadEndProbe(
                    counter: counter,
                    attachesPreference: count <= RenderCounter.loopBreakerLimit
                )
            }
        )
        .frame(width: 1210, height: 802)
        .coordinateSpace(name: SplitPaneLeadEndProbe.pageSpace)
        .ignoresSafeArea()
        .environment(\.verticalSizeClass, .regular)
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.detailPageTopSafeArea, 0)

        let host = UIHostingController(rootView: layout)
        // Pin a 2× display scale so the test exercises the 0.5pt pixel grid
        // even when the test host runs on a 3× iPhone simulator.
        host.traitOverrides.displayScale = 2
        host.traitOverrides.verticalSizeClass = .regular
        host.traitOverrides.horizontalSizeClass = .regular

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1210, height: 802))
        window.windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        window.traitOverrides.displayScale = 2
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // Drive several layout passes as UISheetPresentationController does
        // during presentation.
        for _ in 0..<5 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertGreaterThan(
            counter.evaluations,
            0,
            "Test must enter PhoneDetailSplitPage so paneContent is evaluated."
        )
        XCTAssertLessThanOrEqual(
            counter.evaluations,
            20,
            "Split page re-evaluated paneContent \(counter.evaluations) times; preference cycle did not settle."
        )
        // Confirm the lead section actually pulled the content pane up from
        // fadeTop (~449pt) to ~364pt so the full 417.5pt lead fits above the
        // 20pt bottom inset.
        let leadMaxY = try XCTUnwrap(counter.lastPageMaxY)
        XCTAssertLessThanOrEqual(leadMaxY, 802 - 19, "Lead section should sit above the 20pt bottom inset")
        XCTAssertGreaterThan(leadMaxY, 700, "Lead section should stay near the lower edge of the window")
    }

    /// While an iPhone Duo unfolds, the status column can be there before the
    /// bar moves into it. The chrome then draws nothing, and must still know
    /// that it is beside the column.
    func testTopChromeSettlesBesideTheStatusColumn() async throws {
        let passes = LayoutPasses()
        let chrome = PhoneDetailTopChrome(
            title: "Title",
            isScrollGlassEnabled: true,
            scrollState: PhoneDetailScrollState(),
            leadingSystemName: "xmark",
            leadingAccessibilityLabel: nil,
            onLeadingTap: {},
            trailingSystemName: nil,
            onTrailingTap: nil
        )
        let host = UIHostingController(rootView: LoopBreaker(passes: passes) { chrome })
        host.additionalSafeAreaInsets.right = 84
        try await layOut(host, size: CGSize(width: 678, height: 466))
        XCTAssertGreaterThan(passes.count, 0)
        XCTAssertLessThan(passes.count, LoopBreaker.limit, "the chrome never settled")
    }

    /// 783 by 669 points is a size an iPhone Duo passes through as it unfolds.
    /// The split page hides the navigation bar, which must not change the choice.
    func testTheNavigationBarDoesNotDecideWhetherThePageSplits() async throws {
        var choices: [Bool] = []
        for bar in [CGFloat(0), 24] {
            let page = Color.clear.onGeometryChange(for: PhoneDetailSplitChromeMetrics.self) { proxy in
                PhoneDetailSplitChromeMetrics.resolve(in: proxy, verticalSizeClass: .regular)
            } action: { choices.append($0.isSplitSidebar) }
            let host = UIHostingController(rootView: page)
            host.additionalSafeAreaInsets.top = bar
            try await layOut(host, size: CGSize(width: 783, height: 669))
        }
        XCTAssertEqual(Set(choices), [false], "\(choices)")
    }

    private func layOut(_ host: UIViewController, size: CGSize) async throws {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for _ in 0..<5 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class LayoutPasses: @unchecked Sendable {
    var count = 0
}

/// Lays a view out at the top of the page. A view that keeps changing its size
/// would never return from here, so in the end it no longer reaches the page's
/// trailing edge.
private struct LoopBreaker: Layout {
    static let limit = 60
    let passes: LayoutPasses

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        passes.count += 1
        let width = passes.count < Self.limit ? bounds.width : 100
        for view in subviews {
            view.place(
                at: CGPoint(x: bounds.minX + width / 2, y: bounds.minY), anchor: .top,
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
        }
    }
}

@MainActor
private final class RenderCounter {
    static let loopBreakerLimit = 40
    var evaluations = 0
    var lastPageMaxY: CGFloat?
}

private struct SplitPaneLeadEndProbe: View {
    static let pageSpace = "testSplitPage"
    let counter: RenderCounter
    let attachesPreference: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 190.5)
            leadSection(attachesPreference: attachesPreference)
            Color.clear.frame(height: 600)
        }
    }

    @ViewBuilder
    private func leadSection(attachesPreference: Bool) -> some View {
        let box = Color.clear
            .frame(height: 227)
            .background {
                GeometryReader { proxy in
                    let maxY = proxy.frame(in: .named(Self.pageSpace)).maxY
                    Color.clear.onAppear {
                        counter.lastPageMaxY = maxY
                    }
                    .onChange(of: maxY) { _, newValue in
                        counter.lastPageMaxY = newValue
                    }
                }
            }
        if attachesPreference {
            box.splitPaneLeadEnd()
        } else {
            box
        }
    }
}
final class PhoneDetailDuoLandscapeCanvasTests: XCTestCase {
    func testOnlyMoviesAndSeriesAdoptThePadVideoLayout() {
        func applies(_ type: String?, idiom: UIUserInterfaceIdiom = .pad, onMac: Bool = false) -> Bool {
            PhoneDetailHeroLayout.isPadVideo(itemType: type, idiom: idiom, isiOSAppOnMac: onMac)
        }

        XCTAssertTrue(applies("movie"))
        XCTAssertTrue(applies("series"))
        XCTAssertFalse(applies("audiobook"))
        XCTAssertFalse(applies("boxset"))
        XCTAssertFalse(applies(nil))
        XCTAssertFalse(applies("movie", idiom: .phone))
        XCTAssertFalse(applies("series", onMac: true))
    }

    func testPadVideoCanvasFollowsWindowSizeWithoutAVerticalToolbar() {
        func usesCanvas(_ width: CGFloat, _ height: CGFloat, vertical: UserInterfaceSizeClass = .regular) -> Bool {
            PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
                isPhoneIdiom: false,
                isPadVideo: true,
                pageSize: CGSize(width: width, height: height),
                verticalSizeClass: vertical,
                hasVerticalEdgeBar: false,
                activeFold: nil
            )
        }

        XCTAssertTrue(usesCanvas(1194, 834))
        XCTAssertFalse(usesCanvas(834, 1194))
        XCTAssertFalse(usesCanvas(820, 800))
        XCTAssertFalse(usesCanvas(759, 580))
        XCTAssertTrue(usesCanvas(760, 580))
        XCTAssertFalse(usesCanvas(1024, 430, vertical: .compact))
    }

    func testPhoneRequiresTheFlatOpenDuoInLandscape() throws {
        let duoLandscape = CGSize(width: 875, height: 669)
        func usesCanvas(
            phone: Bool = true,
            size: CGSize = duoLandscape,
            verticalBar: Bool = true,
            fold: ActiveFoldDivision? = nil
        ) -> Bool {
            PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
                isPhoneIdiom: phone,
                pageSize: size,
                verticalSizeClass: .regular,
                hasVerticalEdgeBar: verticalBar,
                activeFold: fold
            )
        }
        let bookFold = try XCTUnwrap(ActiveFoldDivision(
            containerSize: duoLandscape,
            foldFrame: CGRect(x: 418, y: 0, width: 40, height: 669),
            isActive: true
        ))

        XCTAssertTrue(usesCanvas())
        XCTAssertFalse(usesCanvas(fold: bookFold))
        XCTAssertFalse(usesCanvas(size: CGSize(width: 669, height: 951)))
        XCTAssertFalse(usesCanvas(size: CGSize(width: 382, height: 678)))
        XCTAssertFalse(usesCanvas(phone: false, size: CGSize(width: 1210, height: 802), verticalBar: false))
        XCTAssertFalse(usesCanvas(verticalBar: false))
    }
}
#endif
