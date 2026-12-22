import XCTest
@testable import Silo

/// The scan code reader against the web writer's own test vectors
/// (`Fixtures/ScanCode/SOURCE`): every valid text gives its app code and
/// address, and every invalid text is refused by the check the vectors name.
final class ScanCodeTests: XCTestCase {
    private struct Vectors: Decodable {
        let cases: [Case]
    }

    private struct Case: Decodable {
        let name: String
        let valid: Bool
        let string: String
        let error: String?
        let address: String?
        let appCode: String?

        enum CodingKeys: String, CodingKey {
            case name, valid, string, error, address
            case appCode = "app_code"
        }
    }

    private func vectors() throws -> [Case] {
        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "scanCode.vectors", withExtension: "json"),
            "scanCode.vectors.json is missing from the test bundle"
        )
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).cases
    }

    func testEveryVector() throws {
        let cases = try vectors()
        XCTAssertGreaterThan(cases.count, 60)
        for vector in cases {
            switch ScanCode.parse(vector.string) {
            case .success(let code):
                XCTAssertTrue(vector.valid, "\(vector.name): accepted an invalid text")
                XCTAssertEqual(code.appCode, vector.appCode, vector.name)
                XCTAssertEqual(code.serverAddress, vector.address, vector.name)
            case .failure(let failure):
                XCTAssertFalse(vector.valid, "\(vector.name): refused a valid text as \(failure.rawValue)")
                XCTAssertEqual(failure.rawValue, vector.error, vector.name)
            }
        }
    }

    private let scanText = "SILOSCANA NKNOGIDHAOFDBPBNCNMICHDHEKHIFHNCEMPGDNICGOKHLDAIHGLNAMJLBPGJLDEK GIHEHEHAHDDKCPCPGNGFGEGJGBCOGFHIGBGNHAGMGFCOGDGPGN"

    func testScannedInput() {
        XCTAssertEqual(SetupInput.scanned(scanText),
                       .server(address: "https://media.example.com", appCode: "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"))
        XCTAssertEqual(SetupInput.scanned("http://192.168.1.20:8090"),
                       .server(address: "http://192.168.1.20:8090", appCode: nil))
        XCTAssertEqual(SetupInput.scanned("https://Media.Example.com/"),
                       .server(address: "https://media.example.com", appCode: nil))
        // A stray QR code never fills the field.
        XCTAssertEqual(SetupInput.scanned("WIFI:S:home;T:WPA;P:secret;;"), .notSilo)
        XCTAssertEqual(SetupInput.scanned("https://user:pw@media.example.com"), .notSilo)
        XCTAssertEqual(SetupInput.scanned("https://example.com/menu?table=4"), .notSilo)
        XCTAssertEqual(SetupInput.scanned("https://example.com/promo"), .notSilo)
        XCTAssertEqual(SetupInput.scanned("media.example.com"), .notSilo)
    }

    func testPastedInput() {
        XCTAssertEqual(SetupInput.pasted(scanText),
                       .server(address: "https://media.example.com", appCode: "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"))
        XCTAssertEqual(SetupInput.pasted("  media.example.com\nsecond line"), .typed("media.example.com"))
        XCTAssertEqual(SetupInput.pasted("\n  " + scanText + " \n"),
                       .server(address: "https://media.example.com", appCode: "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"))
        XCTAssertEqual(SetupInput.pasted(" \n "), .notSilo)
        // A whole address is that exact address, path prefix included.
        XCTAssertEqual(SetupInput.pasted("https://Media.Example.com/"),
                       .server(address: "https://media.example.com", appCode: nil))
        XCTAssertEqual(SetupInput.pasted("http://192.168.1.20:8090/silo/"),
                       .server(address: "http://192.168.1.20:8090/silo", appCode: nil))
        XCTAssertEqual(SetupInput.pasted("https://media.example.com/?q=1"), .typed("https://media.example.com/?q=1"))
    }

    /// A pasted setup link is used as a scanned code is: its server, and its
    /// code for "Continue as …" (setup-signin-spec.md, Scan or paste).
    func testPastedSetupLink() {
        let code = "2t5oNw5THx0tyCc3SnhX0kz2PYJup7MIdr0Mmx9ps0o"
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup?server=https%3A%2F%2Fmedia.example.com%3A9106#code=\(code)"),
                       .server(address: "https://media.example.com:9106", appCode: code))
        // Without a code: connect, then normal sign-in.
        XCTAssertEqual(SetupInput.pasted("  https://links.example.org/setup/?server=https://media.example.com\n"),
                       .server(address: "https://media.example.com", appCode: nil))
        // A setup link whose server isn't a valid origin is refused, never
        // read as an address (which would connect to the link's own host).
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup?server=ftp%3A%2F%2Fmedia.example.com"), .refusedLink)
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup?server=https%3A%2F%2Fmedia.example.com%2Fsilo"), .refusedLink)
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup?server=https%3A%2F%2Fmedia.example.com#code=short"), .refusedLink)
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup?server=https%3A%2F%2Fmedia.example.com&extra=1"), .refusedLink)
        // No `server`: not a setup link, so an address with a path prefix, as before.
        XCTAssertEqual(SetupInput.pasted("https://example.com/setup"),
                       .server(address: "https://example.com/setup", appCode: nil))
    }

    func testServerAddressSpellings() {
        XCTAssertTrue(ScanCode.isServerAddress("http://192.168.1.20:8090"))
        XCTAssertTrue(ScanCode.isServerAddress("https://[2001:db8::1]:8443"))
        XCTAssertFalse(ScanCode.isServerAddress("https://[2001:0db8::1]"))
        XCTAssertFalse(ScanCode.isServerAddress("https://media.example.com/a/../b"))
        XCTAssertFalse(ScanCode.isServerAddress("https://media.example.com/%2e"))
        XCTAssertFalse(ScanCode.isServerAddress("https://1.2.3"))
        XCTAssertFalse(ScanCode.isServerAddress("https://media.0x1f"))
        XCTAssertFalse(ScanCode.isServerAddress("https://media.example.com:0443"))
        // One Character, two code units: the writer's regexes refuse these.
        XCTAssertFalse(ScanCode.isServerAddress("https://b\u{308}.example.com"))
        XCTAssertFalse(ScanCode.isServerAddress("https://media.example.com/%A\u{20DD}B"))
    }
}

/// Connecting to the address a setup code named.
@MainActor
final class ScannedServerConnectTests: XCTestCase {
    /// The code names the exact address: no other scheme or port is tried.
    func testTriesOnlyTheScannedAddress() async {
        let tried = TriedAddresses()
        let viewModel = ServerSetupViewModel(
            checkServer: { url in
                await tried.add(url)
                throw URLError(.cannotConnectToHost)
            },
            hasSession: { false }
        )
        await viewModel.connect(scanned: "https://media.example.com", router: AppRouter())
        let addresses = await tried.all
        XCTAssertEqual(addresses, ["https://media.example.com"])
        XCTAssertNotNil(viewModel.error)
        XCTAssertNil(viewModel.insecurePrompt)
    }

    /// Continue on the unchanged scanned address retries only that address.
    func testContinueRetriesTheExactAddress() async {
        let tried = TriedAddresses()
        let viewModel = ServerSetupViewModel(
            checkServer: { url in
                await tried.add(url)
                throw URLError(.cannotConnectToHost)
            },
            hasSession: { false }
        )
        await viewModel.connect(scanned: "https://media.example.com", router: AppRouter())
        await viewModel.connect(router: AppRouter())
        let addresses = await tried.all
        XCTAssertEqual(addresses, ["https://media.example.com", "https://media.example.com"])

        XCTAssertNil(viewModel.insecurePrompt)

        // Once edited, it is typed input again, with the usual HTTP fallback.
        viewModel.host = "media.example.com"
        await viewModel.connect(router: AppRouter())
        XCTAssertNotNil(viewModel.insecurePrompt)
    }

    /// Plain HTTP from a scan asks first, as a found server does; declining
    /// isn't an error.
    func testPlainHTTPAsksFirst() async throws {
        let router = AppRouter()
        let viewModel = ServerSetupViewModel(
            checkServer: { _ in APIv2SetupStatus(needsSetup: false) },
            hasSession: { false }
        )
        await viewModel.connect(scanned: "http://192.168.1.20:8090", router: router)
        let prompt = try XCTUnwrap(viewModel.insecurePrompt)
        XCTAssertNotEqual(router.authState, .needsLogin)
        XCTAssertEqual(viewModel.host, "http://192.168.1.20:8090")

        viewModel.cancelInsecure(prompt)
        XCTAssertNil(viewModel.error)

        await viewModel.connect(scanned: "http://192.168.1.20:8090", router: router)
        await viewModel.confirmInsecure(try XCTUnwrap(viewModel.insecurePrompt), router: router)
        XCTAssertEqual(router.authState, .needsLogin)
    }
}

private actor TriedAddresses {
    private(set) var all: [String] = []
    func add(_ url: String) { all.append(url) }
}
