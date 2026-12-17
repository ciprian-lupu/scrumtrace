import XCTest
@testable import ScrumTrace

final class CaptureCoordinatorTests: XCTestCase {
    private final class Writer: CaptureWriter, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        let delay: UInt64
        init(delay: UInt64 = 0) { self.delay = delay }
        func add(_ name: String) { lock.withLock { calls.append(name) } }
        var events: [String] { lock.withLock { calls } }

        func freezeWriters() { add("freeze") }
        func stop() async throws {
            add("close")
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            throw SettingsValidationError("synthetic writer failure")
        }
        func reclaimLiveCaptureIfRewritten() throws { add("reclaim") }
    }

    func testQuitDistinguishesAClosedMovieFromFailureAndTimeout() {
        XCTAssertEqual(CaptureCoordinator.finishForQuit(nil), .closed)
        XCTAssertEqual(CaptureCoordinator.finishForQuit(Writer()), .failed("synthetic writer failure"))
        XCTAssertEqual(CaptureCoordinator.finishForQuit(Writer(delay: 250_000_000), timeout: 0.02), .timedOut)
    }

    @MainActor
    func testStopFreezesBeforeClosingAndStillReclaimsOnFailure() async {
        let writer = Writer()
        let outcome = await CaptureCoordinator.finish(writer) { writer.add("frozen") }
        XCTAssertEqual(writer.events, ["freeze", "frozen", "close", "reclaim"])
        XCTAssertEqual(outcome.closeError, "synthetic writer failure")
        XCTAssertNil(outcome.reclaimError)
    }

    @MainActor
    func testTimeoutReclaimsOnlyOnceEvenIfWriterFinishesLater() async throws {
        let writer = Writer(delay: 250_000_000)
        let outcome = await CaptureCoordinator.finish(writer, timeout: 0.02) {}
        XCTAssertTrue(outcome.closeError?.contains("timed out") == true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(writer.events.filter { $0 == "reclaim" }.count, 1)
    }
}
