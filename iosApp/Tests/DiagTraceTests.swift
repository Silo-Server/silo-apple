import XCTest
@testable import Silo

/// The shared two-tier verbosity predicate every instrumented subsystem
/// (playback, focus, network, lifecycle) routes through.
final class DiagTraceTests: XCTestCase {
    func testSuppressedVerboseLineDoesNotEvaluateItsMessage() {
        // Verbose call sites are high-frequency by definition; the autoclosure
        // is what keeps a disabled tier free, so its laziness is behavior.
        var evaluations = 0
        func expensiveMessage() -> String {
            evaluations += 1
            return "trace"
        }

        DiagTrace.log(
            .verbose,
            category: .playback,
            tag: "Test",
            message: expensiveMessage()
        )

        // Read the live gate rather than assuming it: whether capture is on
        // depends on process-wide consent state another test may have set up.
        // Either way the message is built exactly when the line is recorded.
        let expected = DiagTrace.shouldCapture(.verbose) ? 1 : 0
        XCTAssertEqual(evaluations, expected)
    }
}
