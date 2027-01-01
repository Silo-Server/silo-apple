#if os(iOS)
import Nuke
import SwiftUI
import Synchronization
import XCTest
@testable import Silo

/// A title page draws its backdrop as the sharp hero and as a blurred copy
/// behind the page, both from one decode.
@MainActor
final class PhoneDetailPageArtworkTests: XCTestCase {
    private let stub = StubURLProtocol.Handler()
    private let loads = LoadLog()
    private var previousPipeline: ImagePipeline?
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        try XCTSkipUnless(PhoneDetailHeroLayout.isPhoneIdiom, "Only iPhone pages draw the blurred copy.")
        try XCTSkipIf(UIAccessibility.isReduceTransparencyEnabled, "Reduce Transparency removes the blurred copy.")
        let session = URLSessionConfiguration.ephemeral
        stub.install(into: session)
        var configuration = ImagePipeline.Configuration()
        configuration.dataLoader = DataLoader(configuration: session)
        configuration.imageCache = ImageCache()
        previousPipeline = ImagePipeline.shared
        ImagePipeline.shared = ImagePipeline(configuration: configuration, delegate: loads)
    }

    override func tearDown() async throws {
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        if let previousPipeline { ImagePipeline.shared = previousPipeline }
    }

    /// Nuke joins two requests only when their pixel sizes are equal, and a
    /// mismatch shows nowhere but in the decode count. The hero and the page
    /// get different artwork here, to tell their requests apart.
    func testTheBlurredCopyAsksForTheHerosDecodeSize() async throws {
        stub.route(StubURLProtocol.any) { _ in .status(404) }
        let layouts: [(name: String, size: CGSize, openDuo: Bool, factor: CGFloat)] = [
            ("iPhone SE", CGSize(width: 375, height: 667), false, 1),
            ("iPhone 17 Pro", CGSize(width: 402, height: 874), false, 1),
            ("iPhone Air", CGSize(width: 420, height: 912), false, 1),
            ("iPhone 17 Pro Max", CGSize(width: 440, height: 956), false, 1),
            ("open iPhone Duo in portrait", CGSize(width: 669, height: 951), true, 1),
            ("box set", CGSize(width: 402, height: 874), false, 0.62),
        ]
        for layout in layouts {
            let hero = artworkURL(), page = artworkURL()
            try await show(hero: hero, page: page, size: layout.size, openDuo: layout.openDuo, factor: layout.factor)
            let heroSizes = ArtworkVariants.shared.sizes(for: hero)
            XCTAssertEqual(heroSizes.count, 1, layout.name)
            XCTAssertEqual(ArtworkVariants.shared.sizes(for: page), heroSizes, layout.name)
        }
    }

    /// These heroes have sizes the page can't share, so the copy is decoded
    /// for the page alone and no larger than that.
    func testTheDuoFoldedAndInLandscapeDecodesTheCopyForThePage() {
        let pages: [(name: String, size: CGSize, open: Bool)] = [
            ("folded", CGSize(width: 466, height: 678), false),
            ("folded, landscape", CGSize(width: 678, height: 466), false),
            ("open, landscape", CGSize(width: 951, height: 669), true),
        ]
        for page in pages {
            let size = PhoneDetailHeroLayout.pageBackdropSize(forPage: page.size, duoPortrait: page.open, factor: 1)
            XCTAssertEqual(size, page.size, page.name)
        }
    }

    /// Request pages have no ThumbHash, so their tint still takes a sample.
    /// The page opened after the first one shows when a wrong sample there
    /// would have been taken too.
    func testOneDecodeDrawsThePageUnlessItsTintNeedsASample() async throws {
        let picture = Self.picture()
        stub.route(StubURLProtocol.any) { _ in .init(status: 200, headers: ["Content-Type": "image/png"], body: picture) }
        let size = CGSize(width: 402, height: 874)
        let page = artworkURL(), later = artworkURL()
        try await show(hero: page, page: page, size: size, thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI")
        try await waitUntil("the hero and its copy", timeout: .seconds(20), { loads.hasFinished(2) })
        try await show(hero: later, page: later, size: size)
        try await waitUntil("the later page's tint", timeout: .seconds(20), {
            HeroBackdropPalette.cachedTints(for: later) != nil && loads.hasFinished(5)
        })

        XCTAssertEqual(loads.decodes(of: later), 2)
        XCTAssertEqual(loads.decodes(of: page), 1)
        XCTAssertNil(HeroBackdropPalette.cachedTints(for: page))
    }

    // MARK: - Page

    private func show(
        hero: URL, page: URL, size: CGSize, openDuo: Bool = false, factor: CGFloat = 1, thumbhash: String? = nil
    ) async throws {
        let scrollState = PhoneDetailScrollState()
        let surface = PhoneDetailPageSurface(
            backdropURL: page.absoluteString,
            backdropThumbhash: thumbhash,
            enablesArtworkGlass: true,
            keepsSideSafeArea: true,
            compactArtworkHeightFactor: factor
        ) {
            PhoneDetailPageLayout(scrollState: scrollState) {
                self.hero(hero, factor: factor)
            } paneArtwork: {
                EmptyView()
            } paneSidebar: {
                EmptyView()
            } paneContent: {
                EmptyView()
            }
        }
        let host = UIHostingController(
            rootView: surface
                .environment(\.detailPageWidthHint, size.width)
                .environment(\.detailUsesDuoPortraitArtwork, openDuo)
        )
        host.traitOverrides.horizontalSizeClass = openDuo ? .regular : .compact
        host.traitOverrides.verticalSizeClass = .regular
        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        for _ in 0..<5 {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func hero(_ url: URL, factor: CGFloat) -> some View {
        PhoneDetailHero(
            title: "Title",
            logoUrl: nil,
            posterUrl: nil,
            posterThumbhash: nil,
            backdropUrl: url.absoluteString,
            backdropThumbhash: nil,
            eyebrow: nil,
            sourceTokens: [],
            ratingChip: nil,
            overview: nil,
            factsLine: [],
            overlayData: nil,
            enablesArtworkParallax: true,
            compactArtworkHeightFactor: factor,
            actions: { EmptyView() },
            belowOverview: { EmptyView() }
        )
    }

    private func artworkURL() -> URL {
        URL(string: "https://artwork.example/backdrop-\(UUID().uuidString).png")!
    }

    private static func picture() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 2560, height: 1440), format: format).pngData { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2560, height: 1440))
        }
    }
}

/// The pipeline's loads and decodes.
private final class LoadLog: ImagePipeline.Delegate {
    private struct Counts {
        var started = 0
        var finished = 0
        var decodes: [URL: Int] = [:]
    }

    private let counts = Mutex(Counts())

    /// Whether at least `count` loads have finished and none is running.
    func hasFinished(_ count: Int) -> Bool {
        counts.withLock { $0.finished >= count && $0.finished == $0.started }
    }

    func decodes(of url: URL) -> Int {
        counts.withLock { $0.decodes[url] ?? 0 }
    }

    func imageTaskCreated(_ task: ImageTask, pipeline: ImagePipeline) {
        counts.withLock { $0.started += 1 }
    }

    func imageTask(_ task: ImageTask, didReceiveEvent event: ImageTask.Event, pipeline: ImagePipeline) {
        if case .finished = event { counts.withLock { $0.finished += 1 } }
    }

    func imageDecoder(for context: ImageDecodingContext, pipeline: ImagePipeline) -> (any ImageDecoding)? {
        if let url = context.request.url { counts.withLock { $0.decodes[url, default: 0] += 1 } }
        return ImageDecoderRegistry.shared.decoder(for: context)
    }
}
#endif
