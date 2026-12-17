import XCTest
@testable import ScrumTrace

/// Principal class of the hosted test bundle. XCTest runs cases serially inside
/// each worker process, even when separate workers are running in parallel.
@objc(ScrumTraceTestObserver)
final class TestStorageObserver: NSObject, XCTestObservation {
    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        if let root = AppStoragePaths.testDirectory {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        AgentLog.setFileURLForTesting(nil)
        AgentLog.resetSessionContextForTesting()
        AppStoragePaths.rotateTestDirectory()
    }
}
