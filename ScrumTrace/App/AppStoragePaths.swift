import Foundation

/// Hosted tests can initialize the application before their bundle's observer starts.
/// Even at that point, no implicit path may resolve to the user's recordings or logs.
enum AppStoragePaths {
    static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
    private static let lock = NSLock()
    private static var testID = UUID().uuidString

    static var testDirectory: URL? {
        guard isTesting else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("ScrumTraceTests-" + lock.withLock { testID }, isDirectory: true)
    }

    static var defaults: UserDefaults {
        guard let directory = testDirectory else { return .standard }
        return UserDefaults(suiteName: directory.lastPathComponent)!
    }

    /// Called only between test cases, once previously enqueued log writes have drained.
    static func rotateTestDirectory() {
        guard let previous = testDirectory else { return }
        defaults.removePersistentDomain(forName: previous.lastPathComponent)
        lock.withLock { testID = UUID().uuidString }
        try? FileManager.default.removeItem(at: previous)
    }
}
