import Foundation
#if os(macOS)
import AppKit
#endif

/// Append-only JSONL the Mac agent loop publishes for cloud-agent debugging.
/// Writes `~/Library/Logs/ScrumTrace/agent.jsonl`. No titles, URLs, notes, or keys.
enum AgentLog {
    static let directoryName = "ScrumTrace"
    private static let queue = DispatchQueue(label: "com.str8minds.ScrumTrace.agentlog")
    private static let maxBytes = 2_000_000
    private static let runID = UUID().uuidString.lowercased()
    static var currentRunID: String { runID }
    private static var activeSessionID: String?
    private static let pathLock = NSLock()
    private static var testFileURL: URL?
    private static let forbiddenCanonicalKeys: Set<String> = [
        "title", "windowtitle", "url", "note", "transcript",
        "apikey", "key", "token", "accesstoken", "passphrase",
        "password", "secret", "content"
    ]
    private static let permittedCanonicalKeys: Set<String> = ["hasurl"]

    static var directoryURL: URL {
        if let file = pathLock.withLock({ testFileURL }) { return file.deletingLastPathComponent() }
        return (AppStoragePaths.testDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("Library/Logs/\(directoryName)", isDirectory: true)
    }

    static var fileURL: URL {
        if let testFileURL = pathLock.withLock({ testFileURL }) {
            return testFileURL
        }
        return directoryURL.appendingPathComponent("agent.jsonl")
    }

    static var recordingLockURL: URL {
        directoryURL.appendingPathComponent("recording.lock")
    }

    /// Home-scrubbed, truncated technical text. Never pass titles, notes, transcripts, or keys.
    static func sanitize(_ text: String) -> String {
        var out = CapturePermissions.scrubHome(text)
        if out.count > 280 {
            out = String(out.prefix(280))
        }
        return out
    }

    private static func fields(_ extra: [String: String] = [:]) -> [String: String]? {
        let explicitSession = extra["session"] ?? extra["session_id"]
        if let activeSessionID,
           let explicitSession,
           !explicitSession.isEmpty,
           explicitSession != activeSessionID {
            return nil
        }
        var merged = CapturePermissions.logFields()
        for (key, value) in extra {
            if key == "run_id" || key == "session_id" {
                continue
            }
            if isForbiddenContentKey(key) {
                continue
            }
            merged[key] = sanitize(value)
        }
        merged["run_id"] = runID
        if let activeSessionID {
            merged["session"] = activeSessionID
        } else if let explicitSession, !explicitSession.isEmpty {
            merged["session"] = sanitize(explicitSession)
        }
        return merged
    }

    static func event(_ name: String, _ extra: [String: String] = [:]) {
        queue.async {
            writeEventLocked(name: name, extra: extra)
        }
    }

    static func eventSync(_ name: String, _ extra: [String: String] = [:]) {
        queue.sync {
            writeEventLocked(name: name, extra: extra)
        }
    }

    @discardableResult
    static func setSessionContext(_ sessionID: String) -> Bool {
        queue.sync {
            guard !sessionID.isEmpty else { return false }
            if let activeSessionID, activeSessionID != sessionID {
                writeSessionMismatchLocked()
                return false
            }
            activeSessionID = sessionID
            return true
        }
    }

    @discardableResult
    static func clearSessionContext(matching sessionID: String) -> Bool {
        queue.sync {
            guard let activeSessionID else { return true }
            guard activeSessionID == sessionID else {
                writeSessionMismatchLocked()
                return false
            }
            AgentLog.activeSessionID = nil
            return true
        }
    }

    /// Tests only: the session id log rows are currently scoped to, if any.
    static var sessionContextForTesting: String? {
        queue.sync { activeSessionID }
    }

    /// Tests only. Drops a session context a test left behind and returns it. While one is set, rows naming another
    /// session are dropped and every other row is stamped with it, so a single test that ends with a run still
    /// holding the context changes what every later test in the same process reads from the log.
    @discardableResult
    static func resetSessionContextForTesting() -> String? {
        queue.sync {
            let leaked = activeSessionID
            activeSessionID = nil
            return leaked
        }
    }

    static func snapshotFieldsForTesting(
        _ extra: [String: String] = [:]
    ) -> [String: String]? {
        queue.sync {
            fields(extra)
        }
    }

    static func setFileURLForTesting(_ url: URL?) {
        queue.sync {
            pathLock.withLock { testFileURL = url }
        }
    }

    static func setRecording(_ active: Bool, sessionId: String?) {
        // Write the lock on this thread so it exists before startCapture.
        // The JSONL queue stays async; a sync hop here can deadlock if a
        // logger is already on that queue.
        if active {
            let body = "\(sessionId ?? "")\n\(ProcessInfo.processInfo.processIdentifier)\n"
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try? body.write(to: recordingLockURL, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: recordingLockURL)
        }
    }

    /// `recording.lock` as `setRecording` writes it: "<sessionId>\n<pid>\n".
    struct RecordingLock: Equatable, Sendable {
        let sessionId: String
        let pid: Int32
    }

    /// Nil unless the text has a session line followed by a positive pid line.
    static func parseRecordingLock(_ text: String) -> RecordingLock? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2,
              let pid = Int32(lines[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else { return nil }
        return RecordingLock(sessionId: lines[0].trimmingCharacters(in: .whitespacesAndNewlines), pid: pid)
    }

    /// The lock of a live recording. Nil when the file is missing, a symlink or malformed, or
    /// when its pid is not a running ScrumTrace: a dead pid is stale, as `mac_agent_loop.sh` treats
    /// it, and so is a pid the system handed to another program after ScrumTrace crashed while
    /// recording. Read-only on purpose, because a recording that is starting may be replacing the file.
    static func liveRecordingLock(
        at url: URL = AgentLog.recordingLockURL,
        isAlive: (Int32) -> Bool = AgentLog.isRecordingProcess
    ) -> RecordingLock? {
        guard let text = ExportRel.unfollowedUTF8Text(url, maxBytes: 4_096),
              let lock = parseRecordingLock(text),
              isAlive(lock.pid) else { return nil }
        return lock
    }

    /// `kill(pid, 0)` sends no signal. EPERM means the process exists but belongs to another user.
    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// A running process whose executable is ScrumTrace, the only program that writes `recording.lock`.
    static func isRecordingProcess(_ pid: Int32) -> Bool {
        isProcessAlive(pid) && isScrumTraceProcess(pid)
    }

    /// True when the executable `proc_pidpath` reports for `pid` has ScrumTrace's name, as an installed
    /// copy and a development build both do. False when the path cannot be read.
    static func isScrumTraceProcess(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        let executable = (String(cString: buffer) as NSString).lastPathComponent
        return executable == scrumTraceExecutableName
            || executable == Bundle.main.executableURL?.lastPathComponent
        #else
        return true
        #endif
    }

    static let scrumTraceExecutableName = "ScrumTrace"

    static func readTail(maxLines: Int = 250, runID: String? = nil, query: String = "", newestFirst: Bool = false) -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return filteredTail(text, maxLines: maxLines, runID: runID, query: query, newestFirst: newestFirst)
    }

    static func filteredTail(_ text: String, maxLines: Int, runID: String?, query: String, newestFirst: Bool) -> String {
        guard maxLines > 0 else { return "" }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(separator: "\n").filter { line in
            if let runID {
                guard let data = String(line).data(using: .utf8),
                      let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      row["run_id"] as? String == runID else { return false }
            }
            return query.isEmpty || line.localizedCaseInsensitiveContains(query)
        }
        let tail = Array(lines.suffix(maxLines))
        return (newestFirst ? Array(tail.reversed()) : tail).joined(separator: "\n")
    }

    static func exportDiagnosticBundle() throws -> URL {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let dest = directoryURL.appendingPathComponent(
            "scrumtrace-diagnostics-\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).txt"
        )
        var parts: [String] = []
        parts.append("ScrumTrace diagnostic bundle")
        parts.append("paths are home-scrubbed. archive/ is never included.")
        parts.append(contentsOf: CapturePermissions.logFields().map { "\($0.key)=\($0.value)" }.sorted())
        parts.append("--- agent.jsonl ---")
        parts.append(readTail(maxLines: 4000))
        let ips = CapturePermissions.pendingCrashReportCount()
        parts.append("--- crash_ips_count=\(ips) ---")
        try parts.joined(separator: "\n").write(to: dest, atomically: true, encoding: .utf8)
        return dest
    }

    #if os(macOS)
    static func reveal() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }
    #endif

    private static func writeLocked(name: String, fields: [String: String]) {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var row = fields
        row["ts"] = ISO8601DateFormatter().string(from: Date())
        row["event"] = name
        row["pid"] = String(ProcessInfo.processInfo.processIdentifier)
        guard JSONSerialization.isValidJSONObject(row),
              let data = try? JSONSerialization.data(withJSONObject: row),
              var line = String(data: data, encoding: .utf8)
        else { return }
        line.append("\n")
        NSLog("[ScrumTrace] %@ %@", name, line)
        rotateIfNeeded()
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            try handle.synchronize()
        } catch {
            return
        }
    }

    private static func writeEventLocked(name: String, extra: [String: String]) {
        guard let fields = fields(extra) else {
            writeSessionMismatchLocked()
            return
        }
        writeLocked(name: name, fields: fields)
    }

    private static func writeSessionMismatchLocked() {
        guard var mismatch = fields() else { return }
        mismatch["reason"] = "explicit_session_mismatch"
        writeLocked(name: "session_mismatch", fields: mismatch)
    }

    private static func isForbiddenContentKey(_ key: String) -> Bool {
        let canonical = key.lowercased().filter { $0.isLetter }
        if permittedCanonicalKeys.contains(canonical) {
            return false
        }
        if forbiddenCanonicalKeys.contains(canonical) {
            return true
        }
        return [
            "title", "url", "note", "transcript", "token", "key",
            "passphrase", "password", "secret", "content"
        ].contains { canonical.contains($0) }
    }

    private static func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue > maxBytes
        else { return }
        let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.suffix(4_000).joined(separator: "\n") + "\n"
        try? kept.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}
