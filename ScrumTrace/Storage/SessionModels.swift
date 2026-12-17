import CoreGraphics
import CryptoKit
import Darwin
import Foundation

@_silgen_name("fcopyfile")
private func scrumtraceFcopyfile(
    _ from: Int32,
    _ to: Int32,
    _ state: UnsafeMutableRawPointer?,
    _ flags: UInt32
) -> Int32

/// Darwin `fclonefileat` (sys/clonefile.h). `CLONE_NOFOLLOW` is `0x0001`.
@_silgen_name("fclonefileat")
private func scrumtraceFclonefileat(
    _ srcFd: Int32,
    _ dstDirFd: Int32,
    _ dst: UnsafePointer<CChar>?,
    _ flags: UInt32
) -> Int32

@_silgen_name("renameat")
private func scrumtraceRenameat(
    _ fromfd: Int32,
    _ from: UnsafePointer<CChar>?,
    _ tofd: Int32,
    _ to: UnsafePointer<CChar>?
) -> Int32

@_silgen_name("unlinkat")
private func scrumtraceUnlinkat(
    _ fd: Int32,
    _ path: UnsafePointer<CChar>?,
    _ flag: Int32
) -> Int32

@_silgen_name("fstatat")
private func scrumtraceFstatat(
    _ fd: Int32,
    _ path: UnsafePointer<CChar>?,
    _ buf: UnsafeMutablePointer<stat>?,
    _ flag: Int32
) -> Int32

@_silgen_name("fdopendir")
private func scrumtraceFdopendir(_ fd: Int32) -> OpaquePointer?

@_silgen_name("readdir")
private func scrumtraceReaddir(_ dir: OpaquePointer?) -> UnsafeMutablePointer<dirent>?

@_silgen_name("closedir")
private func scrumtraceClosedir(_ dir: OpaquePointer?) -> Int32

/// Darwin `AT_SYMLINK_NOFOLLOW` / `AT_REMOVEDIR` (sys/fcntl.h).
private let scrumtraceATSymlinkNofollow: Int32 = 0x0020
private let scrumtraceATRemoveDir: Int32 = 0x0080

@_silgen_name("posix_spawn_file_actions_init")
private func scrumtraceSpawnActionsInit(_ file_actions: UnsafeMutableRawPointer) -> Int32

@_silgen_name("posix_spawn_file_actions_destroy")
private func scrumtraceSpawnActionsDestroy(_ file_actions: UnsafeMutableRawPointer) -> Int32

@_silgen_name("posix_spawn_file_actions_addfchdir_np")
private func scrumtraceAddFchdir(_ file_actions: UnsafeMutableRawPointer, _ fd: Int32) -> Int32

@_silgen_name("posix_spawn_file_actions_adddup2")
private func scrumtraceAddDup2(
    _ file_actions: UnsafeMutableRawPointer,
    _ fd: Int32,
    _ newfd: Int32
) -> Int32

@_silgen_name("posix_spawn_file_actions_addclose")
private func scrumtraceAddClose(_ file_actions: UnsafeMutableRawPointer, _ fd: Int32) -> Int32

@_silgen_name("posix_spawn")
private func scrumtracePosixSpawn(
    _ pid: UnsafeMutablePointer<pid_t>?,
    _ file: UnsafePointer<CChar>?,
    _ file_actions: UnsafeRawPointer?,
    _ attrp: UnsafeRawPointer?,
    _ argv: UnsafePointer<UnsafeMutablePointer<CChar>?>?,
    _ envp: UnsafePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32

/// macOS 26 SDK `strdup` takes `UnsafePointer<CChar>?`, not `String`.
private func scrumtraceDuplicatedCString(_ value: String) -> UnsafeMutablePointer<CChar>? {
    value.withCString { ptr in strdup(ptr) }
}

extension Notification.Name {
    static let scrumTraceCaptureGate = Notification.Name("ScrumTrace.captureGate")
    static let scrumTraceHUDSuppress = Notification.Name("ScrumTrace.hudSuppress")
    static let scrumTraceSessionEnding = Notification.Name("ScrumTrace.sessionEnding")
    static let scrumTraceCaptureFailed = Notification.Name("ScrumTrace.captureFailed")
}

/// Paths agents see are relative to `export/` (`shots/…`, `media/…`).
enum ExportRel {
    static func toExportRoot(_ path: String) -> String {
        guard let parts = normalizedComponents(path) else { return "" }
        if parts.first == "export" {
            return parts.dropFirst().joined(separator: "/")
        }
        return parts.joined(separator: "/")
    }

    /// Session-root path used for file I/O. Never rewrites `archive/` into `export/`.
    static func sessionPath(_ path: String) -> String {
        guard let parts = normalizedComponents(path) else { return "invalid" }
        if parts.first == "export" || parts.first == "archive" {
            return parts.joined(separator: "/")
        }
        return (["export"] + parts).joined(separator: "/")
    }

    static func isUnderExport(_ path: String) -> Bool {
        guard let parts = normalizedComponents(path) else { return false }
        return parts.first == "export" && parts.count >= 2 && parts[1] != "archive"
    }

    /// Paths agents and SESSION_BRIEF may link. Never `archive/`, never `..`.
    static func handoffPath(_ path: String) -> String? {
        let session = sessionPath(path)
        guard isUnderExport(session) else { return nil }
        let rel = toExportRoot(session)
        return rel.isEmpty ? nil : rel
    }

    /// Omitted-asset labels in `export/`. Strip `archive/` so the pack never names that folder.
    static func omittedHandoffPath(_ path: String) -> String {
        guard let parts = normalizedComponents(path) else { return "omitted" }
        var rest = parts
        if rest.first == "export" {
            rest = Array(rest.dropFirst())
        }
        if rest.first == "archive" {
            rest = Array(rest.dropFirst())
        }
        return rest.joined(separator: "/")
    }

    /// Collapse `.` / `..` and reject absolute paths that escape the session root.
    static func normalizedComponents(_ path: String) -> [String]? {
        var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("./") {
            value = String(value.dropFirst(2))
        }
        if value.hasPrefix("/") || value.hasPrefix("~") || value.contains("://") {
            return nil
        }
        var stack: [String] = []
        for part in value.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if stack.isEmpty { return nil }
                stack.removeLast()
                continue
            }
            if part.contains("\\") { return nil }
            if part.contains(where: { $0.isNewline || $0 == "\0" }) { return nil }
            stack.append(String(part))
        }
        return stack.isEmpty ? nil : stack
    }

    static func isUnderSession(_ path: String) -> Bool {
        guard let parts = normalizedComponents(path), let first = parts.first else { return false }
        // Canonical SoT lives at the session root. Everything else is archive/ or export/.
        if parts.count == 1, first == ScrumTracePath.manifest {
            return true
        }
        return (first == "archive" || first == "export") && parts.count >= 2
    }

    /// Session folder itself must be a real directory. A planted session → /tmp
    /// link would otherwise make string-prefix containment succeed. A regular
    /// file at the session path is also refused. A missing path is allowed so
    /// `ensureRoot` can create the sessions folder. Prefer `O_NOFOLLOW` so
    /// `fileExists` cannot bless a directory symlink planted after the
    /// `isSymbolicLink` check.
    static func isUsableSessionRoot(_ sessionURL: URL) -> Bool {
        // `open(2)` follows intermediate parents. A planted `sessions` →
        // `/tmp` link would otherwise bless `sessions/<id>` as a real directory
        // inside the target. Only this parent name is checked so a user who
        // aliases `Movies/ScrumTrace` onto another volume still works, and so
        // `ensureRoot` can create `…/sessions` when that folder is still missing.
        let parent = sessionURL.deletingLastPathComponent()
        if parent.path != sessionURL.path, parent.lastPathComponent == "sessions" {
            var parentInfo = stat()
            let parentStatus = parent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.lstat(ptr, &parentInfo)
            }
            if parentStatus == 0, (parentInfo.st_mode & S_IFMT) == S_IFLNK {
                return false
            }
        }
        var info = stat()
        let status = sessionURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.lstat(ptr, &info)
        }
        if status == 0 {
            return (info.st_mode & S_IFMT) == S_IFDIR
        }
        return Darwin.errno == ENOENT
    }

    /// Normalized session-relative path that still lives under the session folder.
    /// Any symlink in the relative path (including a planted `archive/` or `shots/`
    /// directory link) is refused so later writes cannot follow into another tree.
    static func containedRelative(_ path: String, sessionURL: URL) -> String? {
        guard isUsableSessionRoot(sessionURL) else { return nil }
        guard isUnderSession(path), let parts = normalizedComponents(path) else { return nil }
        let joined = parts.joined(separator: "/")
        var current = sessionURL.standardizedFileURL
        for part in parts {
            let next = current.appendingPathComponent(part)
            if (try? next.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return nil
            }
            current = next
        }
        let stdRoot = sessionURL.standardizedFileURL
        let destPath = current.standardizedFileURL.path
        guard destPath == stdRoot.path || destPath.hasPrefix(stdRoot.path + "/") else { return nil }
        let root = sessionURL.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = current.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else { return nil }
        return joined
    }

    /// True when any path component under the session folder is a symbolic link.
    static func containsSymlinkComponent(_ relative: String, sessionURL: URL) -> Bool {
        if !isUsableSessionRoot(sessionURL) { return true }
        guard let parts = normalizedComponents(relative) else { return true }
        var current = sessionURL.standardizedFileURL
        for part in parts {
            let next = current.appendingPathComponent(part)
            if (try? next.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                return true
            }
            current = next
        }
        return false
    }

    static func existingSessionFile(_ path: String, sessionURL: URL) -> String? {
        guard let relative = containedRelative(path, sessionURL: sessionURL) else { return nil }
        let url = sessionURL.appendingPathComponent(relative)
        guard isContainedRegularFile(url, sessionRoot: sessionURL) else { return nil }
        // C5: a 0-byte clip or still is not validatable evidence. Empty WAV/movie
        // also must not count as captured audio for Whisper.
        guard let bytes = regularFileByteCount(relative: relative, sessionURL: sessionURL), bytes > 0 else {
            return nil
        }
        return relative
    }

    /// Session-relative path from the URL's own components. Does not follow
    /// planted `archive/` or `shots/` directory links.
    static func unfollowedRelative(_ file: URL, sessionRoot: URL) -> String? {
        guard isUsableSessionRoot(sessionRoot) else { return nil }
        let root = sessionRoot.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        guard filePath == root || filePath.hasPrefix(root + "/") else { return nil }
        let rest = String(filePath.dropFirst(root.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rest.isEmpty else { return nil }
        return normalizedComponents(rest)?.joined(separator: "/")
    }

    /// Readable only when every path component under the session folder is a
    /// real directory or file — not a symlink to `export/` or another tree.
    static func isReadableSessionFile(_ file: URL, sessionRoot: URL) -> Bool {
        guard let rel = unfollowedRelative(file, sessionRoot: sessionRoot) else { return false }
        return existingSessionFile(rel, sessionURL: sessionRoot) != nil
    }

    /// Regular file whose resolved target stays under `sessionRoot`. Symlinks are
    /// rejected so later reads cannot follow a link out of the session folder.
    /// A path that walks a planted `archive/` directory link is refused even when
    /// the resolved target is still inside the session (C2).
    static func isContainedRegularFile(_ file: URL, sessionRoot: URL) -> Bool {
        guard isUsableSessionRoot(sessionRoot) else { return false }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        let values = try? file.resourceValues(forKeys: keys)
        if values?.isSymbolicLink == true { return false }
        guard values?.isRegularFile == true else { return false }
        guard let unfollowed = unfollowedRelative(file, sessionRoot: sessionRoot) else { return false }
        if containsSymlinkComponent(unfollowed, sessionURL: sessionRoot) { return false }
        return containedRelative(file, sessionRoot: sessionRoot) != nil
    }

    /// Resolved file relative to `root` when the target stays inside that folder.
    static func containedRelative(_ file: URL, sessionRoot: URL) -> String? {
        let root = sessionRoot.resolvingSymlinksInPath().standardizedFileURL
        let resolved = file.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = root.path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else { return nil }
        let rest = String(resolved.path.dropFirst(rootPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rest.isEmpty else { return nil }
        return normalizedComponents(rest)?.joined(separator: "/")
    }

    /// Zip member relative to `exportDir`. Rejects symlinks and files whose resolved
    /// path sits outside that folder so `/usr/bin/zip` cannot follow a link into
    /// `archive/` or another tree. Members are export-relative (`shots/001.jpg`);
    /// the folder need not be named `export/`.
    static func containedExportMember(file: URL, exportDir: URL) -> String? {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        let values = try? file.resourceValues(forKeys: keys)
        if values?.isSymbolicLink == true { return nil }
        guard values?.isRegularFile == true else { return nil }
        guard let rel = containedRelative(file, sessionRoot: exportDir) else { return nil }
        let comps = rel.split(separator: "/").map(String.init)
        if comps.contains("archive") { return nil }
        return rel
    }

    /// Gate 6: AGENT_CONTEXT / SESSION_BRIEF may only link a file that exists
    /// under `export/` as a regular file after projection and omit.
    static func handoffFileIfPresent(_ path: String, sessionURL: URL) -> String? {
        guard let rel = handoffPath(path) else { return nil }
        guard existingSessionFile(sessionPath(rel), sessionURL: sessionURL) != nil else { return nil }
        return rel
    }

    /// Export-relative still/clip path safe for HTML `src`/`href` and markdown `![]()`.
    /// `javascript:` / `..` / `()` would break out of `img.src` or `![]()`.
    /// Paths listed in `omitted[]` are not pack evidence even if the file is still on disk (C3/C5).
    static func isOmittedFromPack(_ path: String, omitted: [OmittedAsset]) -> Bool {
        guard !omitted.isEmpty else { return false }
        let skipped: Set<String> = [
            "session-pack.zip",
            "OMITTED.md",
            "AGENT_CONTEXT.md",
            "SESSION_BRIEF.html",
            "AGENT_PROMPT.txt",
            "session.manifest.json"
        ]
        var dropped = Set<String>()
        for item in omitted {
            let root = toExportRoot(item.path)
            if root.isEmpty || skipped.contains(root) { continue }
            dropped.insert(root)
            dropped.insert(omittedHandoffPath(item.path))
        }
        dropped.remove("omitted")
        let candidates = [
            toExportRoot(path),
            omittedHandoffPath(path),
            handoffPath(path) ?? ""
        ].filter { !$0.isEmpty }
        return candidates.contains { dropped.contains($0) }
    }

    static func packMediaHandoff(_ path: String, sessionURL: URL, omitted: [OmittedAsset] = []) -> String? {
        if isOmittedFromPack(path, omitted: omitted) { return nil }
        guard let rel = handoffFileIfPresent(path, sessionURL: sessionURL) else { return nil }
        return packMediaRelative(rel)
    }

    static func packMediaRelative(_ rel: String) -> String? {
        guard let parts = normalizedComponents(rel), parts.count >= 2 else { return nil }
        guard parts[0] == "shots" || parts[0] == "media" else { return nil }
        if parts.contains(where: { $0 == "." || $0 == ".." }) { return nil }
        let joined = parts.joined(separator: "/")
        if joined.contains(":") || joined.contains("\\") { return nil }
        if joined.contains(where: { $0.isNewline || $0 == "\0" || "()[]<>`".contains($0) }) { return nil }
        return joined
    }

    /// Stills and clips only. Manifests, markdown, WAV, and the master movie
    /// cannot satisfy C5 `frame_references` / `evidence_media`.
    static func isVisualEvidence(_ path: String) -> Bool {
        guard let parts = normalizedComponents(path), parts.count >= 2 else { return false }
        var rest = parts
        if rest[0] == "export" || rest[0] == "archive" {
            rest = Array(rest.dropFirst())
        }
        guard rest.count >= 2 else { return false }
        switch rest[0] {
        case "shots", "media", "media-work":
            break
        default:
            return false
        }
        let ext = URL(fileURLWithPath: rest.last ?? "").pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "mp4", "m4v", "mov", "webm":
            return true
        default:
            return false
        }
    }

    /// Write UTF-8 into `export/`. A planted symlink at the dest is deleted first
    /// so the write cannot follow into `archive/` or overwrite a sibling via a link.
    static func writeExportText(_ text: String, relative: String, sessionURL: URL) throws {
        let session = sessionPath(relative)
        guard isUnderExport(session) else {
            throw SessionVaultError.writeFailed(relative)
        }
        guard let data = text.data(using: .utf8) else {
            throw SessionVaultError.writeFailed(relative)
        }
        try writeContainedData(data, relative: session, sessionURL: sessionURL)
    }

    /// Create missing real directories and unlink a dest file-symlink so a
    /// subsequent write cannot follow `archive/` or `export/` into another tree.
    static func prepareContainedWrite(relative: String, sessionURL: URL) throws -> String {
        guard isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        guard isUnderSession(relative), let parts = normalizedComponents(relative), !parts.isEmpty else {
            throw SessionVaultError.writeFailed(relative)
        }
        if parts.count == 1 {
            guard parts[0] == ScrumTracePath.manifest else {
                throw SessionVaultError.writeFailed(relative)
            }
        } else if parts.count < 2 {
            throw SessionVaultError.writeFailed(relative)
        }
        let joined = parts.joined(separator: "/")
        var current = sessionURL.standardizedFileURL
        for (index, part) in parts.enumerated() {
            let next = current.appendingPathComponent(part)
            let isLast = index == parts.count - 1
            let isLink = (try? next.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            if isLast {
                if isLink {
                    // unlinkat the link inode. FileManager.removeItem recurses if
                    // the name is swapped for a directory between the lstat and delete.
                    try removeItemIfRegularFile(next, sessionRoot: sessionURL)
                } else {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: next.path, isDirectory: &isDir), isDir.boolValue {
                        throw SessionVaultError.writeFailed(relative)
                    }
                }
            } else if isLink {
                throw SessionVaultError.writeFailed(relative)
            } else {
                // FileManager.createDirectory follows a planted intermediate
                // (`archive/` → outside). mkdirat + openat(O_NOFOLLOW) does not.
                try ensureContainedDirectory(
                    parts: Array(parts.prefix(index)),
                    name: part,
                    sessionURL: sessionURL
                )
                let walked = parts[0...index].joined(separator: "/")
                if containsSymlinkComponent(walked, sessionURL: sessionURL) {
                    throw SessionVaultError.writeFailed(relative)
                }
            }
            current = next
        }
        guard let destRel = containedRelative(joined, sessionURL: sessionURL), destRel == joined else {
            throw SessionVaultError.writeFailed(relative)
        }
        return destRel
    }

    /// mkdirat into a parent opened with `O_NOFOLLOW`. `FileManager.createDirectory`
    /// follows a planted intermediate (`archive/` → `export/` or `/tmp`) (C2).
    private static func ensureContainedDirectory(parts: [String], name: String, sessionURL: URL) throws {
        if name.contains("/") || name.contains("\0") || name == "." || name == ".." {
            throw SessionVaultError.writeFailed(name)
        }
        guard let parentFd = openatDirectory(parts: parts, root: sessionURL) else {
            throw SessionVaultError.writeFailed(name)
        }
        defer { Darwin.close(parentFd) }
        let existing = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if existing >= 0 {
            Darwin.close(existing)
            return
        }
        let made = name.withCString { ptr in
            Darwin.mkdirat(parentFd, ptr, 0o700)
        }
        if made != 0 {
            let err = Darwin.errno
            guard err == EEXIST else {
                throw SessionVaultError.writeFailed(name)
            }
        }
        let created = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard created >= 0 else {
            throw SessionVaultError.writeFailed(name)
        }
        Darwin.close(created)
    }

    /// Create every component of a contained directory path with `mkdirat`.
    /// Top-level `archive/` and `export/` are layout folders (`isUnderSession`
    /// only allows files under those trees, plus the canonical manifest).
    static func ensureContainedDirectories(relative: String, sessionURL: URL) throws {
        guard isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        guard let parts = normalizedComponents(relative), let first = parts.first else {
            throw SessionVaultError.writeFailed(relative)
        }
        if parts.count == 1 {
            guard first == "archive" || first == "export" else {
                throw SessionVaultError.writeFailed(relative)
            }
        } else if !isUnderSession(relative) {
            throw SessionVaultError.writeFailed(relative)
        }
        for (index, part) in parts.enumerated() {
            try ensureContainedDirectory(
                parts: Array(parts.prefix(index)),
                name: part,
                sessionURL: sessionURL
            )
            let walked = parts[0...index].joined(separator: "/")
            if containsSymlinkComponent(walked, sessionURL: sessionURL) {
                throw SessionVaultError.writeFailed(relative)
            }
        }
    }

    /// mkdirat the session-id folder under `sessions/` without following a
    /// planted last-component symlink (`FileManager.createDirectory` would).
    static func ensureOwnedSessionDirectory(sessionURL: URL, sessionsRoot: URL) throws {
        guard isUsableSessionRoot(sessionsRoot) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        let parent = sessionURL.deletingLastPathComponent().standardizedFileURL
        guard parent.path == sessionsRoot.standardizedFileURL.path else {
            throw SessionVaultError.writeFailed("session folder")
        }
        let name = sessionURL.lastPathComponent
        guard SessionVault.isValidSessionId(name) else {
            throw SessionVaultError.writeFailed("session folder")
        }
        guard let parentFd = openUnfollowedDirectory(sessionsRoot) else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        defer { Darwin.close(parentFd) }
        let existing = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if existing >= 0 {
            Darwin.close(existing)
            return
        }
        let made = name.withCString { ptr in
            Darwin.mkdirat(parentFd, ptr, 0o700)
        }
        if made != 0 {
            let err = Darwin.errno
            guard err == EEXIST else {
                throw SessionVaultError.writeFailed("session folder")
            }
        }
        let created = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard created >= 0 else {
            throw SessionVaultError.writeFailed("session folder")
        }
        Darwin.close(created)
        guard isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.writeFailed("session folder")
        }
    }

    /// mkdirat the last component `sessions`. `FileManager.createDirectory`
    /// follows a planted `sessions` → `/tmp` link (C2). The parent
    /// (`Movies/ScrumTrace`) may be a volume alias, so it is opened without
    /// `O_NOFOLLOW`. Missing parents are created with `createDirectory`.
    static func ensureSessionsDirectory(sessionsURL: URL) throws {
        let name = sessionsURL.lastPathComponent
        guard name == "sessions", !name.contains("/"), !name.contains("\0") else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        if (try? sessionsURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        let parent = sessionsURL.deletingLastPathComponent()
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } else if !isDir.boolValue {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        let parentFd = parent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard parentFd >= 0 else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        defer { Darwin.close(parentFd) }
        let existing = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if existing >= 0 {
            Darwin.close(existing)
            return
        }
        let made = name.withCString { ptr in
            Darwin.mkdirat(parentFd, ptr, 0o700)
        }
        if made != 0 {
            let err = Darwin.errno
            guard err == EEXIST else {
                throw SessionVaultError.writeFailed("sessions folder")
            }
        }
        let created = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard created >= 0 else {
            throw SessionVaultError.writeFailed("sessions folder")
        }
        Darwin.close(created)
    }

    /// Write bytes under the session folder. A dest symlink is removed first so
    /// the write cannot follow out of `archive/` or `export/`. Intermediate
    /// directory symlinks are refused (a planted `archive/` → `export/` link
    /// must not receive Whisper JSON). Bytes land in an `O_EXCL` temp file,
    /// then `renameat` into a dest directory fd opened with `O_NOFOLLOW`. Do
    /// not use `Data.write(options: .atomic)` or `moveItem` — both follow a
    /// dest or temp symlink planted between prepare and write. A `.write-tmp`
    /// next to the dest would otherwise be enumerable into the zip allow-list.
    static func writeContainedData(_ data: Data, relative: String, sessionURL: URL) throws {
        let tmp: URL
        do {
            tmp = try writeExclusiveTemporaryFile(data, prefix: "scrumtrace-write")
        } catch {
            throw SessionVaultError.writeFailed(relative)
        }
        do {
            try fsyncRegularFile(tmp, relative: relative)
            try moveIntoSession(from: tmp, relative: relative, sessionURL: sessionURL)
            removePrivateTemporaryURL(tmp)
        } catch {
            removePrivateTemporaryURL(tmp)
            throw error
        }
    }

    /// `O_EXCL | O_NOFOLLOW` inside a private `mkdtemp` so a planted temp-path
    /// symlink cannot be followed. Caller deletes `tmp` if the later
    /// `moveIntoSession` fails.
    private static func writeExclusiveTemporaryFile(_ data: Data, prefix: String) throws -> URL {
        let tmp = try makePrivateTemporaryURL(prefix: prefix, ext: "")
        let fd = tmp.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            removePrivateTemporaryURL(tmp)
            throw SessionVaultError.writeFailed(prefix)
        }
        let ok: Bool
        if data.isEmpty {
            ok = Darwin.fsync(fd) == 0
        } else {
            ok = data.withUnsafeBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var offset = 0
                let size = buf.count
                while offset < size {
                    let n = Darwin.write(fd, base.advanced(by: offset), size - offset)
                    if n < 0 {
                        if Darwin.errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += Int(n)
                }
                return Darwin.fsync(fd) == 0
            }
        }
        Darwin.close(fd)
        guard ok else {
            unlinkLastComponentUnfollowed(tmp)
            removePrivateTemporaryURL(tmp)
            throw SessionVaultError.writeFailed(prefix)
        }
        return tmp
    }

    /// `O_NOFOLLOW` + `fsync` so a planted temp symlink is refused and Whisper JSON
    /// / zip bytes are durable before `moveIntoSession`.
    static func fsyncRegularFile(_ url: URL, relative: String) throws {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed(relative)
        }
        let fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
        let ok = Darwin.fsync(fd) == 0
        Darwin.close(fd)
        guard ok else {
            throw SessionVaultError.writeFailed(relative)
        }
    }

    /// Directory fd for `renameat` of a temp file we created. Do not use
    /// `O_NOFOLLOW` on the parent: on macOS `/tmp` → `/private/tmp`, and a
    /// user `TMPDIR=/tmp` would otherwise fail every contained write and zip.
    /// The temp *file* is still verified with `openat` + `O_NOFOLLOW`.
    private static func openTempRenameSourceDirectory(temp: URL) throws -> Int32 {
        if (try? temp.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed(temp.lastPathComponent)
        }
        let tmpName = temp.lastPathComponent
        let tmpParent = temp.deletingLastPathComponent()
        let srcDirFd = tmpParent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard srcDirFd >= 0 else {
            throw SessionVaultError.writeFailed(temp.lastPathComponent)
        }
        let srcFileFd = tmpName.withCString { name in
            Darwin.openat(srcDirFd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard srcFileFd >= 0 else {
            Darwin.close(srcDirFd)
            throw SessionVaultError.writeFailed(temp.lastPathComponent)
        }
        var srcInfo = stat()
        let srcOk = Darwin.fstat(srcFileFd, &srcInfo) == 0 && (srcInfo.st_mode & S_IFMT) == S_IFREG
        Darwin.close(srcFileFd)
        guard srcOk else {
            Darwin.close(srcDirFd)
            throw SessionVaultError.writeFailed(temp.lastPathComponent)
        }
        return srcDirFd
    }

    /// Move a temp file onto a session-relative path. `renameat` into a dest
    /// directory fd opened with `O_NOFOLLOW` so a planted parent
    /// (`export/` → `archive/`) cannot steal the write. `unlinkat` replaces a
    /// dest file-symlink without following it into `archive/session.mp4`.
    static func moveIntoSession(from temp: URL, relative: String, sessionURL: URL) throws {
        if (try? temp.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed(relative)
        }
        let destRel = try prepareContainedWrite(relative: relative, sessionURL: sessionURL)
        guard let parts = normalizedComponents(destRel), let destName = parts.last, !destName.isEmpty else {
            throw SessionVaultError.writeFailed(relative)
        }
        let parentParts = Array(parts.dropLast())
        guard let destDirFd = openatDirectory(parts: parentParts, root: sessionURL) else {
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(destDirFd) }
        _ = destName.withCString { name in
            scrumtraceUnlinkat(destDirFd, name, 0)
        }
        let tmpName = temp.lastPathComponent
        let srcDirFd = try openTempRenameSourceDirectory(temp: temp)
        defer { Darwin.close(srcDirFd) }
        let renamed = tmpName.withCString { fromName in
            destName.withCString { toName in
                scrumtraceRenameat(srcDirFd, fromName, destDirFd, toName)
            }
        }
        guard renamed == 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
        let placedFd = destName.withCString { name in
            Darwin.openat(destDirFd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard placedFd >= 0 else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(destDirFd, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(placedFd) }
        var placedInfo = stat()
        guard Darwin.fstat(placedFd, &placedInfo) == 0,
              (placedInfo.st_mode & S_IFMT) == S_IFREG else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(destDirFd, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
        guard let visibleFd = openatFile(parts: parts, root: sessionURL) else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(destDirFd, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(visibleFd) }
        var visibleInfo = stat()
        guard Darwin.fstat(visibleFd, &visibleInfo) == 0,
              placedInfo.st_dev == visibleInfo.st_dev,
              placedInfo.st_ino == visibleInfo.st_ino else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(destDirFd, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
    }

    /// Working clips live under `archive/media-work/`. Export clips live under
    /// `export/media/`. Never overwrite `archive/session.mp4`.
    static func isAllowedClipDest(_ relative: String) -> Bool {
        guard let parts = normalizedComponents(relative), parts.count >= 3, parts.last == "clip.mp4" else {
            return false
        }
        if parts[0] == "archive", parts[1] == "media-work" {
            return true
        }
        if parts[0] == "export", parts[1] == "media" {
            return true
        }
        return false
    }

    /// CG-04: O(1) append with `O_APPEND | O_NOFOLLOW`. Do not rewrite the
    /// whole `events.jsonl` on every Shot / metadata tick. Never `FileHandle`.
    static func appendContainedData(_ data: Data, relative: String, sessionURL: URL) throws {
        let destRel = try prepareContainedWrite(relative: relative, sessionURL: sessionURL)
        guard let parts = normalizedComponents(destRel), let last = parts.last else {
            throw SessionVaultError.writeFailed(relative)
        }
        let parentParts = Array(parts.dropLast())
        guard let dirFd = openatDirectory(parts: parentParts, root: sessionURL) else {
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(dirFd) }
        let fd = last.withCString { name in
            Darwin.openat(dirFd, name, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw SessionVaultError.writeFailed(relative)
        }
        if !data.isEmpty {
            let ok = data.withUnsafeBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var offset = 0
                let size = buf.count
                while offset < size {
                    let n = Darwin.write(fd, base.advanced(by: offset), size - offset)
                    if n < 0 {
                        if Darwin.errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += n
                }
                return true
            }
            guard ok else {
                throw SessionVaultError.writeFailed(relative)
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
    }

    /// Pack omit reserved set: `archive/media-work/…/clip.mp4` and
    /// `media/…/clip.mp4` name the same export MP4 as `export/media/…/clip.mp4`.
    static func mediaWorkToExportClip(_ path: String) -> String? {
        guard let parts = normalizedComponents(path), parts.last == "clip.mp4" else {
            return nil
        }
        if parts[0] == "export", parts.count >= 3, parts[1] == "media" {
            let mapped = parts.joined(separator: "/")
            return isAllowedClipDest(mapped) ? mapped : nil
        }
        if parts[0] == "media", parts.count >= 2 {
            let mapped = (["export"] + parts).joined(separator: "/")
            return isAllowedClipDest(mapped) ? mapped : nil
        }
        if let idx = parts.firstIndex(of: "media-work"), idx + 1 < parts.count {
            let mapped = (["export", "media"] + Array(parts[(idx + 1)...])).joined(separator: "/")
            return isAllowedClipDest(mapped) ? mapped : nil
        }
        return nil
    }

    /// Pack omit reserved set: `archive/shots/001.png` names `export/shots/001.jpg`.
    static func shotsArchiveToExport(_ path: String) -> String? {
        guard let parts = normalizedComponents(path) else { return nil }
        var rest = parts
        if rest.first == "export" || rest.first == "archive" {
            rest = Array(rest.dropFirst())
        }
        guard rest.count >= 2, rest[0] == "shots" else { return nil }
        let name = rest[rest.count - 1]
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg":
            break
        default:
            return nil
        }
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }
        return "export/shots/\(stem).jpg"
    }

    /// Working extras under `archive/media-work/` copy to `export/media/`.
    static func mediaWorkToExport(_ path: String) -> String? {
        if let clip = mediaWorkToExportClip(path) {
            return clip
        }
        guard let parts = normalizedComponents(path), let last = parts.last else { return nil }
        let ext = URL(fileURLWithPath: last).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "webp":
            break
        default:
            return nil
        }
        if parts.first == "export", parts.count >= 3, parts[1] == "media" {
            return parts.joined(separator: "/")
        }
        if parts.first == "media", parts.count >= 2 {
            return (["export"] + parts).joined(separator: "/")
        }
        if let idx = parts.firstIndex(of: "media-work"), idx + 1 < parts.count {
            return (["export", "media"] + Array(parts[(idx + 1)...])).joined(separator: "/")
        }
        return nil
    }

    static func parentIsSymbolicLink(_ file: URL) -> Bool {
        let parent = file.deletingLastPathComponent()
        return (try? parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    /// Unlinks a last-component symlink (the link inode) or a regular file.
    /// `unlinkat` does not follow the dest and does not recurse if the name
    /// was replaced with a directory (C2).
    static func removeItemIfRegularFile(_ file: URL, sessionRoot: URL) throws {
        guard isUsableSessionRoot(sessionRoot) else { return }
        guard let rel = unfollowedRelative(file, sessionRoot: sessionRoot) else { return }
        guard let parts = normalizedComponents(rel), let name = parts.last, !name.isEmpty else { return }
        if name.contains("/") || name.contains("\0") { return }
        let parentParts = Array(parts.dropLast())
        if !parentParts.isEmpty {
            let parentRel = parentParts.joined(separator: "/")
            if containsSymlinkComponent(parentRel, sessionURL: sessionRoot) { return }
        }
        guard let dirFd = openatDirectory(parts: parentParts, root: sessionRoot) else { return }
        defer { Darwin.close(dirFd) }
        var info = stat()
        let status = name.withCString { ptr in
            scrumtraceFstatat(dirFd, ptr, &info, scrumtraceATSymlinkNofollow)
        }
        if status != 0 {
            guard Darwin.errno == ENOENT else { return }
            return
        }
        let mode = info.st_mode & S_IFMT
        guard mode == S_IFREG || mode == S_IFLNK else { return }
        var rc: Int32 = -1
        repeat {
            rc = name.withCString { ptr in
                scrumtraceUnlinkat(dirFd, ptr, 0)
            }
        } while rc != 0 && Darwin.errno == EINTR
        if rc != 0 {
            let err = Darwin.errno
            if err == ENOENT || err == EISDIR { return }
            throw SessionVaultError.writeFailed(rel)
        }
    }

    /// Unlink a trailing symlink or regular file via `unlinkat` on its parent
    /// directory fd. Used when the parent is not a session root (`export/` in
    /// tests, zip staging, shared temp). Never recurses into a directory.
    static func unlinkLastComponentUnfollowed(_ file: URL) {
        let name = file.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\0") else { return }
        let parent = file.deletingLastPathComponent()
        let dirFd: Int32
        if let unfollowed = openUnfollowedDirectory(parent) {
            dirFd = unfollowed
        } else {
            // Parent may be `/tmp` → `/private/tmp`. `O_NOFOLLOW` on that
            // parent would no-op cleanup of exclusive temps created via
            // `Darwin.open` (which follows `TMPDIR=/tmp`). Last-component
            // unlink still uses `O_NOFOLLOW` so a dest file-symlink is not
            // followed (C2).
            let followed = parent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
                guard let ptr else { return -1 }
                return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            guard followed >= 0 else { return }
            dirFd = followed
        }
        defer { Darwin.close(dirFd) }
        let probe = name.withCString { ptr in
            Darwin.openat(dirFd, ptr, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        if probe >= 0 {
            defer { Darwin.close(probe) }
            var info = stat()
            guard Darwin.fstat(probe, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
        } else {
            guard Darwin.errno == ELOOP else { return }
        }
        var rc: Int32 = -1
        repeat {
            rc = name.withCString { ptr in
                scrumtraceUnlinkat(dirFd, ptr, 0)
            }
        } while rc != 0 && Darwin.errno == EINTR
    }

    /// Wipe `export/` through a directory fd opened with `O_NOFOLLOW`.
    /// Recursively deleting that folder via FileManager follows a TOCTOU
    /// swap of the name for a symlink into `archive/` (C2). Only `export` is allowed.
    static func wipeContainedDirectory(relative: String, sessionURL: URL) throws {
        guard isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.writeFailed(relative)
        }
        guard let parts = normalizedComponents(relative), parts == ["export"] else {
            throw SessionVaultError.writeFailed(relative)
        }
        guard let sessionFd = openUnfollowedDirectory(sessionURL) else {
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(sessionFd) }
        let name = "export"
        var entryInfo = stat()
        let entryStatus = name.withCString { ptr in
            scrumtraceFstatat(
                sessionFd,
                ptr,
                &entryInfo,
                scrumtraceATSymlinkNofollow
            )
        }
        if entryStatus != 0 {
            if Darwin.errno == ENOENT {
                return
            }
            throw SessionVaultError.writeFailed(relative)
        }
        let entryMode = entryInfo.st_mode & S_IFMT
        if entryMode == S_IFLNK || entryMode == S_IFREG {
            try unlinkatName(name, dirFd: sessionFd, flag: 0, relative: relative)
            return
        }
        guard entryMode == S_IFDIR else {
            throw SessionVaultError.writeFailed(relative)
        }
        let probe = name.withCString { ptr in
            Darwin.openat(
                sessionFd,
                ptr,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
        }
        if probe < 0 {
            throw SessionVaultError.writeFailed(relative)
        }
        var info = stat()
        let ok = Darwin.fstat(probe, &info) == 0
        let mode = info.st_mode & S_IFMT
        if !ok {
            Darwin.close(probe)
            throw SessionVaultError.writeFailed(relative)
        }
        if mode == S_IFDIR {
            // Snapshot names, then unlink. Unlinking during `readdir` can skip
            // entries and leave stale export media in the next pack (C2/C3).
            wipeOpenedDirectory(probe, depth: 0)
            wipeOpenedDirectory(probe, depth: 0)
            Darwin.close(probe)
            try unlinkatName(name, dirFd: sessionFd, flag: scrumtraceATRemoveDir, relative: relative)
            return
        }
        Darwin.close(probe)
        try unlinkatName(name, dirFd: sessionFd, flag: 0, relative: relative)
    }

    private static func unlinkatName(
        _ name: String,
        dirFd: Int32,
        flag: Int32,
        relative: String
    ) throws {
        var rc: Int32 = -1
        repeat {
            rc = name.withCString { ptr in
                scrumtraceUnlinkat(dirFd, ptr, flag)
            }
        } while rc != 0 && Darwin.errno == EINTR
        if rc != 0 {
            let err = Darwin.errno
            if err == ENOENT { return }
            if flag == scrumtraceATRemoveDir, err == ENOTDIR || err == ELOOP {
                try unlinkatName(name, dirFd: dirFd, flag: 0, relative: relative)
                return
            }
            throw SessionVaultError.writeFailed(relative)
        }
    }

    private static func wipeOpenedDirectory(_ dirFd: Int32, depth: Int) {
        guard depth < 24 else { return }
        for child in directoryNames(dirFd) {
            var info = stat()
            let st = child.withCString { ptr in
                scrumtraceFstatat(dirFd, ptr, &info, scrumtraceATSymlinkNofollow)
            }
            if st != 0 {
                _ = child.withCString { ptr in
                    scrumtraceUnlinkat(dirFd, ptr, 0)
                }
                continue
            }
            if (info.st_mode & S_IFMT) == S_IFDIR {
                let nested = child.withCString { ptr in
                    Darwin.openat(dirFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                }
                if nested >= 0 {
                    wipeOpenedDirectory(nested, depth: depth + 1)
                    Darwin.close(nested)
                }
                _ = child.withCString { ptr in
                    scrumtraceUnlinkat(dirFd, ptr, scrumtraceATRemoveDir)
                }
            } else {
                _ = child.withCString { ptr in
                    scrumtraceUnlinkat(dirFd, ptr, 0)
                }
            }
        }
    }

    /// Collect names first. `readdir` + `unlinkat` of the current entry can
    /// skip the following name, leaving files under `export/` (C2/C3).
    private static func directoryNames(_ dirFd: Int32) -> [String] {
        let cloned = Darwin.dup(dirFd)
        guard cloned >= 0 else { return [] }
        guard let dir = scrumtraceFdopendir(cloned) else {
            Darwin.close(cloned)
            return []
        }
        defer { _ = scrumtraceClosedir(dir) }
        var names: [String] = []
        while let ent = scrumtraceReaddir(dir) {
            guard let child = directoryEntryName(ent) else { continue }
            guard child != ".", child != "..",
                  !child.contains("/"), !child.contains("\0") else { continue }
            names.append(child)
        }
        return names
    }

    private static func directoryEntryName(_ entry: UnsafeMutablePointer<dirent>) -> String? {
        withUnsafeBytes(of: entry.pointee.d_name) { raw -> String? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return nil
            }
            return String(cString: base)
        }
    }

    /// Delete an owned `sessions/<id>` folder without `FileManager.removeItem`.
    /// Rename the last component first so a TOCTOU swap for a symlink is
    /// renamed (the link inode), then wipe via `O_NOFOLLOW` directory fds (C2).
    static func removeOwnedSessionFolder(sessionURL: URL, sessionsRoot: URL) {
        guard isUsableSessionRoot(sessionsRoot) else { return }
        guard isUsableSessionRoot(sessionURL) else { return }
        let parent = sessionURL.deletingLastPathComponent()
        guard parent.standardizedFileURL.path == sessionsRoot.standardizedFileURL.path else { return }
        let id = sessionURL.lastPathComponent
        guard SessionVault.isValidSessionId(id) else { return }
        guard let parentFd = openUnfollowedDirectory(parent) else { return }
        defer { Darwin.close(parentFd) }
        var info = stat()
        let st = id.withCString { ptr in
            scrumtraceFstatat(parentFd, ptr, &info, scrumtraceATSymlinkNofollow)
        }
        guard st == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return }
        let trash = ".scrumtrace-abandoned-\(UUID().uuidString)"
        var renamed: Int32 = -1
        repeat {
            renamed = id.withCString { from in
                trash.withCString { to in
                    scrumtraceRenameat(parentFd, from, parentFd, to)
                }
            }
        } while renamed != 0 && Darwin.errno == EINTR
        guard renamed == 0 else { return }
        let probe = trash.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if probe >= 0 {
            wipeOpenedDirectory(probe, depth: 0)
            wipeOpenedDirectory(probe, depth: 0)
            Darwin.close(probe)
            _ = trash.withCString { ptr in
                scrumtraceUnlinkat(parentFd, ptr, scrumtraceATRemoveDir)
            }
            return
        }
        _ = trash.withCString { ptr in
            scrumtraceUnlinkat(parentFd, ptr, 0)
        }
    }

    /// Read bytes without following a dest or intermediate symlink. `Data(contentsOf:)`
    /// and `NSImage(contentsOf:)` follow a link planted after `isReadableSessionFile`.
    static func readContainedData(relative: String, sessionURL: URL) -> Data? {
        guard isUsableSessionRoot(sessionURL) else { return nil }
        guard isUnderSession(relative), let parts = normalizedComponents(relative) else { return nil }
        guard let fd = openatFile(parts: parts, root: sessionURL) else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size >= 0, size <= 256 * 1024 * 1024 else { return nil }
        if size == 0 { return Data() }
        var data = Data(count: size)
        let filled = data.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            var offset = 0
            while offset < size {
                let n = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    return -1
                }
                if n == 0 { return offset }
                offset += Int(n)
            }
            return offset
        }
        guard filled == size else { return nil }
        return data
    }

    static func readContainedData(_ file: URL, sessionRoot: URL) -> Data? {
        guard let rel = unfollowedRelative(file, sessionRoot: sessionRoot) else { return nil }
        return readContainedData(relative: rel, sessionURL: sessionRoot)
    }

    /// Copy a contained session file into a private `mkdtemp` folder using
    /// `fcopyfile` on an `O_NOFOLLOW` fd. Whisper / AVAsset still need a
    /// path; a UUID name in shared temp can be replaced with a symlink (C2).
    static func copyContainedToTemporaryFile(
        relative: String,
        sessionURL: URL,
        prefix: String
    ) throws -> URL {
        guard isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.writeFailed(relative)
        }
        guard isUnderSession(relative), let parts = normalizedComponents(relative) else {
            throw SessionVaultError.writeFailed(relative)
        }
        var ext = ""
        if let last = parts.last {
            ext = URL(fileURLWithPath: last).pathExtension
        }
        let dest = try makePrivateTemporaryURL(prefix: prefix, ext: ext)
        guard let srcFd = openatFile(parts: parts, root: sessionURL) else {
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(srcFd) }
        // CG-03: APFS clone first. Dest does not exist yet. CLONE_NOFOLLOW = 0x0001.
        let destDir = dest.deletingLastPathComponent()
        if let destDirFd = openUnfollowedDirectory(destDir) {
            let name = dest.lastPathComponent
            let cloned = name.withCString { ptr in
                scrumtraceFclonefileat(srcFd, destDirFd, ptr, 0x0001)
            }
            Darwin.close(destDirFd)
            if cloned == 0 {
                do {
                    try fsyncRegularFile(dest, relative: relative)
                    return dest
                } catch {
                    unlinkLastComponentUnfollowed(dest)
                    removePrivateTemporaryURL(dest)
                    throw SessionVaultError.writeFailed(relative)
                }
            }
        }
        let destFd = dest.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard destFd >= 0 else {
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(destFd) }
        // COPYFILE_DATA (1 << 3): copy file bytes only, no xattrs.
        if scrumtraceFcopyfile(srcFd, destFd, nil, 1 << 3) != 0 {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(relative)
        }
        guard Darwin.fsync(destFd) == 0 else {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(relative)
        }
        return dest
    }

    /// Copy a regular file by `O_NOFOLLOW` fd into a private `mkdtemp` dest.
    /// WhisperKit still needs a path; this keeps Hold-to-Talk / extracted AAC
    /// off a planted file symlink. The parent of the *source* may be `/tmp`
    /// (a symlink on macOS).
    static func copyUnfollowedToTemporaryFile(_ url: URL, prefix: String) throws -> URL {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed(prefix)
        }
        let dest = try makePrivateTemporaryURL(prefix: prefix, ext: url.pathExtension)
        let destFd = dest.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard destFd >= 0 else {
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(prefix)
        }
        defer { Darwin.close(destFd) }
        let srcFd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard srcFd >= 0 else {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(prefix)
        }
        defer { Darwin.close(srcFd) }
        var info = stat()
        guard Darwin.fstat(srcFd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(prefix)
        }
        if scrumtraceFcopyfile(srcFd, destFd, nil, 1 << 3) != 0 {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(prefix)
        }
        guard Darwin.fsync(destFd) == 0 else {
            unlinkLastComponentUnfollowed(dest)
            removePrivateTemporaryURL(dest)
            throw SessionVaultError.writeFailed(prefix)
        }
        return dest
    }

    /// AVAssetWriter / AVAssetExportSession / AVAudioRecorder need a dest path
    /// that does not already exist. A UUID name in the shared temp folder can
    /// be replaced with a symlink between unlink and create. `mkdtemp` makes a
    /// 0700 directory so that dest cannot be planted.
    static func makePrivateTemporaryURL(prefix: String, ext: String) throws -> URL {
        let cleanedPrefix = prefix
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        let safeExt = ext
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: ".", with: "")
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(cleanedPrefix)-XXXXXX")
            .path
        var stageBytes = Array(template.utf8CString)
        let made = stageBytes.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return Darwin.mkdtemp(base) != nil
        }
        guard made else {
            throw SessionVaultError.writeFailed("temporary directory")
        }
        let stage = URL(fileURLWithPath: String(cString: stageBytes), isDirectory: true)
        if (try? stage.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            removePrivateTemporaryDirectory(stage)
            throw SessionVaultError.writeFailed("temporary directory")
        }
        guard let dirFd = openUnfollowedDirectory(stage) else {
            removePrivateTemporaryDirectory(stage)
            throw SessionVaultError.writeFailed("temporary directory")
        }
        Darwin.close(dirFd)
        let name = safeExt.isEmpty ? "file" : "file.\(safeExt)"
        return stage.appendingPathComponent(name)
    }

    /// Removes the private `mkdtemp` directory that contains `url`, never the
    /// shared temp folder.
    static func removePrivateTemporaryURL(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL
        guard parent.lastPathComponent.hasPrefix("scrumtrace-"),
              parent.standardizedFileURL != shared else {
            unlinkLastComponentUnfollowed(url)
            try? FileManager.default.removeItem(at: url)
            return
        }
        removePrivateTemporaryDirectory(parent)
    }

    /// Wipe a `scrumtrace-*` mkdtemp folder under the process temp directory.
    /// `FileManager.removeItem` follows a TOCTOU swap of that name for a
    /// symlink into `archive/` or another tree (C2).
    static func removePrivateTemporaryDirectory(_ directory: URL) {
        let name = directory.lastPathComponent
        guard name.hasPrefix("scrumtrace-"),
              !name.contains("/"),
              !name.contains("\0") else { return }
        let parent = directory.deletingLastPathComponent().standardizedFileURL
        let shared = FileManager.default.temporaryDirectory.standardizedFileURL
        guard parent == shared else { return }
        let parentFd = parent.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            // Shared temp may be `/tmp` → `/private/tmp`. Do not O_NOFOLLOW.
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard parentFd >= 0 else { return }
        defer { Darwin.close(parentFd) }
        let childFd = name.withCString { ptr in
            Darwin.openat(parentFd, ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        if childFd >= 0 {
            wipeOpenedDirectory(childFd, depth: 0)
            wipeOpenedDirectory(childFd, depth: 0)
            Darwin.close(childFd)
            _ = name.withCString { ptr in
                scrumtraceUnlinkat(parentFd, ptr, scrumtraceATRemoveDir)
            }
            return
        }
        _ = name.withCString { ptr in
            scrumtraceUnlinkat(parentFd, ptr, 0)
        }
    }

    /// PAUSE-11: wipe leftover `scrumtrace-*` mkdtemp folders from a crash
    /// mid Hold-to-Talk or a failed clip copy. Only names under the process
    /// temp directory; never follows a planted symlink.
    static func sweepPrivateTemporaryOrphans() {
        let shared = FileManager.default.temporaryDirectory
        let children = (try? FileManager.default.contentsOfDirectory(
            at: shared,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in children {
            let name = url.lastPathComponent
            guard name.hasPrefix("scrumtrace-") else { continue }
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                continue
            }
            removePrivateTemporaryDirectory(url)
        }
    }

    /// Open a contained directory with `O_NOFOLLOW` on every component. Empty
    /// `parts` is the session root. Caller closes.
    private static func openatDirectory(parts: [String], root: URL) -> Int32? {
        let rootFd = root.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard rootFd >= 0 else { return nil }
        if parts.isEmpty { return rootFd }
        var dirFd = rootFd
        for part in parts {
            let next = part.withCString { name in
                Darwin.openat(dirFd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            Darwin.close(dirFd)
            guard next >= 0 else { return nil }
            dirFd = next
        }
        return dirFd
    }

    /// Open a contained regular file with `O_NOFOLLOW` on every component. Caller closes.
    private static func openatFile(parts: [String], root: URL) -> Int32? {
        let rootFd = root.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard rootFd >= 0 else { return nil }
        var dirFd = rootFd
        for (index, part) in parts.enumerated() {
            let isLast = index == parts.count - 1
            let flags: Int32 = isLast
                ? (O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                : (O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            let next = part.withCString { name in
                Darwin.openat(dirFd, name, flags)
            }
            Darwin.close(dirFd)
            guard next >= 0 else { return nil }
            if isLast {
                var info = stat()
                guard Darwin.fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                    Darwin.close(next)
                    return nil
                }
                return next
            }
            dirFd = next
        }
        Darwin.close(dirFd)
        return nil
    }

    /// Byte size of a contained regular file via `openat` + `fstat`.
    /// Following a dest symlink would let a planted
    /// `export/session-pack.zip` → `archive/session.mp4` make the
    /// 35 MB check weigh the master movie (C3).
    static func regularFileByteCount(relative: String, sessionURL: URL) -> Int? {
        guard isUsableSessionRoot(sessionURL) else { return nil }
        guard isUnderSession(relative), let parts = normalizedComponents(relative) else { return nil }
        guard let fd = openatFile(parts: parts, root: sessionURL) else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size >= 0 else { return nil }
        return size
    }

    static func regularFileByteCount(_ file: URL, sessionRoot: URL) -> Int? {
        guard let rel = unfollowedRelative(file, sessionRoot: sessionRoot) else { return nil }
        return regularFileByteCount(relative: rel, sessionURL: sessionRoot)
    }

    /// Temp-file size that refuses to follow a symlink (`O_NOFOLLOW`).
    static func unfollowedRegularFileByteCount(_ url: URL) -> Int? {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return nil
        }
        let fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size >= 0 else { return nil }
        return size
    }

    /// Read UTF-8 from a regular file without following a dest symlink.
    /// Bundle `String(contentsOf:)` follows a planted resource link.
    static func unfollowedUTF8Text(_ url: URL, maxBytes: Int = 2 * 1024 * 1024) -> String? {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return nil
        }
        let fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size >= 0, size <= maxBytes else { return nil }
        if size == 0 { return "" }
        var data = Data(count: size)
        let filled = data.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            var offset = 0
            while offset < size {
                let n = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    return -1
                }
                if n == 0 { return offset }
                offset += Int(n)
            }
            return offset
        }
        guard filled == size else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Open a directory without following a last-component symlink. Caller closes.
    static func openUnfollowedDirectory(_ url: URL) -> Int32? {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return nil
        }
        let fd = url.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    static func closeDescriptor(_ fd: Int32) {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    /// Directory URL from an `O_NOFOLLOW` fd. Finder must not be handed a
    /// constructed path whose last component was swapped for a symlink
    /// after the fd was closed (C2). `F_GETPATH` names the opened vnode.
    static func unfollowedDirectoryURL(_ url: URL) -> URL? {
        guard let fd = openUnfollowedDirectory(url) else { return nil }
        defer { closeDescriptor(fd) }
        #if os(macOS)
        var pathBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let rc = pathBuf.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.fcntl(fd, F_GETPATH, base)
        }
        guard rc == 0 else { return nil }
        let revealed = URL(fileURLWithPath: String(cString: pathBuf), isDirectory: true)
        if (try? revealed.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            return nil
        }
        guard revealed.lastPathComponent == url.lastPathComponent else { return nil }
        return revealed
        #else
        return url
        #endif
    }

    /// `renameat` a temp file into a directory already opened with `O_NOFOLLOW`.
    /// Nested parents are `mkdirat`/`openat` so a planted `shots/` link in the
    /// zip staging folder cannot steal pack members.
    static func placeIntoOpenedDirectory(from temp: URL, relative: String, directoryFd: Int32) throws {
        guard directoryFd >= 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
        guard let parts = normalizedComponents(relative), let destName = parts.last, !destName.isEmpty else {
            throw SessionVaultError.writeFailed(relative)
        }
        if (try? temp.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.writeFailed(relative)
        }
        var current = directoryFd
        var toClose: [Int32] = []
        defer {
            for fd in toClose.reversed() {
                Darwin.close(fd)
            }
        }
        for part in parts.dropLast() {
            let existing = part.withCString { name in
                Darwin.openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            if existing >= 0 {
                if current != directoryFd {
                    toClose.append(current)
                }
                current = existing
                continue
            }
            let made = part.withCString { name in
                Darwin.mkdirat(current, name, 0o700)
            }
            if made != 0 {
                let err = Darwin.errno
                guard err == EEXIST else {
                    throw SessionVaultError.writeFailed(relative)
                }
            }
            let created = part.withCString { name in
                Darwin.openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            guard created >= 0 else {
                throw SessionVaultError.writeFailed(relative)
            }
            if current != directoryFd {
                toClose.append(current)
            }
            current = created
        }
        if current != directoryFd {
            toClose.append(current)
        }
        _ = destName.withCString { name in
            scrumtraceUnlinkat(current, name, 0)
        }
        let tmpName = temp.lastPathComponent
        let srcDirFd = try openTempRenameSourceDirectory(temp: temp)
        defer { Darwin.close(srcDirFd) }
        let renamed = tmpName.withCString { fromName in
            destName.withCString { toName in
                scrumtraceRenameat(srcDirFd, fromName, current, toName)
            }
        }
        guard renamed == 0 else {
            throw SessionVaultError.writeFailed(relative)
        }
        let placed = destName.withCString { name in
            Darwin.openat(current, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard placed >= 0 else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(current, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
        defer { Darwin.close(placed) }
        var info = stat()
        guard Darwin.fstat(placed, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            _ = destName.withCString { name in
                scrumtraceUnlinkat(current, name, 0)
            }
            throw SessionVaultError.writeFailed(relative)
        }
    }

    /// Spawn `executable` with cwd bound to an already-opened directory fd.
    /// `Process.currentDirectoryURL` re-resolves the path at launch and would
    /// follow a planted `export/` → `archive/` link (C2).
    static func spawnWithDirectoryFd(
        executable: String,
        arguments: [String],
        directoryFd: Int32,
        stdin payload: Data,
        stdoutFd: Int32? = nil
    ) throws {
        // Process.currentDirectoryURL re-resolves cwd at launch.
        guard directoryFd >= 0 else {
            throw SessionVaultError.writeFailed("spawn")
        }
        if let stdoutFd, stdoutFd <= STDERR_FILENO {
            throw SessionVaultError.writeFailed("spawn")
        }
        var fds: [Int32] = [0, 0]
        let piped = fds.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.pipe(base)
        }
        guard piped == 0 else {
            throw SessionVaultError.writeFailed("spawn")
        }
        let readFd = fds[0]
        let writeFd = fds[1]
        _ = Darwin.fcntl(readFd, F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(writeFd, F_SETFD, FD_CLOEXEC)

        // Darwin overlays disagree on the file-actions type (opaque vs
        // optional). A 256-byte zeroed blob is larger than the C struct.
        // Call init/add/spawn/destroy through silgen + raw pointers.
        let actionsBytes = 256
        let actions = UnsafeMutableRawPointer.allocate(
            byteCount: actionsBytes,
            alignment: MemoryLayout<Int>.alignment
        )
        actions.initializeMemory(as: UInt8.self, repeating: 0, count: actionsBytes)
        defer { actions.deallocate() }
        guard scrumtraceSpawnActionsInit(actions) == 0 else {
            Darwin.close(readFd)
            Darwin.close(writeFd)
            throw SessionVaultError.writeFailed("spawn")
        }
        defer { _ = scrumtraceSpawnActionsDestroy(actions) }

        // posix_spawn_file_actions_addfchdir_np binds cwd to directoryFd.
        // Zip archive bytes go to stdoutFd (exclusive dest) so zip never
        // opens a dest path that could be a planted symlink (C2).
        var wired = scrumtraceAddFchdir(actions, directoryFd) == 0
            && scrumtraceAddDup2(actions, readFd, STDIN_FILENO) == 0
            && scrumtraceAddClose(actions, readFd) == 0
            && scrumtraceAddClose(actions, writeFd) == 0
        if let stdoutFd {
            wired = wired
                && scrumtraceAddDup2(actions, stdoutFd, STDOUT_FILENO) == 0
                && scrumtraceAddClose(actions, stdoutFd) == 0
        }
        guard wired else {
            Darwin.close(readFd)
            Darwin.close(writeFd)
            throw SessionVaultError.writeFailed("spawn")
        }

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map(scrumtraceDuplicatedCString)
        argv.append(nil)
        defer {
            for ptr in argv {
                if let ptr { free(ptr) }
            }
        }
        if argv.dropLast().contains(where: { $0 == nil }) {
            Darwin.close(readFd)
            Darwin.close(writeFd)
            throw SessionVaultError.writeFailed("spawn")
        }
        var env: [UnsafeMutablePointer<CChar>?] = ["PATH=/usr/bin:/bin", "LANG=C"].map(scrumtraceDuplicatedCString)
        env.append(nil)
        defer {
            for ptr in env {
                if let ptr { free(ptr) }
            }
        }
        if env.dropLast().contains(where: { $0 == nil }) {
            Darwin.close(readFd)
            Darwin.close(writeFd)
            throw SessionVaultError.writeFailed("spawn")
        }

        var pid: pid_t = 0
        let spawned = argv.withUnsafeBufferPointer { argvBuf -> Int32 in
            env.withUnsafeBufferPointer { envBuf -> Int32 in
                executable.withCString { path in
                    scrumtracePosixSpawn(
                        &pid,
                        path,
                        UnsafeRawPointer(actions),
                        nil,
                        argvBuf.baseAddress,
                        envBuf.baseAddress
                    )
                }
            }
        }
        Darwin.close(readFd)
        guard spawned == 0 else {
            Darwin.close(writeFd)
            throw SessionVaultError.writeFailed("spawn")
        }
        var wroteOk = payload.isEmpty
        if !payload.isEmpty {
            let written = payload.withUnsafeBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                var offset = 0
                let size = buf.count
                while offset < size {
                    let n = Darwin.write(writeFd, base.advanced(by: offset), size - offset)
                    if n < 0 {
                        if Darwin.errno == EINTR { continue }
                        return -1
                    }
                    if n == 0 { return -1 }
                    offset += Int(n)
                }
                return offset
            }
            wroteOk = written == payload.count
        }
        Darwin.close(writeFd)
        var status: Int32 = 0
        var waited: pid_t = -1
        repeat {
            waited = Darwin.waitpid(pid, &status, 0)
        } while waited < 0 && Darwin.errno == EINTR
        guard wroteOk, waited == pid, (status & 0o177) == 0, ((status >> 8) & 0xff) == 0 else {
            throw SessionVaultError.writeFailed("spawn")
        }
    }
}

enum MediaBudget {
    static let maxZipBytes = 35 * 1024 * 1024
    static let maxTasks = 8
    static let maxCandidateSlices = 12
    static let maxStills = 16
    static let clipWidth = 1280
    static let clipHeight = 720
    static let clipVideoBitrate = 1_200_000
    static let clipAudioBitrate = 96_000
    static let clipMinDuration: TimeInterval = 15
    static let clipMaxDuration: TimeInterval = 25
    static let clipMeanDuration: TimeInterval = 20
    /// Archive / export stills. 1440 made Retina desktop shots unreadable in
    /// the HTML brief (Settings text, two-window layouts). 2560 keeps a 13"
    /// Air native width; zip still drops extras under the 35 MB cap.
    static let stillMaxWidth = 2560
    /// Provider uploads stay smaller; models resize anyway and DeepSeek caps
    /// each image at 384 tokens.
    static let stillUploadMaxWidth = 1440
    static let stillJPEGQuality: CGFloat = 0.92
    static let keepConfidenceFloor = 0.55
    static let metadataSampleTimeoutMs: UInt64 = 200
    /// Archive movie cap. 3840×2160 at 4 fps. High bitrate so stills stay sharp
    /// (about 4 Mbit/frame vs ~0.2 Mbit/frame at 1080p30 / 6 Mbps).
    static let archiveMaxWidth = 3840
    static let archiveMaxHeight = 2160
    static let archiveFrameStep = 1
    static let archiveFrameTimescale = 4
    static let archiveExpectedFrameRate = 4
    static let archiveVideoBitrate = 16_000_000
    static let archiveVideoMaxBitrate = 24_000_000
    static let archiveKeyFrameInterval = 4
    /// Consecutive dropped realtime samples before capture fails. Time gate is
    /// `captureStallSeconds`; frame count is a backstop at 4 fps.
    static let captureStallFrames = 15
    static let captureStallSeconds: TimeInterval = 2.0
    static let manifestVersion = "1.1.0"
}

enum CaptureSessionState: String, Codable, Sendable {
    case recording
    case paused

    var allowsNewCapture: Bool {
        switch self {
        case .recording:
            return true
        case .paused:
            return false
        }
    }
}

enum PipelineStatus: String, Codable, Sendable {
    case idle
    case recording
    case paused
    case transcribing
    case slicing
    case evaluating
    case synthesizing
    case completed
    case offlineFailed = "offline_failed"
}

enum SliceTrigger: String, Codable, Sendable {
    case shot
    case pin
    case keyword
}

enum SliceAnalysisStatus: String, Codable, Sendable {
    case pending
    case success
    case offlineFailed = "offline_failed"
    case skipped
}

enum TaskKind: String, Codable, Sendable {
    case bug
    case decision
    case actionItem = "action_item"
    case architectureNote = "architecture_note"
    case openQuestion = "open_question"
    case improvement
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TaskKind(rawValue: raw) ?? .unknown
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum TaskStatus: String, Codable, Sendable {
    case confirmed
    case needsReview = "needs_review"
    case dropped

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TaskStatus(rawValue: raw) ?? .needsReview
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum CandidateDecision: String, Codable, Sendable {
    case keep
    case needsReview = "needs_review"
    case drop

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CandidateDecision(rawValue: raw) ?? .needsReview
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum ShotSource: String, Codable, Sendable {
    case voice
    case typed
    case mixed
}

enum SessionEventKind: String, Codable, Sendable {
    case start
    case stop
    case pause
    case resume
    case pin
    case shot
    case url
    case window
    case privacyPause = "privacy_pause"
    case error
}

struct DurationPair: Codable, Sendable, Hashable {
    var wallSeconds: TimeInterval
    var mediaSeconds: TimeInterval

    enum CodingKeys: String, CodingKey {
        case wallSeconds = "wall_seconds"
        case mediaSeconds = "media_seconds"
    }
}

struct PauseInterval: Codable, Sendable, Hashable {
    var pauseWall: TimeInterval
    var resumeWall: TimeInterval?
    var duration: TimeInterval

    enum CodingKeys: String, CodingKey {
        case pauseWall = "pause_wall"
        case resumeWall = "resume_wall"
        case duration
    }

    init(pauseWall: TimeInterval, resumeWall: TimeInterval?) {
        self.pauseWall = pauseWall
        self.resumeWall = resumeWall
        if let resumeWall {
            self.duration = max(0, resumeWall - pauseWall)
        } else {
            self.duration = 0
        }
    }

    mutating func close(at resumeWall: TimeInterval) {
        self.resumeWall = resumeWall
        self.duration = max(0, resumeWall - pauseWall)
    }

    /// CL-04: rebuild closed pause intervals from `events.jsonl` after a crash
    /// left `manifest.pauses` empty.
    static func rebuild(from events: [SessionEvent]) -> [PauseInterval] {
        var pauses: [PauseInterval] = []
        for event in events {
            switch event.kind {
            case .pause, .privacyPause:
                if pauses.last?.resumeWall == nil, !pauses.isEmpty {
                    continue
                }
                pauses.append(PauseInterval(pauseWall: event.tWall, resumeWall: nil))
            case .resume:
                guard var last = pauses.last, last.resumeWall == nil else { continue }
                last.close(at: event.tWall)
                pauses[pauses.count - 1] = last
            case .start, .stop, .pin, .shot, .url, .window, .error:
                continue
            }
        }
        return pauses
    }
}

/// Display rectangle recorded into the archive movie. Default is the whole main display.
///
/// `displayID` is the identity of the display (`CGDirectDisplayID`); 0 means "the main display at Start"
/// (`CGMainDisplayID()`). `displayName` is a label for menus and the overlay only: two identical monitors
/// share a name, so it is never used to match a display.
struct CaptureArea: Codable, Equatable, Sendable {
    var capturesFullDisplay: Bool
    var displayID: UInt32
    var originX: Double
    var originY: Double
    var widthPoints: Double
    var heightPoints: Double
    var backingScale: Double
    /// `NSScreen.localizedName` when the area was picked. Optional so settings saved before display
    /// selection existed still decode.
    var displayName: String? = nil

    static let entireDisplay = CaptureArea(
        capturesFullDisplay: true,
        displayID: 0,
        originX: 0,
        originY: 0,
        widthPoints: 0,
        heightPoints: 0,
        backingScale: 1
    )

    /// The whole of one specific display.
    static func fullDisplay(id: UInt32, name: String) -> CaptureArea {
        CaptureArea(
            capturesFullDisplay: true,
            displayID: id,
            originX: 0,
            originY: 0,
            widthPoints: 0,
            heightPoints: 0,
            backingScale: 1,
            displayName: name.isEmpty ? nil : name
        )
    }

    var isEntireDisplay: Bool {
        capturesFullDisplay || widthPoints < 2 || heightPoints < 2
    }

    /// True for the "main display" choice, which resolves to `CGMainDisplayID()` at Start.
    var targetsMainDisplay: Bool {
        displayID == 0
    }

    var summary: String {
        if isEntireDisplay {
            if targetsMainDisplay {
                return "Main display"
            }
            if let displayName, !displayName.isEmpty {
                return "Display: \(displayName)"
            }
            return "Display \(displayID)"
        }
        return "\(Int(widthPoints.rounded()))×\(Int(heightPoints.rounded())) region"
    }

    func sourceRect() -> CGRect {
        CGRect(x: originX, y: originY, width: widthPoints, height: heightPoints)
    }

    func pixelSize(displayPixelWidth: Int, displayPixelHeight: Int) -> (width: Int, height: Int) {
        if isEntireDisplay {
            return (displayPixelWidth, displayPixelHeight)
        }
        let scale = backingScale > 0 ? backingScale : 1
        let width = Int((widthPoints * scale).rounded())
        let height = Int((heightPoints * scale).rounded())
        return (max(width, 2), max(height, 2))
    }

    func pixelCrop(imageWidth: Int, imageHeight: Int) -> CGRect {
        let scale = backingScale > 0 ? backingScale : 1
        let x = max(0, Int((originX * scale).rounded()))
        let y = max(0, Int((originY * scale).rounded()))
        let width = min(max(Int((widthPoints * scale).rounded()), 2), max(imageWidth - x, 2))
        let height = min(max(Int((heightPoints * scale).rounded()), 2), max(imageHeight - y, 2))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    enum CodingKeys: String, CodingKey {
        case capturesFullDisplay = "captures_full_display"
        case displayID = "display_id"
        case originX = "origin_x"
        case originY = "origin_y"
        case widthPoints = "width_points"
        case heightPoints = "height_points"
        case backingScale = "backing_scale"
        case displayName = "display_name"
    }
}

/// One connected display as the menu, Settings, the overlay and the recorder see it.
struct DisplayCandidate: Equatable, Sendable {
    var id: UInt32
    var name: String
    /// Point size, for labels only.
    var width: Int
    var height: Int
    /// `id == CGMainDisplayID()`: the display with the menu bar.
    var isMain: Bool
}

enum CaptureDisplayResolution: Equatable, Sendable {
    case display(UInt32)
    case missing
}

/// Which connected display a `CaptureArea` records. Identity is the display ID only: a saved display that
/// is not connected is `.missing`, never another display with the same name or "the first one".
enum CaptureDisplayResolver {
    static func resolve(_ area: CaptureArea, among candidates: [DisplayCandidate]) -> CaptureDisplayResolution {
        if area.targetsMainDisplay {
            guard let main = candidates.first(where: { $0.isMain }) else { return .missing }
            return .display(main.id)
        }
        guard candidates.contains(where: { $0.id == area.displayID }) else { return .missing }
        return .display(area.displayID)
    }

    /// The id the recorder must land on, computed before capture starts so the metadata gate and the
    /// recorder agree. `mainID` is `CGMainDisplayID()` on a Mac.
    static func pinnedDisplayID(for area: CaptureArea, mainID: UInt32) -> UInt32 {
        area.targetsMainDisplay ? mainID : area.displayID
    }

    static let missingMessage = "The chosen display is no longer connected. Start again and pick a display."

    /// Menu / overlay row text. Identical monitors get an index and a position so the rows differ.
    static func label(for candidate: DisplayCandidate, among candidates: [DisplayCandidate]) -> String {
        let sameName = candidates.filter { $0.name == candidate.name }
        var text = candidate.name.isEmpty ? "Display \(candidate.id)" : candidate.name
        if sameName.count > 1, let index = sameName.firstIndex(where: { $0.id == candidate.id }) {
            text += " \(index + 1)"
        }
        if candidate.isMain {
            text += " (main)"
        }
        return text
    }
}

/// One window chosen at Start. Only that window is recorded, Shots see only that window, and metadata is sampled
/// only while its app is in front. Window IDs do not survive a relaunch, so this is never persisted.
struct CaptureWindowTarget: Equatable, Sendable {
    var windowID: UInt32
    var processID: Int32
    var appName: String
    var windowTitle: String

    /// Chooser row. Shown on screen only, never written to AgentLog (no titles there).
    var label: String {
        let title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? appName : "\(appName): \(title)"
    }

    /// Status line and menu text. App name only, so a private tab title is not repeated in the menu bar.
    var summary: String {
        "Window: \(appName)"
    }
}

struct ProductContext: Codable, Sendable, Hashable {
    var appName: String
    var repoURL: String
    var techStack: String
    var contextID: String? = nil
    var contextName: String? = nil

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case repoURL = "repo_url"
        case techStack = "tech_stack"
        case contextID = "context_id"
        case contextName = "context_name"
    }

    static let empty = ProductContext(appName: "", repoURL: "", techStack: "")
}

struct ShotRecord: Codable, Sendable, Identifiable, Hashable {
    var id: String
    var tMedia: TimeInterval
    var rawPath: String
    var annotatedPath: String?
    var exportPath: String? = nil
    var note: String
    var source: ShotSource

    /// Annotated PNG exists only after Save. Unsaved Shots still have the raw frame.
    var stillCandidates: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in [annotatedPath, rawPath] {
            guard let path, !path.isEmpty, seen.insert(path).inserted else { continue }
            out.append(path)
        }
        return out
    }

    enum CodingKeys: String, CodingKey {
        case id
        case tMedia = "t_media"
        case rawPath = "raw_path"
        case annotatedPath = "annotated_path"
        case exportPath = "export_path"
        case note
        case source
    }
}

struct SliceRecord: Codable, Sendable, Identifiable, Hashable {
    var sliceId: String
    var startMedia: TimeInterval
    var endMedia: TimeInterval
    var trigger: SliceTrigger
    var associatedShotId: String?
    var clipPath: String?
    var exportClipPath: String? = nil
    var stills: [String]
    var analysisStatus: SliceAnalysisStatus
    var score: Double
    var mediaSent: [String]? = nil
    var anchorIds: [String] = []
    var stillEvidence: [SliceStillEvidence] = []
    var evidenceGaps: [String] = []
    /// Per-destination state is canonical for comparison sessions. The legacy
    /// `analysis_status` remains as a conservative compatibility summary.
    var serviceEvaluations: [SliceServiceEvaluation] = []

    var id: String { sliceId }

    init(sliceId: String, startMedia: TimeInterval, endMedia: TimeInterval, trigger: SliceTrigger, associatedShotId: String?, clipPath: String?, exportClipPath: String? = nil, stills: [String], analysisStatus: SliceAnalysisStatus, score: Double, mediaSent: [String]? = nil, serviceEvaluations: [SliceServiceEvaluation] = [], anchorIds: [String] = [], stillEvidence: [SliceStillEvidence] = [], evidenceGaps: [String] = []) {
        self.sliceId = sliceId; self.startMedia = startMedia; self.endMedia = endMedia
        self.trigger = trigger; self.associatedShotId = associatedShotId; self.clipPath = clipPath
        self.exportClipPath = exportClipPath; self.stills = stills; self.analysisStatus = analysisStatus
        self.score = score; self.mediaSent = mediaSent; self.serviceEvaluations = serviceEvaluations; self.anchorIds = anchorIds
        self.stillEvidence = stillEvidence; self.evidenceGaps = evidenceGaps
    }

    /// Drop clip/still paths that were never written (failed encode or still grab).
    func withExistingMedia(sessionURL: URL) -> SliceRecord {
        var copy = self
        if let clip = clipPath, ExportRel.existingSessionFile(clip, sessionURL: sessionURL) == nil {
            copy.clipPath = nil
            if !copy.evidenceGaps.contains("clip_unavailable") { copy.evidenceGaps.append("clip_unavailable") }
        }
        if let exported = exportClipPath, ExportRel.existingSessionFile(exported, sessionURL: sessionURL) == nil {
            copy.exportClipPath = nil
        }
        copy.stills = stills.filter { ExportRel.existingSessionFile($0, sessionURL: sessionURL) != nil }
        copy.stillEvidence = stillEvidence.filter {
            copy.stills.contains($0.path) && ExportRel.existingSessionFile($0.path, sessionURL: sessionURL) != nil
        }
        return copy
    }

    enum CodingKeys: String, CodingKey {
        case sliceId = "slice_id"
        case startMedia = "start_media"
        case endMedia = "end_media"
        case trigger
        case associatedShotId = "associated_shot_id"
        case clipPath = "clip_path"
        case exportClipPath = "export_clip_path"
        case stills
        case analysisStatus = "analysis_status"
        case score
        case mediaSent = "media_sent"
        case serviceEvaluations = "service_evaluations"
        case anchorIds = "anchor_ids"
        case stillEvidence = "still_evidence"
        case evidenceGaps = "evidence_gaps"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sliceId = try c.decode(String.self, forKey: .sliceId)
        startMedia = try c.decode(TimeInterval.self, forKey: .startMedia)
        endMedia = try c.decode(TimeInterval.self, forKey: .endMedia)
        trigger = try c.decode(SliceTrigger.self, forKey: .trigger)
        associatedShotId = try c.decodeIfPresent(String.self, forKey: .associatedShotId)
        clipPath = try c.decodeIfPresent(String.self, forKey: .clipPath)
        exportClipPath = try c.decodeIfPresent(String.self, forKey: .exportClipPath)
        stills = try c.decode([String].self, forKey: .stills)
        analysisStatus = try c.decode(SliceAnalysisStatus.self, forKey: .analysisStatus)
        score = try c.decode(Double.self, forKey: .score)
        mediaSent = try c.decodeIfPresent([String].self, forKey: .mediaSent)
        serviceEvaluations = try c.decodeIfPresent([SliceServiceEvaluation].self, forKey: .serviceEvaluations) ?? []
        anchorIds = try c.decodeIfPresent([String].self, forKey: .anchorIds) ?? []
        stillEvidence = try c.decodeIfPresent([SliceStillEvidence].self, forKey: .stillEvidence) ?? []
        evidenceGaps = try c.decodeIfPresent([String].self, forKey: .evidenceGaps) ?? []
    }
}

struct SliceStillEvidence: Codable, Sendable, Hashable {
    var path: String
    var requestedMedia: TimeInterval
    var actualMedia: TimeInterval

    enum CodingKeys: String, CodingKey {
        case path
        case requestedMedia = "requested_media"
        case actualMedia = "actual_media"
    }
}

struct SliceServiceEvaluation: Codable, Sendable, Hashable, Identifiable {
    var serviceId: String
    var serviceName: String
    var provider: String
    var model: String
    var status: SliceAnalysisStatus
    var mediaSent: [String]
    var inputFingerprint: String? = nil
    var destination: UploadDestination? = nil
    var diagnostic: String? = nil
    var id: String { serviceId }

    enum CodingKeys: String, CodingKey {
        case inputFingerprint = "input_fingerprint"
        case destination, diagnostic
        case serviceId = "service_id"
        case serviceName = "service_name"
        case provider, model, status
        case mediaSent = "media_sent"
    }
}

struct QuoteRecord: Codable, Sendable, Hashable {
    var speaker: String
    var text: String
    var tMediaStart: TimeInterval
    var tMediaEnd: TimeInterval

    enum CodingKeys: String, CodingKey {
        case speaker
        case text
        case tMediaStart = "t_media_start"
        case tMediaEnd = "t_media_end"
    }
}

struct TaskRecord: Codable, Sendable, Identifiable, Hashable {
    var taskId: String
    var sourceSliceId: String
    var kind: TaskKind
    var status: TaskStatus
    var title: String
    var observed: String
    var stated: String
    var inferred: String
    var agentInstructions: String
    var quotes: [QuoteRecord]
    var evidenceMedia: [String]
    var confidence: Double
    /// Nil is a legacy/local review row. Provider-produced findings always
    /// carry this non-secret source snapshot.
    var serviceId: String? = nil
    var serviceName: String? = nil
    var serviceModel: String? = nil

    var id: String { taskId }

    enum CodingKeys: String, CodingKey {
        case taskId = "task_id"
        case sourceSliceId = "source_slice_id"
        case kind
        case status
        case title
        case observed
        case stated
        case inferred
        case agentInstructions = "agent_instructions"
        case quotes
        case evidenceMedia = "evidence_media"
        case confidence
        case serviceId = "service_id"
        case serviceName = "service_name"
        case serviceModel = "service_model"
    }

    init(
        taskId: String,
        sourceSliceId: String,
        kind: TaskKind,
        status: TaskStatus,
        title: String,
        observed: String,
        stated: String,
        inferred: String,
        agentInstructions: String,
        quotes: [QuoteRecord],
        evidenceMedia: [String],
        confidence: Double
    ) {
        self.taskId = taskId
        self.sourceSliceId = sourceSliceId
        self.kind = kind
        self.status = status
        self.title = title
        self.observed = observed
        self.stated = stated
        self.inferred = inferred
        self.agentInstructions = agentInstructions
        self.quotes = quotes
        self.evidenceMedia = evidenceMedia
        self.confidence = confidence
        self.serviceId = nil
        self.serviceName = nil
        self.serviceModel = nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try container.decode(String.self, forKey: .taskId)
        sourceSliceId = try container.decode(String.self, forKey: .sourceSliceId)
        kind = try container.decode(TaskKind.self, forKey: .kind)
        status = try container.decode(TaskStatus.self, forKey: .status)
        title = try container.decode(String.self, forKey: .title)
        observed = try container.decodeIfPresent(String.self, forKey: .observed) ?? ""
        stated = try container.decodeIfPresent(String.self, forKey: .stated) ?? ""
        inferred = try container.decodeIfPresent(String.self, forKey: .inferred) ?? ""
        agentInstructions = try container.decodeIfPresent(String.self, forKey: .agentInstructions) ?? ""
        quotes = try container.decodeIfPresent([QuoteRecord].self, forKey: .quotes) ?? []
        evidenceMedia = try container.decodeIfPresent([String].self, forKey: .evidenceMedia) ?? []
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence) ?? 0
        serviceId = try container.decodeIfPresent(String.self, forKey: .serviceId)
        serviceName = try container.decodeIfPresent(String.self, forKey: .serviceName)
        serviceModel = try container.decodeIfPresent(String.self, forKey: .serviceModel)
    }
}

/// D7: when the pack can only keep `maxTasks`, human shots and `confirmed` win.
/// Shot-backed rows are never silently dropped; only keyword/clip extras trim.
enum TaskRanking {
    static func selectForPack(_ tasks: [TaskRecord], limit: Int = MediaBudget.maxTasks) -> [TaskRecord] {
        let kept = tasks.filter { $0.status != .dropped }
        let sorted = kept.sorted(by: moreImportant)
        let shotBacked = sorted.filter { isShotBacked($0) }
        let rest = sorted.filter { !isShotBacked($0) }
        let room = max(0, limit - shotBacked.count)
        let selected = shotBacked + Array(rest.prefix(room))
        return selected.enumerated().map { index, task in
            var copy = task
            copy.taskId = String(format: "TASK-%02d", index + 1)
            return copy
        }
    }

    static func isShotBacked(_ task: TaskRecord) -> Bool {
        task.evidenceMedia.contains { path in
            path.lowercased().contains("shots/")
        }
    }

    static func moreImportant(lhs: TaskRecord, rhs: TaskRecord) -> Bool {
        let leftShot = isShotBacked(lhs)
        let rightShot = isShotBacked(rhs)
        if leftShot != rightShot { return leftShot }
        let leftRank = statusRank(lhs.status)
        let rightRank = statusRank(rhs.status)
        if leftRank != rightRank { return leftRank > rightRank }
        if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
        return lhs.taskId < rhs.taskId
    }

    private static func statusRank(_ status: TaskStatus) -> Int {
        switch status {
        case .confirmed: return 2
        case .needsReview: return 1
        case .dropped: return 0
        }
    }
}

struct CandidateRecord: Codable, Sendable, Hashable {
    var decision: CandidateDecision
    var confidence: Double
    var kind: TaskKind
    var title: String
    var observed: String
    var stated: String
    var inferred: String
    var agentInstructionsDraft: String
    var quotes: [QuoteRecord]
    var frameReferences: [String]

    enum CodingKeys: String, CodingKey {
        case decision
        case confidence
        case kind
        case title
        case observed
        case stated
        case inferred
        case agentInstructionsDraft = "agent_instructions_draft"
        case agentInstructions = "agent_instructions"
        case quotes
        case frameReferences = "frame_references"
    }

    init(
        decision: CandidateDecision,
        confidence: Double,
        kind: TaskKind,
        title: String,
        observed: String,
        stated: String,
        inferred: String,
        agentInstructionsDraft: String,
        quotes: [QuoteRecord],
        frameReferences: [String]
    ) {
        self.decision = decision
        self.confidence = confidence
        self.kind = kind
        self.title = title
        self.observed = observed
        self.stated = stated
        self.inferred = inferred
        self.agentInstructionsDraft = agentInstructionsDraft
        self.quotes = quotes
        self.frameReferences = frameReferences
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decision = try container.decode(CandidateDecision.self, forKey: .decision)
        confidence = try container.decode(Double.self, forKey: .confidence)
        kind = try container.decode(TaskKind.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        observed = try container.decodeIfPresent(String.self, forKey: .observed) ?? ""
        stated = try container.decodeIfPresent(String.self, forKey: .stated) ?? ""
        inferred = try container.decodeIfPresent(String.self, forKey: .inferred) ?? ""
        agentInstructionsDraft = try container.decodeIfPresent(String.self, forKey: .agentInstructionsDraft)
            ?? container.decodeIfPresent(String.self, forKey: .agentInstructions)
            ?? ""
        quotes = try container.decodeIfPresent([QuoteRecord].self, forKey: .quotes) ?? []
        frameReferences = try container.decodeIfPresent([String].self, forKey: .frameReferences) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(decision, forKey: .decision)
        try container.encode(confidence, forKey: .confidence)
        try container.encode(kind, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encode(observed, forKey: .observed)
        try container.encode(stated, forKey: .stated)
        try container.encode(inferred, forKey: .inferred)
        try container.encode(agentInstructionsDraft, forKey: .agentInstructionsDraft)
        try container.encode(quotes, forKey: .quotes)
        try container.encode(frameReferences, forKey: .frameReferences)
    }
}

struct CandidateEvaluationResponse: Codable, Sendable {
    var candidates: [CandidateRecord]
}

struct SessionEvent: Codable, Sendable {
    var tWall: TimeInterval
    var tMedia: TimeInterval
    var kind: SessionEventKind
    var payload: [String: String]

    enum CodingKeys: String, CodingKey {
        case tWall = "t_wall"
        case tMedia = "t_media"
        case kind
        case payload
    }
}

struct TranscriptWord: Codable, Sendable, Hashable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    var speaker: String?
    var words: [TranscriptWord]
    var source: String? = nil
    var speakerAttribution: SpeakerAttribution? = nil
    var speakerCandidates: [String]? = nil
}

struct TranscriptionAnalysis: Codable, Sendable, Hashable {
    var source: String
    /// transcribed, recovered, no_speech, unrecognized, or failed.
    var status: String
}

struct FullTranscript: Codable, Sendable {
    var sessionId: String
    var language: String
    /// All languages reported by the transcription engine. `language` remains
    /// a compatibility/display hint; never discard the detected list.
    var detectedLanguages: [String]? = nil
    var segments: [TranscriptSegment]
    var speakers: [SessionSpeaker]? = nil
    var speakerAnalysis: [SpeakerAnalysis]? = nil
    var transcriptionAnalysis: [TranscriptionAnalysis]? = nil
    /// Capture sources, not individual people: `room` and/or `system`.
    var sources: [String]? = nil
    /// Untimed cloud text is reviewable but cannot drive clips or become primary.
    var untimedText: String? = nil

    var hasUsableText: Bool {
        segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            || !(untimedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasTimedSegments: Bool {
        segments.contains { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Empty legacy transcripts were previously marked complete, even when
    /// speakers were detected. Retry must run ASR again, not reuse that empty file.
    var needsTranscriptionRetry: Bool {
        if let analysis = transcriptionAnalysis, !analysis.isEmpty {
            return analysis.contains { $0.status == "unrecognized" || $0.status == "failed" }
        }
        return !hasUsableText
    }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case language
        case detectedLanguages = "detected_languages"
        case segments
        case sources
        case speakers
        case speakerAnalysis = "speaker_analysis"
        case transcriptionAnalysis = "transcription_analysis"
        case untimedText = "untimed_text"
    }
}

/// What landed in `archive/audio.wav` vs `archive/session.mp4` audio.
struct CaptureAudioLayout: Codable, Sendable, Hashable {
    var microphoneWav: Bool
    var systemAudioInMovie: Bool
    var wavStartMediaSeconds: TimeInterval?
    /// Which display the archive movie shows and at what configured output size (after even-rounding and
    /// the 3840×2160 cap). Private archive provenance; absent in files written before display selection.
    var displayID: UInt32?
    var displayName: String?
    var captureWidth: Int?
    var captureHeight: Int?

    init(
        microphoneWav: Bool,
        systemAudioInMovie: Bool,
        wavStartMediaSeconds: TimeInterval? = nil,
        displayID: UInt32? = nil,
        displayName: String? = nil,
        captureWidth: Int? = nil,
        captureHeight: Int? = nil
    ) {
        self.microphoneWav = microphoneWav
        self.systemAudioInMovie = systemAudioInMovie
        self.wavStartMediaSeconds = wavStartMediaSeconds
        self.displayID = displayID
        self.displayName = displayName
        self.captureWidth = captureWidth
        self.captureHeight = captureHeight
    }

    enum CodingKeys: String, CodingKey {
        case microphoneWav = "microphone_wav"
        case systemAudioInMovie = "system_audio_in_movie"
        case wavStartMediaSeconds = "wav_start_media_seconds"
        case displayID = "display_id"
        case displayName = "display_name"
        case captureWidth = "capture_width"
        case captureHeight = "capture_height"
    }

    static let both = CaptureAudioLayout(
        microphoneWav: true,
        systemAudioInMovie: true,
        wavStartMediaSeconds: nil
    )

    static func load(sessionURL: URL) -> CaptureAudioLayout {
        // Missing layout: WAV may be the system-audio fallback
        // (`if !microphoneWav { writeWav }`). `.both` would label that WAV as
        // room and also transcribe the movie (duplicate + wrong speaker).
        let unknownMic = CaptureAudioLayout(
            microphoneWav: false,
            systemAudioInMovie: true,
            wavStartMediaSeconds: nil
        )
        guard ExportRel.existingSessionFile(ScrumTracePath.captureLayout, sessionURL: sessionURL) != nil else {
            return unknownMic
        }
        guard let data = ExportRel.readContainedData(
            relative: ScrumTracePath.captureLayout,
            sessionURL: sessionURL
        ),
              let layout = try? JSONDecoder().decode(CaptureAudioLayout.self, from: data) else {
            // File is present but unreadable: dual-pass rather than dropping
            // movie system audio (Gate 3). Do not use `.both` here — tests
            // pin that missing files must not take that path.
            return CaptureAudioLayout(
                microphoneWav: true,
                systemAudioInMovie: true,
                wavStartMediaSeconds: nil
            )
        }
        return layout
    }

    func write(sessionURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try ExportRel.writeContainedData(
            try encoder.encode(self),
            relative: ScrumTracePath.captureLayout,
            sessionURL: sessionURL
        )
    }

    /// Room mic WAV is a different source from movie system audio. If WAV *is*
    /// system audio (no mic tap), transcribing the movie would duplicate it.
    func shouldTranscribeMovie(wavExists: Bool, movieExists: Bool) -> Bool {
        guard movieExists, systemAudioInMovie else { return false }
        if microphoneWav { return true }
        return !wavExists
    }
}

/// Gate 3 / Gate 6 measurements. Archive-only — never on the export allow-list.
struct PipelineTiming: Codable, Sendable, Hashable {
    var whisperWallSeconds: TimeInterval?
    var whisperSources: [String]
    var whisperIncomplete: Bool
    var zipBytes: Int?
    var exportFolderBytes: Int?
    var omittedCount: Int
    /// Wall seconds the speech model took to load inside this run; absent when it was already loaded.
    var whisperLoadSeconds: TimeInterval?
    /// Wall seconds per processing stage that ran, keyed by `ProcessingStage.rawValue`. Feeds the panel's expectations.
    var stageSeconds: [String: TimeInterval]

    static func markTranscriptionStarted(sessionURL: URL) throws {
        var timing = load(sessionURL: sessionURL) ?? PipelineTiming()
        timing.whisperIncomplete = false
        try timing.write(sessionURL: sessionURL)
    }

    enum CodingKeys: String, CodingKey {
        case whisperWallSeconds = "whisper_wall_seconds"
        case whisperSources = "whisper_sources"
        case whisperIncomplete = "whisper_incomplete"
        case zipBytes = "zip_bytes"
        case exportFolderBytes = "export_folder_bytes"
        case omittedCount = "omitted_count"
        case whisperLoadSeconds = "whisper_load_seconds"
        case stageSeconds = "stage_seconds"
    }

    init(
        whisperWallSeconds: TimeInterval? = nil,
        whisperSources: [String] = [],
        whisperIncomplete: Bool = false,
        zipBytes: Int? = nil,
        exportFolderBytes: Int? = nil,
        omittedCount: Int = 0,
        whisperLoadSeconds: TimeInterval? = nil,
        stageSeconds: [String: TimeInterval] = [:]
    ) {
        self.whisperWallSeconds = whisperWallSeconds
        self.whisperSources = whisperSources
        self.whisperIncomplete = whisperIncomplete
        self.zipBytes = zipBytes
        self.exportFolderBytes = exportFolderBytes
        self.omittedCount = omittedCount
        self.whisperLoadSeconds = whisperLoadSeconds
        self.stageSeconds = stageSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        whisperWallSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .whisperWallSeconds)
        whisperSources = try container.decodeIfPresent([String].self, forKey: .whisperSources) ?? []
        whisperIncomplete = try container.decodeIfPresent(Bool.self, forKey: .whisperIncomplete) ?? false
        zipBytes = try container.decodeIfPresent(Int.self, forKey: .zipBytes)
        exportFolderBytes = try container.decodeIfPresent(Int.self, forKey: .exportFolderBytes)
        omittedCount = try container.decodeIfPresent(Int.self, forKey: .omittedCount) ?? 0
        whisperLoadSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .whisperLoadSeconds)
        stageSeconds = try container.decodeIfPresent([String: TimeInterval].self, forKey: .stageSeconds) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(whisperWallSeconds, forKey: .whisperWallSeconds)
        try container.encode(whisperSources, forKey: .whisperSources)
        try container.encode(whisperIncomplete, forKey: .whisperIncomplete)
        try container.encodeIfPresent(zipBytes, forKey: .zipBytes)
        try container.encodeIfPresent(exportFolderBytes, forKey: .exportFolderBytes)
        try container.encode(omittedCount, forKey: .omittedCount)
        try container.encodeIfPresent(whisperLoadSeconds, forKey: .whisperLoadSeconds)
        if !stageSeconds.isEmpty {
            try container.encode(stageSeconds, forKey: .stageSeconds)
        }
    }

    static func load(sessionURL: URL) -> PipelineTiming? {
        guard ExportRel.existingSessionFile(ScrumTracePath.pipelineTiming, sessionURL: sessionURL) != nil else {
            return nil
        }
        guard let data = ExportRel.readContainedData(
            relative: ScrumTracePath.pipelineTiming,
            sessionURL: sessionURL
        ) else { return nil }
        return try? JSONDecoder().decode(PipelineTiming.self, from: data)
    }

    func write(sessionURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try ExportRel.writeContainedData(
            try encoder.encode(self),
            relative: ScrumTracePath.pipelineTiming,
            sessionURL: sessionURL
        )
    }
}

struct WindowMetadata: Sendable, Hashable {
    var appName: String
    var windowTitle: String
    var bundleIdentifier: String
    var url: String?
}

struct SessionManifest: Codable, Sendable {
    var manifestVersion: String
    var sessionId: String
    var createdAt: Date
    /// The Session status and done Stages. Saved flat as `pipeline_status` and `completed_stages`.
    private var savedLifecycle: SessionLifecycle
    var lifecycle: SessionLifecycle { savedLifecycle }
    var duration: DurationPair
    var pauses: [PauseInterval]
    var productContext: ProductContext
    var shots: [ShotRecord]
    var slices: [SliceRecord]
    var tasks: [TaskRecord]
    var includeFullTranscriptInZip: Bool
    var uploadConsent: UploadConsent
    var omitted: [OmittedAsset]
    var captureEnvironment: SessionEnvironment? = nil
    var importOrigin: SessionImportOrigin? = nil
    /// Absent on legacy manifests until local outline generation has actually run.
    var localProcedure: LocalProcedure? = nil

    enum CodingKeys: String, CodingKey {
        case manifestVersion = "manifest_version"
        case sessionId = "session_id"
        case createdAt = "created_at"
        case pipelineStatus = "pipeline_status"
        case duration
        case pauses
        case productContext = "product_context"
        case shots
        case slices
        case tasks
        case completedStages = "completed_stages"
        case includeFullTranscriptInZip = "include_full_transcript_in_zip"
        case uploadConsent = "upload_consent"
        case omitted
        case captureEnvironment = "capture_environment"
        case importOrigin = "import_origin"
        case localProcedure = "local_procedure"
    }

    static func makeNew(sessionId: String, product: ProductContext) -> SessionManifest {
        SessionManifest(
            manifestVersion: MediaBudget.manifestVersion,
            sessionId: sessionId,
            createdAt: Date(),
            savedLifecycle: .new,
            duration: DurationPair(wallSeconds: 0, mediaSeconds: 0),
            pauses: [],
            productContext: product,
            shots: [],
            slices: [],
            tasks: [],
            includeFullTranscriptInZip: false,
            uploadConsent: .denied,
            omitted: [],
            localProcedure: nil
        )
    }

    func hasCompleted(_ stage: PipelineStatus) -> Bool {
        completedStages.contains(stage)
    }

    // Expose transitions without granting callers write access to the whole lifecycle.
    mutating func recordCapture(_ phase: CapturePhase) { savedLifecycle.recordCapture(phase) }
    mutating func recordStop() { savedLifecycle.recordStop() }
    mutating func recordQuit(hasMedia: Bool, captureClosed: Bool) {
        savedLifecycle.recordQuit(hasMedia: hasMedia, captureClosed: captureClosed)
    }

    mutating func begin(_ stage: SessionLifecycle.Stage) { savedLifecycle.begin(stage) }
    mutating func complete(_ stage: SessionLifecycle.Stage) { savedLifecycle.complete(stage) }
    mutating func invalidate(from stage: SessionLifecycle.Stage) { savedLifecycle.invalidate(from: stage) }
    mutating func clearAllStages() { savedLifecycle.clearAllStages() }
    mutating func finish(offlineFailed: Bool) { savedLifecycle.finish(offlineFailed: offlineFailed) }
    mutating func markOfflineFailed() { savedLifecycle.markOfflineFailed() }
    mutating func takeStatus(from live: SessionLifecycle) { savedLifecycle.takeStatus(from: live) }

    var pipelineStatus: PipelineStatus { lifecycle.status }
    var completedStages: [PipelineStatus] { lifecycle.completedStages }
}

/// Hand-written to keep the lifecycle flat in the saved JSON; it matches what Swift synthesized before.
extension SessionManifest {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        manifestVersion = try container.decode(String.self, forKey: .manifestVersion)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        savedLifecycle = SessionLifecycle(
            status: try container.decode(PipelineStatus.self, forKey: .pipelineStatus),
            completedStages: try container.decode([PipelineStatus].self, forKey: .completedStages)
        )
        duration = try container.decode(DurationPair.self, forKey: .duration)
        pauses = try container.decode([PauseInterval].self, forKey: .pauses)
        productContext = try container.decode(ProductContext.self, forKey: .productContext)
        shots = try container.decode([ShotRecord].self, forKey: .shots)
        slices = try container.decode([SliceRecord].self, forKey: .slices)
        tasks = try container.decode([TaskRecord].self, forKey: .tasks)
        includeFullTranscriptInZip = try container.decode(Bool.self, forKey: .includeFullTranscriptInZip)
        uploadConsent = try container.decode(UploadConsent.self, forKey: .uploadConsent)
        omitted = try container.decode([OmittedAsset].self, forKey: .omitted)
        captureEnvironment = try container.decodeIfPresent(SessionEnvironment.self, forKey: .captureEnvironment)
        importOrigin = try container.decodeIfPresent(SessionImportOrigin.self, forKey: .importOrigin)
        localProcedure = try container.decodeIfPresent(LocalProcedure.self, forKey: .localProcedure)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(manifestVersion, forKey: .manifestVersion)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(lifecycle.status, forKey: .pipelineStatus)
        try container.encode(duration, forKey: .duration)
        try container.encode(pauses, forKey: .pauses)
        try container.encode(productContext, forKey: .productContext)
        try container.encode(shots, forKey: .shots)
        try container.encode(slices, forKey: .slices)
        try container.encode(tasks, forKey: .tasks)
        try container.encode(lifecycle.completedStages, forKey: .completedStages)
        try container.encode(includeFullTranscriptInZip, forKey: .includeFullTranscriptInZip)
        try container.encode(uploadConsent, forKey: .uploadConsent)
        try container.encode(omitted, forKey: .omitted)
        try container.encodeIfPresent(captureEnvironment, forKey: .captureEnvironment)
        try container.encodeIfPresent(importOrigin, forKey: .importOrigin)
        try container.encodeIfPresent(localProcedure, forKey: .localProcedure)
    }
}

struct LocalProcedureLimits: Codable, Sendable, Hashable {
    var maxEntries: Int
    var maxQuoteCharacters: Int
    var maxQuoteBytes: Int
    var maxSerializedBytes: Int

    enum CodingKeys: String, CodingKey {
        case maxEntries = "max_entries"
        case maxQuoteCharacters = "max_quote_characters"
        case maxQuoteBytes = "max_quote_bytes"
        case maxSerializedBytes = "max_serialized_bytes"
    }
}

struct LocalProcedureExclusion: Codable, Sendable, Hashable {
    var sourceIndex: Int?
    var start: TimeInterval?
    var end: TimeInterval?
    var reason: String

    enum CodingKeys: String, CodingKey {
        case sourceIndex = "source_index"
        case start, end, reason
    }
}

struct LocalProcedureEvidenceTime: Codable, Sendable, Hashable {
    var path: String
    var requestedMedia: TimeInterval
    var actualMedia: TimeInterval

    enum CodingKeys: String, CodingKey {
        case path
        case requestedMedia = "requested_media"
        case actualMedia = "actual_media"
    }
}

/// Extractive, review-only procedure map. It is independent of task and clip caps.
struct LocalProcedure: Codable, Sendable, Hashable {
    var schemaVersion: Int
    var algorithmVersion: String
    var inputFingerprint: String
    var transcriptStatus: String
    var partial: Bool
    var chapters: [LocalProcedureChapter]
    var steps: [LocalProcedureStep]
    var anchors: [LocalProcedureAnchor]
    var evidenceTimes: [LocalProcedureEvidenceTime]
    var exclusions: [LocalProcedureExclusion]
    var limits: LocalProcedureLimits
    var candidateCount: Int
    var selectedWindowCount: Int
    var omittedEntryCount: Int
    var serializedByteCount: Int
    var sizeLimitExceeded: Bool
    var generatedAtVersion: String { algorithmVersion }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case algorithmVersion = "algorithm_version"
        case inputFingerprint = "input_fingerprint"
        case transcriptStatus = "transcript_status"
        case partial, chapters, steps, anchors, exclusions, limits
        case evidenceTimes = "evidence_times"
        case candidateCount = "candidate_count"
        case selectedWindowCount = "selected_window_count"
        case omittedEntryCount = "omitted_entry_count"
        case serializedByteCount = "serialized_byte_count"
        case sizeLimitExceeded = "size_limit_exceeded"
    }

    init(
        schemaVersion: Int,
        algorithmVersion: String,
        inputFingerprint: String,
        transcriptStatus: String,
        partial: Bool,
        chapters: [LocalProcedureChapter],
        steps: [LocalProcedureStep],
        anchors: [LocalProcedureAnchor],
        evidenceTimes: [LocalProcedureEvidenceTime],
        exclusions: [LocalProcedureExclusion],
        limits: LocalProcedureLimits,
        candidateCount: Int,
        selectedWindowCount: Int,
        omittedEntryCount: Int,
        serializedByteCount: Int,
        sizeLimitExceeded: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.algorithmVersion = algorithmVersion
        self.inputFingerprint = inputFingerprint
        self.transcriptStatus = transcriptStatus
        self.partial = partial
        self.chapters = chapters
        self.steps = steps
        self.anchors = anchors
        self.evidenceTimes = evidenceTimes
        self.exclusions = exclusions
        self.limits = limits
        self.candidateCount = candidateCount
        self.selectedWindowCount = selectedWindowCount
        self.omittedEntryCount = omittedEntryCount
        self.serializedByteCount = serializedByteCount
        self.sizeLimitExceeded = sizeLimitExceeded
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        algorithmVersion = try c.decodeIfPresent(String.self, forKey: .algorithmVersion) ?? "legacy-local-procedure"
        inputFingerprint = try c.decodeIfPresent(String.self, forKey: .inputFingerprint) ?? ""
        transcriptStatus = try c.decodeIfPresent(String.self, forKey: .transcriptStatus) ?? "unknown"
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial) ?? true
        chapters = try c.decodeIfPresent([LocalProcedureChapter].self, forKey: .chapters) ?? []
        steps = try c.decodeIfPresent([LocalProcedureStep].self, forKey: .steps) ?? []
        anchors = try c.decodeIfPresent([LocalProcedureAnchor].self, forKey: .anchors) ?? []
        evidenceTimes = try c.decodeIfPresent([LocalProcedureEvidenceTime].self, forKey: .evidenceTimes) ?? []
        exclusions = try c.decodeIfPresent([LocalProcedureExclusion].self, forKey: .exclusions) ?? []
        limits = try c.decodeIfPresent(LocalProcedureLimits.self, forKey: .limits)
            ?? LocalProcedureLimits(maxEntries: 0, maxQuoteCharacters: 0, maxQuoteBytes: 0, maxSerializedBytes: 0)
        candidateCount = try c.decodeIfPresent(Int.self, forKey: .candidateCount) ?? 0
        selectedWindowCount = try c.decodeIfPresent(Int.self, forKey: .selectedWindowCount) ?? 0
        omittedEntryCount = try c.decodeIfPresent(Int.self, forKey: .omittedEntryCount) ?? 0
        serializedByteCount = try c.decodeIfPresent(Int.self, forKey: .serializedByteCount) ?? 0
        sizeLimitExceeded = try c.decodeIfPresent(Bool.self, forKey: .sizeLimitExceeded) ?? true
    }
}

struct LocalProcedureChapter: Codable, Sendable, Hashable {
    var id: String
    var start: TimeInterval
    var end: TimeInterval
    var label: String
}

struct LocalProcedureStep: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var chapterId: String
    var order: Int
    var kind: String
    var excerpt: String
    var start: TimeInterval
    var end: TimeInterval
    var speaker: String?
    var source: String
    var shotIds: [String]
    var pinIds: [String]
    var sliceIds: [String]
    var evidencePaths: [String]
    var reviewState: String
    var missingEvidenceReasons: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case chapterId = "chapter_id"
        case order, kind, excerpt, start, end, speaker, source
        case shotIds = "shot_ids"
        case pinIds = "pin_ids"
        case sliceIds = "slice_ids"
        case evidencePaths = "evidence_paths"
        case reviewState = "review_state"
        case missingEvidenceReasons = "missing_evidence_reasons"
    }
}

struct LocalProcedureAnchor: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var kind: String
    var time: TimeInterval
    var representedStepIds: [String]
    var representedSliceIds: [String]
    var evidencePaths: [String]
    var missingEvidenceReasons: [String]
    var outcome: String

    enum CodingKeys: String, CodingKey {
        case id, kind, time
        case representedStepIds = "represented_step_ids"
        case representedSliceIds = "represented_slice_ids"
        case evidencePaths = "evidence_paths"
        case missingEvidenceReasons = "missing_evidence_reasons"
        case outcome
    }

    init(id: String, kind: String, time: TimeInterval, representedStepIds: [String], representedSliceIds: [String], evidencePaths: [String] = [], missingEvidenceReasons: [String] = [], outcome: String) {
        self.id = id
        self.kind = kind
        self.time = time
        self.representedStepIds = representedStepIds
        self.representedSliceIds = representedSliceIds
        self.evidencePaths = evidencePaths
        self.missingEvidenceReasons = missingEvidenceReasons
        self.outcome = outcome
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        time = try c.decode(TimeInterval.self, forKey: .time)
        representedStepIds = try c.decodeIfPresent([String].self, forKey: .representedStepIds) ?? []
        representedSliceIds = try c.decodeIfPresent([String].self, forKey: .representedSliceIds) ?? []
        evidencePaths = try c.decodeIfPresent([String].self, forKey: .evidencePaths) ?? []
        missingEvidenceReasons = try c.decodeIfPresent([String].self, forKey: .missingEvidenceReasons) ?? []
        outcome = try c.decodeIfPresent(String.self, forKey: .outcome) ?? "unknown"
    }
}

/// Deterministic, bounded local extraction. It never paraphrases speech or
/// claims that chronology proves a dependency.
enum LocalProcedureBuilder {
    static let version = "local-procedure-3"
    static let maxEntries = 128
    static let maxQuoteCharacters = 320
    static let maxQuoteBytes = 64 * 1024
    static let maxSerializedBytes = 512 * 1024
    private static let maxExclusionRows = 128

    static func fingerprint(
        transcript: FullTranscript,
        shots: [ShotRecord],
        pins: [TimeInterval],
        duration: TimeInterval,
        context: ProductContext,
        slices: [SliceRecord] = [],
        mediaIdentities: [String: String] = [:]
    ) -> String {
        let canonicalTranscript = canonicalized(transcript)
        let canonicalShots = shots.sorted {
            if $0.tMedia != $1.tMedia { return $0.tMedia < $1.tMedia }
            return $0.id < $1.id
        }
        let pinValues = pins.filter(\.isFinite).sorted()
        let canonicalSlices = slices
            .filter { $0.startMedia.isFinite && $0.endMedia.isFinite && $0.endMedia > $0.startMedia }
            .sorted {
                if $0.startMedia != $1.startMedia { return $0.startMedia < $1.startMedia }
                return $0.sliceId < $1.sliceId
            }
            .map { slice in
                [
                    slice.sliceId,
                    timeToken(slice.startMedia),
                    timeToken(slice.endMedia),
                    slice.trigger.rawValue,
                    slice.associatedShotId ?? "",
                    slice.anchorIds.sorted().joined(separator: ",")
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        let encoder = JSONEncoder.sorted
        let transcriptBytes = (try? encoder.encode(canonicalTranscript)) ?? Data()
        let shotBytes = (try? encoder.encode(canonicalShots)) ?? Data()
        let contextBytes = (try? encoder.encode(context)) ?? Data()
        let identityBytes = (try? encoder.encode(mediaIdentities)) ?? Data()
        let pinText = pinValues.map(timeToken).joined(separator: ",")
        let components = [
            version,
            transcriptBytes.base64EncodedString(),
            shotBytes.base64EncodedString(),
            pinText,
            timeToken(duration),
            contextBytes.base64EncodedString(),
            canonicalSlices,
            identityBytes.base64EncodedString()
        ]
        let bytes = Data(components.joined(separator: "\u{0}").utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func pinRows(_ pins: [TimeInterval]) -> [(id: String, time: TimeInterval)] {
        var duplicateOrdinal: [String: Int] = [:]
        return pins.filter(\.isFinite).sorted().map { time in
            let token = timeToken(time)
            let occurrence = duplicateOrdinal[token, default: 0]
            duplicateOrdinal[token] = occurrence + 1
            return (id: "pin-" + stableID("\(token)|\(occurrence)"), time: time)
        }
    }

    static func build(
        transcript: FullTranscript,
        shots: [ShotRecord],
        pins: [TimeInterval],
        slices: [SliceRecord],
        duration: TimeInterval,
        context: ProductContext,
        mediaIdentities: [String: String] = [:]
    ) -> LocalProcedure {
        let duration = duration.isFinite ? max(0, duration) : 0
        let pinTimes = pins.filter { $0.isFinite && $0 >= 0 && $0 <= duration }.sorted()
        let pinRows = pinRows(pinTimes)
        let shotRows = shots
            .filter { $0.tMedia.isFinite && $0.tMedia >= 0 && $0.tMedia <= duration }
            .sorted { $0.tMedia == $1.tMedia ? $0.id < $1.id : $0.tMedia < $1.tMedia }
        let validSlices = slices.filter {
            $0.startMedia.isFinite && $0.endMedia.isFinite && $0.startMedia >= 0
                && $0.endMedia > $0.startMedia && $0.endMedia <= duration
        }
        let indexedSegments = transcript.segments.enumerated().sorted { lhs, rhs in
            segmentOrder(lhs.element, rhs.element)
        }
        let validSegments = indexedSegments.filter { _, segment in
            !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && segment.start.isFinite && segment.end.isFinite
                && segment.start >= 0 && segment.end > segment.start && segment.end <= duration
        }

        var steps: [LocalProcedureStep] = []
        var exclusions: [LocalProcedureExclusion] = []
        var omittedCount = 0
        var quoteBytes = 0
        func exclude(_ item: LocalProcedureExclusion) {
            omittedCount += 1
            if exclusions.count < maxExclusionRows { exclusions.append(item) }
        }

        for (index, segment) in indexedSegments where !validSegments.contains(where: { $0.offset == index }) {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason: String
            if text.isEmpty { reason = "empty_source_text" }
            else if !segment.start.isFinite || !segment.end.isFinite { reason = "invalid_timestamp" }
            else if segment.start < 0 || segment.end > duration { reason = "outside_media_bounds" }
            else if segment.end <= segment.start { reason = "non_positive_time_range" }
            else { reason = "invalid_source_segment" }
            exclude(LocalProcedureExclusion(
                sourceIndex: index,
                start: segment.start.isFinite ? segment.start : nil,
                end: segment.end.isFinite ? segment.end : nil,
                reason: reason
            ))
        }
        for pin in pins where !pin.isFinite || pin < 0 || pin > duration {
            exclude(LocalProcedureExclusion(sourceIndex: nil, start: nil, end: nil, reason: "pin_outside_media_bounds"))
        }

        // Preserve separately labeled human notes before transcript passages when
        // the bounded entry budget is tight; the anchor inventory always survives.
        for shot in shotRows {
            let note = shot.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty else { continue }
            let excerpt = boundedExtractive(note, characters: maxQuoteCharacters)
            let bytes = excerpt.utf8.count
            guard steps.count < maxEntries, quoteBytes + bytes <= maxQuoteBytes else {
                exclude(LocalProcedureExclusion(sourceIndex: nil, start: shot.tMedia, end: shot.tMedia, reason: "shot_note_entry_limit"))
                continue
            }
            quoteBytes += bytes
            let identity = "shot-note|\(shot.id)|\(timeToken(shot.tMedia))|\(normalizedText(note))"
            let relatedSlices = validSlices.filter { $0.startMedia <= shot.tMedia && $0.endMedia >= shot.tMedia }.map(\.sliceId)
            steps.append(LocalProcedureStep(
                id: "step-" + stableID(identity),
                chapterId: chapterID(for: shot.tMedia, duration: duration),
                order: 0,
                kind: "review_passage",
                excerpt: excerpt,
                start: shot.tMedia,
                end: shot.tMedia,
                speaker: nil,
                source: "human_shot_note",
                shotIds: [shot.id],
                pinIds: [],
                sliceIds: relatedSlices,
                evidencePaths: sourceEvidencePaths(shotIDs: [shot.id], slices: validSlices.filter { relatedSlices.contains($0.sliceId) }, shots: shotRows),
                reviewState: "manual_review_required",
                missingEvidenceReasons: ["Human note is unverified interpretation; the image has not been semantically reviewed."]
                    + evidenceGapDescriptions(validSlices.filter { relatedSlices.contains($0.sliceId) })
            ))
        }

        let cues = #"(?i)\b(then|next|first|second|third|finally|after that|click|select|open|choose|enter|type|save|press|go to|scroll|submit|return|confirm|verify|result|should|appears|shows|run|execute|configure|import|deploy|prepare|install|must|requires|apoi|după aceea|dupa aceea|următorul|urmatorul|mai întâi|mai intai|în final|in final|apasă|apasa|selectează|selecteaza|deschide|alege|introdu|scrie|salvează|salveaza|accesează|acceseaza|trimite|verifică|verifica|ar trebui|apare|afișează|afiseaza|rezultatul|rulează|ruleaza|execută|executa|configurează|configureaza|importă|importa|trebuie|necesită|necesita)\b"#
        var occurrenceByIdentity: [String: Int] = [:]
        for (sourceIndex, segment) in validSegments {
            let sourceText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let excerpt = boundedExtractive(sourceText, characters: maxQuoteCharacters)
            let identity = segmentIdentity(segment)
            let occurrence = occurrenceByIdentity[identity, default: 0]
            occurrenceByIdentity[identity] = occurrence + 1
            let stableSourceID = "\(identity)|\(occurrence)"
            let bytes = excerpt.utf8.count
            guard steps.count < maxEntries, quoteBytes + bytes <= maxQuoteBytes else {
                exclude(LocalProcedureExclusion(sourceIndex: sourceIndex, start: segment.start, end: segment.end, reason: steps.count >= maxEntries ? "entry_limit" : "quote_byte_limit"))
                continue
            }
            quoteBytes += bytes
            let relatedShots = shotRows.filter {
                abs($0.tMedia - segment.start) <= 12 || ($0.tMedia >= segment.start && $0.tMedia <= segment.end)
            }.map(\.id)
            let relatedPins = pinRows.filter { $0.time >= segment.start - 12 && $0.time <= segment.end + 12 }.map(\.id)
            let relatedSlices = validSlices.filter { $0.startMedia <= segment.end && $0.endMedia >= segment.start }.map(\.sliceId)
            let commandSyntax = #"(?<!\w)(--[A-Za-z][A-Za-z0-9_-]*|[A-Za-z_][A-Za-z0-9_]*=)"#
            let action = sourceText.range(of: cues, options: .regularExpression) != nil
                || sourceText.range(of: commandSyntax, options: .regularExpression) != nil
            steps.append(LocalProcedureStep(
                id: "step-" + stableID("transcript|\(stableSourceID)"),
                chapterId: chapterID(for: segment.start, duration: duration),
                order: 0,
                kind: action ? "action_excerpt" : "review_passage",
                excerpt: excerpt,
                start: segment.start,
                end: segment.end,
                speaker: boundedMetadata(SpeakerTimeline.displaySpeaker(segment, in: transcript), characters: 128),
                source: boundedMetadata(segment.source ?? "transcript", characters: 64) ?? "transcript",
                shotIds: relatedShots,
                pinIds: relatedPins,
                sliceIds: relatedSlices,
                evidencePaths: sourceEvidencePaths(shotIDs: relatedShots, slices: validSlices.filter { relatedSlices.contains($0.sliceId) }, shots: shotRows),
                reviewState: "manual_review_required",
                missingEvidenceReasons: (relatedShots.isEmpty ? ["No human Shot is associated with this passage; visual support is unreviewed."] : [])
                    + evidenceGapDescriptions(validSlices.filter { relatedSlices.contains($0.sliceId) })
            ))
        }

        if !(transcript.untimedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            exclude(LocalProcedureExclusion(sourceIndex: nil, start: nil, end: nil, reason: "untimed_text_has_no_t_media_citation"))
        }

        steps.sort {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.id < $1.id
        }
        for index in steps.indices { steps[index].order = index + 1 }
        let chapters = makeChapters(duration: duration)
        var anchors: [LocalProcedureAnchor] = []
        for shot in shotRows {
            let related = steps.filter { $0.shotIds.contains(shot.id) }
            let matchingSlices = validSlices.filter { $0.startMedia <= shot.tMedia && $0.endMedia >= shot.tMedia }
            let evidence = sourceEvidencePaths(shotIDs: [shot.id], slices: matchingSlices, shots: shotRows)
            anchors.append(LocalProcedureAnchor(
                id: shot.id, kind: "shot", time: shot.tMedia,
                representedStepIds: related.map(\.id),
                representedSliceIds: matchingSlices.map(\.sliceId),
                evidencePaths: evidence,
                missingEvidenceReasons: (evidence.isEmpty ? ["No media path is associated with this Shot anchor."] : [])
                    + evidenceGapDescriptions(matchingSlices),
                outcome: matchingSlices.isEmpty ? (related.isEmpty ? "anchor_retained_without_step_or_window" : "anchor_retained_without_window") : (evidence.isEmpty ? "window_selected_without_media_path" : "selected_window")
            ))
        }
        for pin in pinRows {
            let related = steps.filter { $0.pinIds.contains(pin.id) }
            let matchingSlices = validSlices.filter { $0.startMedia <= pin.time && $0.endMedia >= pin.time }
            let evidence = sourceEvidencePaths(shotIDs: [], slices: matchingSlices, shots: shotRows)
            anchors.append(LocalProcedureAnchor(
                id: pin.id, kind: "pin", time: pin.time,
                representedStepIds: related.map(\.id),
                representedSliceIds: matchingSlices.map(\.sliceId),
                evidencePaths: evidence,
                missingEvidenceReasons: (evidence.isEmpty ? ["No selected media path is associated with this Pin anchor."] : [])
                    + evidenceGapDescriptions(matchingSlices),
                outcome: matchingSlices.isEmpty ? (related.isEmpty ? "anchor_retained_without_step_or_window" : "anchor_retained_without_window") : (evidence.isEmpty ? "window_selected_without_media_path" : "selected_window")
            ))
        }
        anchors.sort { $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time }

        let transcriptStatus: String
        if !validSegments.isEmpty { transcriptStatus = "timed_transcript" }
        else if !(transcript.untimedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcriptStatus = "untimed_text_review_only" }
        else if transcript.hasUsableText { transcriptStatus = "untimed_text_review_only" }
        else if transcript.transcriptionAnalysis?.contains(where: { $0.status == "no_speech" }) == true { transcriptStatus = "no_speech" }
        else { transcriptStatus = "no_usable_transcript" }
        let uncoveredAnchors = anchors.contains { $0.outcome != "selected_window" || $0.evidencePaths.isEmpty }
        let actionWithoutWindow = steps.contains { $0.kind == "action_excerpt" && $0.sliceIds.isEmpty }
        let limited = omittedCount > 0 || !transcript.hasTimedSegments || uncoveredAnchors || actionWithoutWindow
        var timedEvidence = validSlices.flatMap(\.stillEvidence)
            .filter { item in
                item.requestedMedia.isFinite && item.actualMedia.isFinite
                    && item.actualMedia >= 0 && item.actualMedia <= duration
                    && !item.path.hasPrefix("/")
                    && ExportRel.normalizedComponents(item.path)?.first == "archive"
            }
            .sorted { lhs, rhs in
                if lhs.actualMedia == rhs.actualMedia { return lhs.path < rhs.path }
                return lhs.actualMedia < rhs.actualMedia
            }
        var timedEvidenceKeys = Set<String>()
        timedEvidence = timedEvidence.filter {
            timedEvidenceKeys.insert("\($0.path)|\(timeToken($0.actualMedia))").inserted
        }
        var procedure = LocalProcedure(
            schemaVersion: 1,
            algorithmVersion: version,
            inputFingerprint: fingerprint(
                transcript: transcript, shots: shotRows, pins: pinTimes, duration: duration,
                context: context, slices: validSlices, mediaIdentities: mediaIdentities
            ),
            transcriptStatus: transcriptStatus,
            partial: limited,
            chapters: chapters,
            steps: steps,
            anchors: anchors,
            evidenceTimes: timedEvidence.map {
                LocalProcedureEvidenceTime(path: $0.path, requestedMedia: $0.requestedMedia, actualMedia: $0.actualMedia)
            },
            exclusions: exclusions,
            limits: LocalProcedureLimits(
                maxEntries: maxEntries, maxQuoteCharacters: maxQuoteCharacters,
                maxQuoteBytes: maxQuoteBytes, maxSerializedBytes: maxSerializedBytes
            ),
            candidateCount: validSegments.count,
            selectedWindowCount: Set(validSlices.map(\.sliceId)).count,
            omittedEntryCount: omittedCount,
            serializedByteCount: 0,
            sizeLimitExceeded: false
        )

        var serializedBytes = (try? JSONEncoder.sorted.encode(procedure).count) ?? maxSerializedBytes + 1
        while serializedBytes > maxSerializedBytes, !procedure.steps.isEmpty {
            let index = procedure.steps.lastIndex(where: { $0.kind == "review_passage" }) ?? procedure.steps.indices.last!
            let removed = procedure.steps.remove(at: index)
            procedure.omittedEntryCount += 1
            procedure.partial = true
            if procedure.exclusions.count < maxExclusionRows {
                procedure.exclusions.append(LocalProcedureExclusion(sourceIndex: nil, start: removed.start, end: removed.end, reason: "serialized_size_limit"))
            }
            for stepIndex in procedure.steps.indices { procedure.steps[stepIndex].order = stepIndex + 1 }
            for anchorIndex in procedure.anchors.indices {
                procedure.anchors[anchorIndex].representedStepIds.removeAll { $0 == removed.id }
                if procedure.anchors[anchorIndex].representedStepIds.isEmpty && procedure.anchors[anchorIndex].representedSliceIds.isEmpty {
                    procedure.anchors[anchorIndex].outcome = "anchor_retained_without_step_or_window"
                }
            }
            serializedBytes = (try? JSONEncoder.sorted.encode(procedure).count) ?? maxSerializedBytes + 1
        }
        procedure.serializedByteCount = serializedBytes
        procedure.sizeLimitExceeded = serializedBytes > maxSerializedBytes
        procedure.serializedByteCount = (try? JSONEncoder.sorted.encode(procedure).count) ?? maxSerializedBytes + 1
        if procedure.serializedByteCount > maxSerializedBytes { procedure.sizeLimitExceeded = true }
        return procedure
    }

    private static func sourceEvidencePaths(shotIDs: [String], slices: [SliceRecord], shots: [ShotRecord]) -> [String] {
        let shotPaths = shots.filter { shotIDs.contains($0.id) }.flatMap(\.stillCandidates)
        let slicePaths = slices.flatMap { slice in
            [slice.clipPath].compactMap { $0 } + slice.stills
        }
        var seen = Set<String>()
        return (shotPaths + slicePaths).compactMap { path in
            guard !path.hasPrefix("/"), let parts = ExportRel.normalizedComponents(path),
                  parts.first == "archive", seen.insert(path).inserted else { return nil }
            return path
        }
    }

    private static func evidenceGapDescriptions(_ slices: [SliceRecord]) -> [String] {
        let descriptions: [String: String] = [
            "clip_encode_failed": "Clip encoding failed for a selected window.",
            "clip_unavailable": "The selected clip is unavailable.",
            "still_extraction_failed": "Generated still extraction failed for a selected window.",
            "generated_still_not_exported": "A generated still was not included in this export.",
            "generated_still_omitted_by_pack_budget": "A generated still was omitted by the pack size budget."
        ]
        return Set(slices.flatMap(\.evidenceGaps)).sorted().map {
            descriptions[$0] ?? "Additional media evidence is unavailable."
        }
    }

    private static func canonicalized(_ transcript: FullTranscript) -> FullTranscript {
        var copy = transcript
        copy.segments = transcript.segments.map { segment in
            var item = segment
            item.words.sort {
                if $0.start != $1.start { return $0.start < $1.start }
                if $0.end != $1.end { return $0.end < $1.end }
                return $0.text < $1.text
            }
            return item
        }.sorted(by: segmentOrder)
        return copy
    }

    private static func segmentOrder(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        let left = segmentIdentity(lhs)
        let right = segmentIdentity(rhs)
        if lhs.start.isFinite && rhs.start.isFinite && lhs.start != rhs.start { return lhs.start < rhs.start }
        if lhs.end.isFinite && rhs.end.isFinite && lhs.end != rhs.end { return lhs.end < rhs.end }
        return left < right
    }

    private static func segmentIdentity(_ segment: TranscriptSegment) -> String {
        [
            segment.source ?? "transcript",
            timeToken(segment.start),
            timeToken(segment.end),
            normalizedText(segment.text),
            segment.speaker ?? "",
            (segment.speakerCandidates ?? []).sorted().joined(separator: ","),
            segment.words.map { "\(timeToken($0.start))|\(timeToken($0.end))|\(normalizedText($0.text))" }.joined(separator: ";")
        ].joined(separator: "|")
    }

    private static func normalizedText(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func boundedExtractive(_ value: String, characters: Int) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > characters else { return trimmed }
        let prefix = String(trimmed.prefix(characters))
        if let range = prefix.range(of: #"\s+\S*$"#, options: .regularExpression) {
            let beforeLastWord = String(prefix[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !beforeLastWord.isEmpty { return beforeLastWord }
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func boundedMetadata(_ value: String?, characters: Int) -> String? {
        guard let value else { return nil }
        return boundedExtractive(value, characters: characters)
    }

    private static func makeChapters(duration: TimeInterval) -> [LocalProcedureChapter] {
        guard duration.isFinite, duration > 0 else { return [] }
        let count = min(12, max(1, Int(ceil(duration / 600))))
        return (0..<count).map { index in
            let start = duration * Double(index) / Double(count)
            let end = duration * Double(index + 1) / Double(count)
            return LocalProcedureChapter(
                id: "chapter-" + stableID("\(timeToken(start))|\(timeToken(end))"),
                start: start, end: end,
                label: "Recording section \(index + 1) (chronological navigation)"
            )
        }
    }

    private static func chapterID(for time: TimeInterval, duration: TimeInterval) -> String {
        makeChapters(duration: duration)
            .first(where: { time >= $0.start && (time < $0.end || time == duration) })?.id ?? ""
    }

    private static func timeToken(_ value: TimeInterval) -> String {
        guard value.isFinite else { return String(value) }
        return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func stableID(_ value: String) -> String {
        SHA256.hash(data: Data(value.precomposedStringWithCanonicalMapping.utf8))
            .prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}

extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

struct UploadConsent: Codable, Sendable, Hashable {
    var approved: Bool
    var approvedAt: Date?
    var provider: String
    var endpoint: String
    var model: String
    var includesClipAudio: Bool
    var includesClipVideo: Bool
    var includesStills: Bool
    var destinations: [UploadDestination] = []
    /// Approved, canonical payloads by slice. No text or image content is persisted here.
    var reviewedInputs: [String: String]?

    init(approved: Bool, approvedAt: Date?, provider: String, endpoint: String, model: String, includesClipAudio: Bool, includesClipVideo: Bool, includesStills: Bool, destinations: [UploadDestination] = []) {
        self.approved = approved; self.approvedAt = approvedAt; self.provider = provider; self.endpoint = endpoint
        self.model = model; self.includesClipAudio = includesClipAudio; self.includesClipVideo = includesClipVideo
        self.includesStills = includesStills; self.destinations = destinations
    }

    enum CodingKeys: String, CodingKey {
        case approved
        case approvedAt = "approved_at"
        case provider
        case endpoint
        case model
        case includesClipAudio = "includes_clip_audio"
        case includesClipVideo = "includes_clip_video"
        case includesStills = "includes_stills"
        case destinations
        case reviewedInputs = "reviewed_inputs"
    }

    static let denied = UploadConsent(
        approved: false,
        approvedAt: nil,
        provider: "",
        endpoint: "",
        model: "",
        includesClipAudio: false,
        includesClipVideo: false,
        includesStills: false
    )

    /// D15: Retry does not re-prompt unless this session never asked, the
    /// destination changed, or the payload kind (clip bytes vs stills-only) changed.
    /// `acceptsVideo` is the **actual** clip-upload capability (`willUploadClip`),
    /// not the settings flag alone.
    func needsReprompt(provider: String, endpoint: String, model: String, acceptsVideo: Bool) -> Bool {
        let neverAsked = self.provider.isEmpty && self.endpoint.isEmpty && self.model.isEmpty
        if neverAsked {
            return true
        }
        if self.provider != provider || self.endpoint != endpoint || self.model != model {
            return true
        }
        if includesClipAudio != acceptsVideo || includesClipVideo != acceptsVideo {
            return true
        }
        return false
    }
}

/// A non-secret snapshot of every destination shown in the consent sheet.
struct UploadDestination: Codable, Sendable, Hashable, Identifiable {
    var serviceId: String
    var serviceName: String
    var provider: String
    var endpoint: String
    var model: String
    var includesClipVideo: Bool
    var id: String { serviceId }

    enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case serviceName = "service_name"
        case provider, endpoint, model
        case includesClipVideo = "includes_clip_video"
    }
}

extension UploadConsent {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        approved = try container.decode(Bool.self, forKey: .approved)
        approvedAt = try container.decodeIfPresent(Date.self, forKey: .approvedAt)
        provider = try container.decode(String.self, forKey: .provider)
        endpoint = try container.decode(String.self, forKey: .endpoint)
        model = try container.decode(String.self, forKey: .model)
        includesClipAudio = try container.decode(Bool.self, forKey: .includesClipAudio)
        includesClipVideo = try container.decodeIfPresent(Bool.self, forKey: .includesClipVideo)
            ?? includesClipAudio
        includesStills = try container.decode(Bool.self, forKey: .includesStills)
        destinations = try container.decodeIfPresent([UploadDestination].self, forKey: .destinations) ?? []
        reviewedInputs = try container.decodeIfPresent([String: String].self, forKey: .reviewedInputs)
    }

    func needsReprompt(destinations proposed: [UploadDestination]) -> Bool {
        let sort: ([UploadDestination]) -> [UploadDestination] = { $0.sorted { $0.serviceId < $1.serviceId } }
        let legacy: [UploadDestination] = provider.isEmpty ? [] : [
            UploadDestination(serviceId: "legacy", serviceName: "Legacy service", provider: provider, endpoint: endpoint, model: model, includesClipVideo: includesClipVideo)
        ]
        return sort(destinations.isEmpty ? legacy : destinations) != sort(proposed)
    }
}

struct OmittedAsset: Codable, Sendable, Hashable {
    var path: String
    var reason: String
}

enum ScrumTracePath {
    static let archive = "archive"
    static let export = "export"
    static let shots = "archive/shots"
    static let exportShots = "export/shots"
    static let media = "export/media"
    static let mediaWork = "archive/media-work"
    static let manifest = "session.manifest.json"
    static let exportManifest = "export/session.manifest.json"
    static let agentContext = "export/AGENT_CONTEXT.md"
    static let sessionBrief = "export/SESSION_BRIEF.html"
    static let agentPrompt = "export/AGENT_PROMPT.txt"
    static let packZip = "export/session-pack.zip"
    static let omitted = "export/OMITTED.md"
    static let sessionMovie = "archive/session.mp4"
    static let audioWav = "archive/audio.wav"
    static let captureLayout = "archive/capture-layout.json"
    static let pipelineTiming = "archive/pipeline-timing.json"
    static let fullTranscript = "archive/full_transcript.json"
    static let events = "archive/events.jsonl"
}

enum PipelineStatusOrder {
    static let processingFlow: [PipelineStatus] = [
        .transcribing, .slicing, .evaluating, .synthesizing, .completed
    ]

    static func label(_ status: PipelineStatus) -> String {
        switch status {
        case .idle: return "Idle"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .transcribing: return "Transcribing"
        case .slicing: return "Slicing"
        case .evaluating: return "Evaluating"
        case .synthesizing: return "Synthesizing"
        case .completed: return "Completed"
        case .offlineFailed: return "Offline — needs review"
        }
    }
}
