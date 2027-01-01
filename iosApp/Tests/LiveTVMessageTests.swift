#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// Why a channel does not play, in the smallest picture a phone has: upright,
/// on the narrowest iPhone. A line or a button that does not fit is cut off.
@MainActor
final class LiveTVMessageTests: XCTestCase {
    private let picture = CGSize(width: 375, height: 210)

    private var messages: [LiveTVMessage] {
        let limits: [LiveTVTrouble.Limit] = [.source, .server, .account, .conversionOff, .conversionLimit, .unknown]
        let troubles: [LiveTVTrouble] = limits.map { .limit($0) } + [
            .unsupported, .sourceRefused, .repeatingClip, .notAnswering, .unreachable, .stoppedByAdmin, .noAccess, .gone,
            .replaced, .signedOut, .ended, .failed,
        ]
        let channel = LiveTVChannel(id: "1", name: "News Channel HD")
        return troubles.map(LiveTVMessage.stopped) + limits.map { .refusedChange(to: channel, for: .limit($0)) } + [
            .tuning, .reconnecting, .waiting(for: .notAnswering, hadPicture: false),
            .init(title: .tvLivePausedTooLong), .init(title: .tvLiveRestarted), .init(title: .tvLivePausedPastWindow),
        ]
    }

    /// The longest reason a scheduled program is refused for.
    private func only4K(in language: String) throws -> LiveTVMessage {
        var reason = LocalizedStringResource.tvPlayerStartFailedOnly4K
        reason.locale = AppLanguage.locale(for: language)
        return try XCTUnwrap(LiveChannelSession.Phase.startFailed(transient: false, reason: String(localized: reason)).message)
    }

    private func height(
        _ message: LiveTVMessage, upNext: String? = nil, in language: String, _ size: DynamicTypeSize
    ) -> CGFloat {
        let locale = AppLanguage.locale(for: language)
        var message = message
        message.title.locale = locale
        message.detail?.locale = locale
        let card = LiveTVMessageCard(message: message, upNext: upNext, retry: {})
            .environment(\.locale, locale)
            .environment(\.dynamicTypeSize, size)
        return UIHostingController(rootView: card).sizeThatFits(in: picture).height
    }

    func testEveryMessageFitsInEveryLanguage() throws {
        XCTAssertGreaterThan(AppLanguage.shipped.count, 30)
        for language in AppLanguage.shipped {
            for message in try messages + [only4K(in: language)] {
                let height = height(message, in: language, .large)
                XCTAssertLessThanOrEqual(height, picture.height, "\(language) \(message.title.key) \(message.detail?.key ?? "")")
            }
            let upNext = LiveTVFormat(zone: .gmt, locale: AppLanguage.locale(for: language))
                .upNext(.init(start: Date(timeIntervalSince1970: 0), title: "A title too long for one line of the picture"))
            let full = try height(only4K(in: language), upNext: upNext, in: language, .large)
            XCTAssertLessThanOrEqual(full, picture.height, "\(language) with the next program")
        }
    }

    func testARefusedSourceIsNotCalledAnUnsupportedFormat() {
        let refused = LiveTVMessage.stopped(LiveTVTrouble(refusal: "tv_source_refused", code: nil))
        XCTAssertEqual(refused.detail?.key, "error.tv_source_refused")
        XCTAssertFalse(refused.canRetry)
        XCTAssertEqual(LiveTVTrouble(refusal: "tv_unsupported_source", code: nil), .unsupported)
    }

    func testTheLargestTextShrinksOnlyAsFarAsAMessageNeeds() {
        let short = LiveTVMessage(title: .tvLiveRestarted)
        for language in ["en", "de", "el", "ar"] {
            for message in messages {
                XCTAssertLessThanOrEqual(height(message, in: language, .accessibility5), picture.height, "\(language) \(message.title.key)")
            }
            XCTAssertGreaterThan(height(short, in: language, .accessibility5), height(short, in: language, .large), language)
        }
    }
}
#endif
