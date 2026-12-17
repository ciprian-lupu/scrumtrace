#if os(macOS)
import AppKit
#endif
import Foundation

enum SessionVaultError: LocalizedError {
    case sessionMissing(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .sessionMissing(let id):
            return "Session \(id) is not on disk."
        case .writeFailed(let path):
            return "Could not write \(path)."
        }
    }
}

/// Automatic maintenance is opt-in. A normal library refresh must be read-only.
struct SessionCleanup: Sendable {
    let cutoff: Date?
    let pruneAbandonedStarts: Bool

    init(retentionDays: Int, pruneAbandonedStarts: Bool) {
        cutoff = retentionDays > 0 ? Date().addingTimeInterval(-Double(retentionDays) * 86_400) : nil
        self.pruneAbandonedStarts = pruneAbandonedStarts
    }
}

/// Only these explicit choices may pass from the private event stream into a handoff.
enum PinCategory: String, CaseIterable {
    case bug, decision, requirement, question

    var title: String { rawValue.capitalized }
}

/// Folder + manifest manager. `session.manifest.json` is the single source of truth.
final class SessionVault: @unchecked Sendable {
    let rootURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let eventEncoder: JSONEncoder
    private let decoder: JSONDecoder

    init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        let movies = AppStoragePaths.testDirectory ?? fileManager.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        self.rootURL = rootURL
            ?? movies.appendingPathComponent("ScrumTrace/sessions", isDirectory: true)
        self.fileManager = fileManager
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let eventEncoder = JSONEncoder()
        eventEncoder.dateEncodingStrategy = .iso8601
        self.eventEncoder = eventEncoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    func ensureRoot() throws {
        if !ExportRel.isUsableSessionRoot(rootURL) {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        if rootURL.lastPathComponent == "sessions" {
            try ExportRel.ensureSessionsDirectory(sessionsURL: rootURL)
        } else {
            try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }
        if !ExportRel.isUsableSessionRoot(rootURL) {
            throw SessionVaultError.writeFailed("sessions folder")
        }
    }

    func makeSessionID(now: Date = Date()) -> String {
        let stamp = Self.folderStamp.string(from: now)
        let suffix = String(UUID().uuidString.lowercased().prefix(6))
        return "\(stamp)-\(suffix)"
    }

    /// Session folder names are generated ids only. Reject `..` / `/` so Recent
    /// and Retry cannot walk out of `Movies/ScrumTrace/sessions`.
    static func isValidSessionId(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 96 else { return false }
        if trimmed.hasPrefix(".") || trimmed.contains("..") { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }
    }

    func sessionURL(id: String) -> URL {
        let safe = Self.isValidSessionId(id) ? id : "invalid-session-id"
        return rootURL.appendingPathComponent(safe, isDirectory: true)
    }

    private static let startFolders = [
        ScrumTracePath.archive, ScrumTracePath.export, ScrumTracePath.shots,
        ScrumTracePath.exportShots, ScrumTracePath.media, ScrumTracePath.mediaWork
    ]

    func createSession(product: ProductContext) throws -> (url: URL, manifest: SessionManifest) {
        try ensureRoot()
        let id = makeSessionID()
        let url = sessionURL(id: id)
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("session folder")
        }
        try ExportRel.ensureOwnedSessionDirectory(sessionURL: url, sessionsRoot: rootURL)
        // Re-check the sessions folder. mkdirat still needs the parent to stay
        // a real directory (`sessions` → `/tmp` between ensureRoot and create).
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("session folder")
        }
        guard ExportRel.isUsableSessionRoot(url) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        do {
            for folder in Self.startFolders {
                let dest = url.appendingPathComponent(folder)
                if (try? dest.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    try ExportRel.removeItemIfRegularFile(dest, sessionRoot: url)
                }
                try ExportRel.ensureContainedDirectories(relative: folder, sessionURL: url)
            }
            var manifest = SessionManifest.makeNew(sessionId: id, product: product)
            try write(manifest: &manifest)
            return (url, manifest)
        } catch {
            // Do not `FileManager.removeItem` — a TOCTOU swap of `<id>` for a
            // symlink would delete the target. renameat + O_NOFOLLOW wipe.
            if ExportRel.isUsableSessionRoot(rootURL),
               (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true {
                ExportRel.removeOwnedSessionFolder(sessionURL: url, sessionsRoot: rootURL)
            }
            throw error
        }
    }

    func loadManifest(id: String) throws -> SessionManifest {
        guard Self.isValidSessionId(id) else {
            throw SessionVaultError.sessionMissing(id)
        }
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.sessionMissing(id)
        }
        let session = sessionURL(id: id)
        guard ExportRel.isUsableSessionRoot(session) else {
            throw SessionVaultError.sessionMissing(id)
        }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.sessionMissing(id)
        }
        guard ExportRel.existingSessionFile(ScrumTracePath.manifest, sessionURL: session) != nil else {
            throw SessionVaultError.sessionMissing(id)
        }
        guard let data = ExportRel.readContainedData(
            relative: ScrumTracePath.manifest,
            sessionURL: session
        ) else {
            throw SessionVaultError.sessionMissing(id)
        }
        return try decoder.decode(SessionManifest.self, from: data)
    }

    func write(manifest: inout SessionManifest) throws {
        guard Self.isValidSessionId(manifest.sessionId) else {
            throw SessionVaultError.writeFailed("invalid session id")
        }
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        let dir = sessionURL(id: manifest.sessionId)
        guard ExportRel.isUsableSessionRoot(dir) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        if (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("session folder")
        }
        try ExportRel.ensureOwnedSessionDirectory(sessionURL: dir, sessionsRoot: rootURL)
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        guard ExportRel.isUsableSessionRoot(dir) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        if (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("session folder")
        }
        let data = try encoder.encode(manifest)
        try ExportRel.writeContainedData(
            data,
            relative: ScrumTracePath.manifest,
            sessionURL: dir
        )
    }

    func appendEvent(_ event: SessionEvent, sessionId: String) throws {
        guard Self.isValidSessionId(sessionId) else {
            throw SessionVaultError.writeFailed("invalid session id")
        }
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("session folder")
        }
        let url = session.appendingPathComponent(ScrumTracePath.events)
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try ExportRel.removeItemIfRegularFile(url, sessionRoot: session)
        }
        guard ExportRel.containedRelative(ScrumTracePath.events, sessionURL: session) == ScrumTracePath.events else {
            throw SessionVaultError.writeFailed("events.jsonl")
        }
        _ = ExportRel.isContainedRegularFile(url, sessionRoot: session)
        var data = try eventEncoder.encode(event)
        data.append(contentsOf: [0x0A])
        try ExportRel.appendContainedData(data, relative: ScrumTracePath.events, sessionURL: session)
    }

    /// Real session-directory names only. `contentsOfDirectory(atPath:)` plus a
    /// later `isUsableSessionRoot` still briefly treats a planted `<id>` symlink
    /// as a candidate; skip those names here.
    func listedSessionIds() -> [String] {
        guard ExportRel.isUsableSessionRoot(rootURL) else { return [] }
        let children = (try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        guard ExportRel.isUsableSessionRoot(rootURL) else { return [] }
        return children.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true {
                return nil
            }
            if values?.isDirectory == false {
                return nil
            }
            let id = url.lastPathComponent
            if id.hasPrefix("ScrumTrace-transfer-") { return nil }
            guard Self.isValidSessionId(id) else { return nil }
            return id
        }
    }

    func recentSessions(limit: Int = 12) -> [SessionManifest] {
        guard ExportRel.isUsableSessionRoot(rootURL) else { return [] }
        let loaded = listedSessionIds().compactMap(matchingManifest)
        return Array(loaded.sorted { $0.createdAt > $1.createdAt }.prefix(limit))
    }

    /// The library can show a mismatched folder for manual review. Automatic actions
    /// must never use its manifest to act on a different Session.
    private func matchingManifest(id: String) -> SessionManifest? {
        guard let manifest = try? loadManifest(id: id), manifest.sessionId == id else { return nil }
        return manifest
    }

    func nextShotIndex(sessionId: String) -> Int {
        guard Self.isValidSessionId(sessionId) else { return 1 }
        guard ExportRel.isUsableSessionRoot(rootURL) else { return 1 }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else { return 1 }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return 1
        }
        let shots = session.appendingPathComponent(ScrumTracePath.shots)
        if ExportRel.containsSymlinkComponent(ScrumTracePath.shots, sessionURL: session) {
            return 1
        }
        if (try? shots.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return 1
        }
        let children = (try? fileManager.contentsOfDirectory(
            at: shots,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        if (try? shots.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return 1
        }
        let numbers = children.compactMap { url -> Int? in
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return nil
            }
            let childRel = "\(ScrumTracePath.shots)/\(url.lastPathComponent)"
            if ExportRel.containsSymlinkComponent(childRel, sessionURL: session) {
                return nil
            }
            let stem = url.deletingPathExtension().lastPathComponent
            let token = stem.split(separator: ".").first.map(String.init) ?? stem
            return Int(token)
        }
        return (numbers.max() ?? 0) + 1
    }

    func loadPinTimes(sessionId: String) -> [TimeInterval] {
        events(sessionId: sessionId).compactMap { event in
            guard event.kind == .pin else { return nil }
            return event.tMedia
        }
    }

    func categorizedPins(sessionId: String) -> [(time: TimeInterval, category: PinCategory)] {
        events(sessionId: sessionId).compactMap { event in
            guard event.kind == .pin, event.tMedia >= 0, event.tMedia < Double(Int.max),
                  let value = event.payload["category"], let category = PinCategory(rawValue: value) else { return nil }
            return (event.tMedia, category)
        }
    }

    /// Finish-Shot sidecars can land while Whisper is running, after the
    /// processor's initial catalog load. Catalog write can also fail after
    /// the PNG and JSON are on disk (D7).
    func loadShotSidecars(sessionId: String) -> [ShotRecord] {
        guard Self.isValidSessionId(sessionId) else { return [] }
        guard ExportRel.isUsableSessionRoot(rootURL) else { return [] }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else { return [] }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return []
        }
        let shotsRel = ScrumTracePath.shots
        if ExportRel.containsSymlinkComponent(shotsRel, sessionURL: session) {
            return []
        }
        let shots = session.appendingPathComponent(shotsRel)
        if (try? shots.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return []
        }
        guard let children = try? fileManager.contentsOfDirectory(
            at: shots,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        if (try? shots.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return []
        }
        var records: [ShotRecord] = []
        for url in children {
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                continue
            }
            guard url.pathExtension.lowercased() == "json" else { continue }
            let childRel = "\(shotsRel)/\(url.lastPathComponent)"
            if ExportRel.containsSymlinkComponent(childRel, sessionURL: session) {
                continue
            }
            guard ExportRel.existingSessionFile(childRel, sessionURL: session) != nil,
                  let data = ExportRel.readContainedData(relative: childRel, sessionURL: session),
                  let shot = try? decoder.decode(ShotRecord.self, from: data),
                  !shot.id.isEmpty else {
                continue
            }
            guard Self.isArchiveShotPath(shot.rawPath) else { continue }
            if let annotated = shot.annotatedPath, !Self.isArchiveShotPath(annotated) {
                continue
            }
            records.append(shot)
        }
        return records.sorted { $0.id < $1.id }
    }

    private static func isArchiveShotPath(_ path: String) -> Bool {
        guard let parts = ExportRel.normalizedComponents(path), parts.count >= 3 else { return false }
        return parts[0] == "archive" && parts[1] == "shots"
    }

    func windowContext(sessionId: String, start: TimeInterval, end: TimeInterval) -> String {
        var lines: [String] = []
        for event in events(sessionId: sessionId) {
            guard event.tMedia >= start, event.tMedia <= end else { continue }
            switch event.kind {
            case .window, .url:
                let app = event.payload["app"] ?? ""
                let title = event.payload["title"] ?? ""
                let url = event.payload["url"] ?? ""
                lines.append("t_media=\(String(format: "%.1f", event.tMedia)) app=\(app) title=\(title) url=\(url)")
            case .start, .stop, .pause, .resume, .pin, .shot, .privacyPause, .error:
                continue
            }
        }
        return lines.joined(separator: "\n")
    }

    func pausesRebuiltFromEvents(sessionId: String) -> [PauseInterval] {
        PauseInterval.rebuild(from: events(sessionId: sessionId))
    }

    private func events(sessionId: String) -> [SessionEvent] {
        guard Self.isValidSessionId(sessionId) else { return [] }
        guard ExportRel.isUsableSessionRoot(rootURL) else { return [] }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else { return [] }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return []
        }
        let url = session.appendingPathComponent(ScrumTracePath.events)
        guard ExportRel.isContainedRegularFile(url, sessionRoot: session),
              ExportRel.isReadableSessionFile(url, sessionRoot: session),
              let data = ExportRel.readContainedData(relative: ScrumTracePath.events, sessionURL: session),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(SessionEvent.self, from: data)
        }
    }

    func revealInFinder(sessionId: String) {
        #if os(macOS)
        guard Self.isValidSessionId(sessionId) else { return }
        guard ExportRel.isUsableSessionRoot(rootURL) else { return }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else { return }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return
        }
        if ExportRel.containsSymlinkComponent(ScrumTracePath.export, sessionURL: session) {
            return
        }
        let export = session.appendingPathComponent(ScrumTracePath.export)
        if (try? export.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return
        }
        // fileExists follows a planted export/ → archive/ link when
        // resourceValues fails. O_NOFOLLOW + F_GETPATH does not (C2, Gate 6).
        guard let revealed = ExportRel.unfollowedDirectoryURL(export) else { return }
        guard revealed.lastPathComponent == ScrumTracePath.export else { return }
        if (try? revealed.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return
        }
        if ExportRel.containsSymlinkComponent(ScrumTracePath.export, sessionURL: session) {
            return
        }
        if PackBudget.exportStillContainsSymlink(exportDir: export) {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([revealed])
        #endif
    }

    func openExportInClaude(sessionId: String) throws {
        try openExportInLocalCLI(sessionId: sessionId, cli: .claude)
    }

    func openExportInChatGPT(sessionId: String) throws {
        try openExportInLocalCLI(sessionId: sessionId, cli: .chatGPT)
    }

    func openExportInLocalCLI(sessionId: String, cli: LocalCodingCLI) throws {
        let session = try handoffSession(sessionId: sessionId)
        try ClaudeCLIHandoff.open(sessionURL: session, sessionId: sessionId, cli: cli)
    }

    @MainActor
    func openExportInCodexApp(sessionId: String) throws {
        let session = try handoffSession(sessionId: sessionId)
        try CodexAppHandoff.open(sessionURL: session)
    }

    @MainActor
    func openPrivateArchiveInCodexApp(sessionId: String) async throws {
        let session = try handoffSession(sessionId: sessionId)
        try await CodexAppHandoff.openPrivateArchive(sessionURL: session)
    }

    private func handoffSession(sessionId: String) throws -> URL {
        guard Self.isValidSessionId(sessionId) else {
            throw ClaudeCLIHandoffError.sessionUnusable
        }
        guard ExportRel.isUsableSessionRoot(rootURL) else {
            throw ClaudeCLIHandoffError.sessionUnusable
        }
        let session = sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(session) else {
            throw ClaudeCLIHandoffError.sessionUnusable
        }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw ClaudeCLIHandoffError.sessionUnusable
        }
        return session
    }

    func revealRootInFinder() {
        #if os(macOS)
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([rootURL])
        #endif
    }

    /// Completed sessions older than `days`. 0 means keep forever. Retryable
    /// and unfinished sessions are retained regardless of age.
    func pruneCompletedOlderThan(days: Int) {
        guard days > 0 else { return }
        prune(using: SessionCleanup(retentionDays: days, pruneAbandonedStarts: false))
    }

    private func isCompleteForRetention(_ manifest: SessionManifest) -> Bool {
        guard let origin = manifest.importOrigin, origin.scope == .evidence else {
            return manifest.lifecycle.isPrunable
        }
        // Evidence imports clear the local stages because they cannot be processed
        // here. Use the original stages only when both preserved copies still agree.
        let session = sessionURL(id: manifest.sessionId)
        guard origin.kind == .imported, manifest.pipelineStatus == .completed, manifest.completedStages.isEmpty,
              let data = ExportRel.readContainedData(relative: SessionTransfer.baselineManifest, sessionURL: session),
              data == ExportRel.readContainedData(relative: ScrumTracePath.exportManifest, sessionURL: session),
              let original = try? decoder.decode(SessionManifest.self, from: data),
              original.manifestVersion == MediaBudget.manifestVersion, original.manifestVersion == manifest.manifestVersion,
              Self.isValidSessionId(original.sessionId), original.sessionId == origin.originalSessionID,
              original.createdAt == manifest.createdAt else { return false }
        return original.lifecycle.isPrunable
    }

    /// Capture never started. Do not leave an empty folder in Recent / Retry.
    /// Refuses a session-folder symlink so this cannot delete a planted target.
    func removeAbandonedSession(id: String) {
        guard Self.isValidSessionId(id) else { return }
        guard ExportRel.isUsableSessionRoot(rootURL) else { return }
        let session = sessionURL(id: id)
        guard ExportRel.isUsableSessionRoot(session) else { return }
        if (try? session.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return
        }
        ExportRel.removeOwnedSessionFolder(sessionURL: session, sessionsRoot: rootURL)
    }

    /// Only a readable, empty Start may be discarded automatically. An evidence-only
    /// import can still have a recoverable export without a movie, WAV or original Shot.
    func pruneAbandonedStarts() {
        prune(using: SessionCleanup(retentionDays: 0, pruneAbandonedStarts: true))
    }

    private func prune(using cleanup: SessionCleanup) {
        _ = scanSessionIndex(reusing: .beforeFirstScan, cleanup: cleanup) { vault, id in
            try vault.loadManifest(id: id)
        }
    }

    /// Cached summaries only nominate candidates. Read their manifests again and
    /// apply every rule to the current data before a lock- and identity-checked delete.
    func pruneIndexedSession(_ row: SessionSummary, stamp: SessionManifestStamp, cleanup: SessionCleanup) -> Bool {
        let abandoned = cleanup.pruneAbandonedStarts && row.pipelineStatus == .idle
            && row.mediaSeconds == 0 && row.shotCount == 0
        let expired = row.pipelineStatus == .completed && cleanup.cutoff.map { row.createdAt < $0 } == true
        let id = row.sessionId
        guard abandoned || expired, let manifest = matchingManifest(id: id) else { return false }
        if abandoned {
            guard manifest.pipelineStatus == .idle, manifest.duration.mediaSeconds == 0,
                  manifest.shots.isEmpty, isEmptyStartFolder(sessionURL(id: id)) else { return false }
        } else {
            guard let cutoff = cleanup.cutoff, manifest.createdAt < cutoff,
                  (manifest.importOrigin?.importedAt ?? .distantPast) < cutoff,
                  isCompleteForRetention(manifest) else { return false }
        }
        do {
            try deleteSession(id: id, expectedStamp: stamp)
            return true
        } catch {
            return false
        }
    }

    /// Allow only the manifest and empty directories made by createSession.
    /// Include hidden files and fail closed on directory or metadata read errors.
    private func isEmptyStartFolder(_ folder: URL, prefix: String = "") -> Bool {
        guard let directory = ExportRel.unfollowedDirectoryURL(folder),
              let entries = try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]
              ) else { return false }
        for entry in entries {
            let path = prefix + entry.lastPathComponent
            if path == ScrumTracePath.manifest { continue }
            guard Self.startFolders.contains(path) else { return false }
            // Never descend through a planted shots link. Removal unlinks the link itself.
            if path == ScrumTracePath.shots,
               (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
            guard isEmptyStartFolder(entry, prefix: path + "/") else { return false }
        }
        return true
    }

    private static let folderStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter
    }()
}
