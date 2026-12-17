import CryptoKit
import Foundation

/// Local evidence refresh, document rendering and the measured archive budget.
/// Each packaging operation owns its timer. Speaker-only rebuilds have no pipeline timer.
struct SessionExport {
    let vault: SessionVault
    private let exporter = ClipExporter()
    private let briefRenderer = SessionBriefRenderer()
    private let agentRenderer = AgentContextRenderer()
    private let zipper = SessionPackZipper()
    /// When `process` entered packaging; `pipeline-timing.json` records the stage's seconds from it.
    var packagingStartedAt: Date?

    private func recordPackagingSeconds(into timing: inout PipelineTiming) {
        guard let packagingStartedAt else { return }
        timing.stageSeconds[ProcessingStage.packaging.rawValue] = Date().timeIntervalSince(packagingStartedAt)
    }

    /// Rebuilding the pack after a speaker edit cannot certify any pending stage,
    /// either in the exported manifest or in the vault used for launch recovery and retention.
    func finishExport(sessionId: String, sessionURL: URL, manifest: inout SessionManifest,
                              transcript: FullTranscript, pins: [TimeInterval], timing: inout PipelineTiming,
                              completesAnalysis: Bool,
                              onStatus: @escaping @MainActor (PipelineStatus, String) -> Void) async throws -> SessionManifest {
        try refreshLocalProcedure(sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest, transcript: transcript, pins: pins)
        let excerpts = excerptMap(manifest: manifest)
        let projector = ExportProjector()
        var projection = try projector.project(
            sessionURL: sessionURL,
            manifest: manifest,
            includeFullTranscript: manifest.includeFullTranscriptInZip
        )
        if completesAnalysis {
            projection.manifest.finish(
                offlineFailed: manifest.slices.contains(where: { $0.analysisStatus == .offlineFailed })
            )
        }
        projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
            tasks: projection.manifest.tasks,
            sessionURL: sessionURL,
            transcript: transcript,
            slices: projection.manifest.slices,
            shots: projection.manifest.shots,
            omitted: projection.manifest.omitted
        )
        manifest.omitted = projection.omitted
        // Docs first: a zip failure must not skip SESSION_BRIEF.html / AGENT_CONTEXT.md.
        try writeExportDocuments(
            sessionURL: sessionURL,
            projected: projection.manifest,
            excerpts: excerpts,
            projector: projector
        )
        try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: projection.omitted)
        do {
            let trial = try zipper.writeZip(
                sessionURL: sessionURL,
                includeFullTranscript: projection.manifest.includeFullTranscriptInZip
            )
            if trial > MediaBudget.maxZipBytes {
                await onStatus(.synthesizing, "Re-encoding clips to fit the 35 MB pack")
                await exporter.tightenExportClips(sessionURL: sessionURL)
            }
        } catch {
            try throwIfExportEscapes(sessionURL: sessionURL, error)
            // Trial weigh failed; zip() below still measures and omits.
        }
        var zipResult = SessionPackZipper.Result(
            zipURL: sessionURL.appendingPathComponent(ScrumTracePath.packZip),
            byteCount: 0,
            omitted: projection.omitted,
            folderByteCount: PackBudget.exportFolderBytes(sessionURL: sessionURL)
        )
        do {
            zipResult = try zipper.zip(sessionURL: sessionURL, manifest: projection.manifest)
        } catch {
            try throwIfExportEscapes(sessionURL: sessionURL, error)
            zipResult.omitted.append(
                OmittedAsset(path: "session-pack.zip", reason: "zip failed: \(error.localizedDescription)")
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            zipResult.byteCount = zipper.discardPackIfOverBudget(sessionURL: sessionURL)
        }
        var zipBytes = zipResult.byteCount
        var folderBytes = zipResult.folderByteCount
        for pass in 0..<3 {
            projection.manifest = PackBudget.stripOmitted(zipResult.omitted, from: projection.manifest)
            projection.manifest.omitted = zipResult.omitted
            projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
                tasks: projection.manifest.tasks,
                sessionURL: sessionURL,
                transcript: transcript,
                slices: projection.manifest.slices,
                shots: projection.manifest.shots,
                omitted: projection.manifest.omitted
            )
            // C5: demoted tasks must hit AGENT_CONTEXT / BRIEF / the projection
            // even if rebuilding the pack file fails. Do not swallow this write
            // with the pack rebuild.
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            do {
                zipBytes = try zipper.writeZip(
                    sessionURL: sessionURL,
                    includeFullTranscript: projection.manifest.includeFullTranscriptInZip
                )
            } catch {
                try throwIfExportEscapes(sessionURL: sessionURL, error)
                zipBytes = zipResult.byteCount
                folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
                break
            }
            folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
            if zipBytes <= MediaBudget.maxZipBytes && folderBytes <= MediaBudget.maxZipBytes {
                break
            }
            if pass == 2 { break }
            do {
                zipResult = try zipper.zip(sessionURL: sessionURL, manifest: projection.manifest)
            } catch {
                try throwIfExportEscapes(sessionURL: sessionURL, error)
                zipResult.omitted.append(
                    OmittedAsset(path: "session-pack.zip", reason: "zip failed: \(error.localizedDescription)")
                )
                zipResult.folderByteCount = PackBudget.exportFolderBytes(sessionURL: sessionURL)
                projection.manifest = PackBudget.stripOmitted(zipResult.omitted, from: projection.manifest)
                projection.manifest.omitted = zipResult.omitted
                projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
                    tasks: projection.manifest.tasks,
                    sessionURL: sessionURL,
                    transcript: transcript,
                    slices: projection.manifest.slices,
                    shots: projection.manifest.shots,
                    omitted: projection.manifest.omitted
                )
                try writeExportDocuments(
                    sessionURL: sessionURL,
                    projected: projection.manifest,
                    excerpts: excerpts,
                    projector: projector
                )
                try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
                break
            }
        }
        if Set(projection.manifest.omitted) != Set(zipResult.omitted) {
            projection.manifest = PackBudget.stripOmitted(zipResult.omitted, from: projection.manifest)
            projection.manifest.omitted = zipResult.omitted
            projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
                tasks: projection.manifest.tasks,
                sessionURL: sessionURL,
                transcript: transcript,
                slices: projection.manifest.slices,
                shots: projection.manifest.shots,
                omitted: projection.manifest.omitted
            )
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            do {
                zipBytes = try zipper.writeZip(
                    sessionURL: sessionURL,
                    includeFullTranscript: projection.manifest.includeFullTranscriptInZip
                )
            } catch {
                try throwIfExportEscapes(sessionURL: sessionURL, error)
                zipBytes = 0
            }
        }
        zipBytes = zipper.discardPackIfOverBudget(sessionURL: sessionURL)
        folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        // writeZip can recreate an over-budget pack after zip() already
        // omitted. Discard removes that file; OMITTED.md / AGENT_CONTEXT
        // must not still imply the zip is in the folder (Gate 6).
        if zipBytes == 0 || zipBytes > MediaBudget.maxZipBytes {
            if !zipResult.omitted.contains(where: {
                ExportRel.toExportRoot($0.path) == "session-pack.zip"
            }) {
                zipResult.omitted.append(
                    OmittedAsset(
                        path: "session-pack.zip",
                        reason: zipBytes == 0
                            ? "Pack exceeded 35 MB after rebuild; zip was removed. Folder handoff kept."
                            : "Pack still \(zipBytes) bytes after dropping all droppable export media; protected docs remain."
                    )
                )
            }
            projection.manifest.omitted = zipResult.omitted
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
        }
        folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        if folderBytes > MediaBudget.maxZipBytes,
           !zipResult.omitted.contains(where: { ExportRel.toExportRoot($0.path) == "export-folder" }) {
            zipResult.omitted.append(
                OmittedAsset(
                    path: "export-folder",
                    reason: "Export folder still exceeds 35 MB after the final document rewrite."
                )
            )
            zipResult.omitted = Array(Set(zipResult.omitted)).sorted { $0.path < $1.path }
            projection.manifest.omitted = zipResult.omitted
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        }
        timing.zipBytes = zipBytes
        timing.exportFolderBytes = folderBytes
        timing.omittedCount = zipResult.omitted.count
        recordPackagingSeconds(into: &timing)
        AgentLog.event("zip_ok", [
            "session": sessionId,
            "bytes": String(zipBytes),
            "omitted": String(zipResult.omitted.count)
        ])
        try timing.write(sessionURL: sessionURL)
        manifest.omitted = zipResult.omitted
        // C5: canonical SoT must not keep `confirmed` after export evidence was dropped.
        // D10: keep archive evidence paths; copy status only from the projection.
        manifest.tasks = EvidenceValidator.mergeCanonicalStatuses(
            canonical: manifest.tasks,
            projected: projection.manifest.tasks
        )
        if completesAnalysis {
            manifest.finish(
                offlineFailed: manifest.slices.contains(where: { $0.analysisStatus == .offlineFailed })
            )
        }
        try vault.write(manifest: &manifest)
        let exportReady = zipBytes > 0
            && zipBytes <= MediaBudget.maxZipBytes
            && folderBytes <= MediaBudget.maxZipBytes
            && projection.manifest.localProcedure?.sizeLimitExceeded != true
        await onStatus(
            manifest.pipelineStatus,
            exportReady ? "Session pack ready" : "Local export has size or evidence gaps"
        )
        return manifest
    }

    /// C2: a leftover export/ symlink is not a "zip failed, keep going" event.
    private func throwIfExportEscapes(sessionURL: URL, _ error: Error) throws {
        let exportDir = sessionURL.appendingPathComponent(ScrumTracePath.export)
        PackBudget.removeEscapingExportLinks(exportDir: exportDir)
        if PackBudget.exportStillContainsSymlink(exportDir: exportDir) {
            throw error
        }
    }

    func localShotMediaIdentities(shots: [ShotRecord], sessionURL: URL) -> [String: String] {
        var identities: [String: String] = [:]
        for shot in shots.sorted(by: { $0.id < $1.id }) {
            for path in shot.stillCandidates.sorted() {
                guard let bytes = ExportRel.readContainedData(relative: path, sessionURL: sessionURL) else { continue }
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                identities["\(shot.id)|\(path)"] = digest
            }
        }
        return identities
    }

    func invalidateStaleProviderResults(manifest: inout SessionManifest) {
        manifest.tasks.removeAll()
        for index in manifest.slices.indices {
            manifest.slices[index].analysisStatus = .skipped
            manifest.slices[index].mediaSent = []
            manifest.slices[index].serviceEvaluations = manifest.slices[index].serviceEvaluations.map { evaluation in
                var stale = evaluation
                stale.status = .skipped
                stale.inputFingerprint = nil
                stale.diagnostic = "source_fingerprint_changed"
                return stale
            }
        }
        manifest.invalidate(from: .evaluating)
    }

    /// Build from the latest disk snapshot, then verify every source again
    /// immediately before committing the derived outline.
    func refreshLocalProcedure(
        sessionId: String,
        sessionURL: URL,
        manifest: inout SessionManifest,
        transcript: FullTranscript,
        pins: [TimeInterval]
    ) throws {
        let latestTranscript = SpeakerTimeline.load(sessionURL: sessionURL) ?? transcript
        var latestManifest = try vault.loadManifest(id: sessionId)
        refreshShotsFromDisk(sessionId: sessionId, manifest: &latestManifest)
        let eventPins = vault.loadPinTimes(sessionId: sessionId)
        let currentPins = eventPins.isEmpty ? pins : eventPins
        let identities = localShotMediaIdentities(shots: latestManifest.shots, sessionURL: sessionURL)
        let expected = LocalProcedureBuilder.fingerprint(
            transcript: latestTranscript, shots: latestManifest.shots, pins: currentPins,
            duration: latestManifest.duration.mediaSeconds, context: latestManifest.productContext,
            slices: latestManifest.slices, mediaIdentities: identities
        )
        guard expected == LocalProcedureBuilder.fingerprint(
            transcript: transcript, shots: manifest.shots, pins: pins,
            duration: manifest.duration.mediaSeconds, context: manifest.productContext,
            slices: manifest.slices,
            mediaIdentities: localShotMediaIdentities(shots: manifest.shots, sessionURL: sessionURL)
        ) else {
            throw SessionRecorderError.writerFailed("Session inputs changed during local outline generation; retry export.")
        }
        if latestManifest.localProcedure?.inputFingerprint != expected {
            invalidateStaleProviderResults(manifest: &latestManifest)
            latestManifest.localProcedure = nil
            latestManifest.localProcedure = LocalProcedureBuilder.build(
                transcript: latestTranscript, shots: latestManifest.shots, pins: currentPins,
                slices: latestManifest.slices, duration: latestManifest.duration.mediaSeconds,
                context: latestManifest.productContext, mediaIdentities: identities
            )
            manifest = latestManifest
            try vault.write(manifest: &manifest)
        } else {
            manifest = latestManifest
        }
    }

    /// Folder handoff when Whisper did not finish. Does not mark synthesizing
    /// or completed, so Retry Analysis can transcribe again (D14).
    func writeIncompleteHandoff(
        sessionId: String,
        sessionURL: URL,
        manifest: inout SessionManifest,
        transcript: FullTranscript,
        pins: [TimeInterval],
        timing: inout PipelineTiming,
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void
    ) async throws {
        try refreshLocalProcedure(sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest, transcript: transcript, pins: pins)
        let excerpts = excerptMap(manifest: manifest)
        let projector = ExportProjector()
        var projection = try projector.project(
            sessionURL: sessionURL,
            manifest: manifest,
            includeFullTranscript: false
        )
        projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
            tasks: projection.manifest.tasks,
            sessionURL: sessionURL,
            transcript: transcript,
            slices: projection.manifest.slices,
            shots: projection.manifest.shots,
            omitted: projection.manifest.omitted
        )
        try writeExportDocuments(
            sessionURL: sessionURL,
            projected: projection.manifest,
            excerpts: excerpts,
            projector: projector
        )
        try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: projection.omitted)
        var zipResult = SessionPackZipper.Result(
            zipURL: sessionURL.appendingPathComponent(ScrumTracePath.packZip),
            byteCount: 0,
            omitted: projection.omitted,
            folderByteCount: PackBudget.exportFolderBytes(sessionURL: sessionURL)
        )
        do {
            zipResult = try zipper.zip(sessionURL: sessionURL, manifest: projection.manifest)
        } catch {
            try throwIfExportEscapes(sessionURL: sessionURL, error)
            zipResult.omitted.append(OmittedAsset(path: "session-pack.zip", reason: "zip failed: \(error.localizedDescription)"))
            zipResult.byteCount = zipper.discardPackIfOverBudget(sessionURL: sessionURL)
            zipResult.folderByteCount = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        }
        projection.manifest = PackBudget.stripOmitted(zipResult.omitted, from: projection.manifest)
        projection.manifest.omitted = zipResult.omitted
        projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
            tasks: projection.manifest.tasks,
            sessionURL: sessionURL,
            transcript: transcript,
            slices: projection.manifest.slices,
            shots: projection.manifest.shots,
            omitted: projection.manifest.omitted
        )
        try writeExportDocuments(
            sessionURL: sessionURL,
            projected: projection.manifest,
            excerpts: excerpts,
            projector: projector
        )
        try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
        var zipBytes = 0
        do {
            zipBytes = try zipper.writeZip(
                sessionURL: sessionURL,
                includeFullTranscript: false
            )
        } catch {
            try throwIfExportEscapes(sessionURL: sessionURL, error)
            zipResult.omitted.append(OmittedAsset(path: "session-pack.zip", reason: "zip failed: \(error.localizedDescription)"))
        }
        var folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        if zipBytes > MediaBudget.maxZipBytes || folderBytes > MediaBudget.maxZipBytes {
            zipResult = try zipper.zip(sessionURL: sessionURL, manifest: projection.manifest)
            projection.manifest = PackBudget.stripOmitted(zipResult.omitted, from: projection.manifest)
            projection.manifest.omitted = zipResult.omitted
            projection.manifest.tasks = EvidenceValidator.applyExportEvidence(
                tasks: projection.manifest.tasks,
                sessionURL: sessionURL,
                transcript: transcript,
                slices: projection.manifest.slices,
                shots: projection.manifest.shots,
                omitted: projection.manifest.omitted
            )
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            do {
                zipBytes = try zipper.writeZip(sessionURL: sessionURL, includeFullTranscript: false)
            } catch {
                try throwIfExportEscapes(sessionURL: sessionURL, error)
                zipBytes = 0
            }
            folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        }
        zipBytes = zipper.discardPackIfOverBudget(sessionURL: sessionURL)
        folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        if zipBytes == 0 || folderBytes > MediaBudget.maxZipBytes {
            if zipBytes == 0 && !zipResult.omitted.contains(where: { ExportRel.toExportRoot($0.path) == "session-pack.zip" }) {
                zipResult.omitted.append(OmittedAsset(path: "session-pack.zip", reason: "Pack could not be kept within the 35 MB limit."))
            }
            if folderBytes > MediaBudget.maxZipBytes && !zipResult.omitted.contains(where: { ExportRel.toExportRoot($0.path) == "export-folder" }) {
                zipResult.omitted.append(OmittedAsset(path: "export-folder", reason: "Export folder remains over the 35 MB limit."))
            }
            zipResult.omitted = Array(Set(zipResult.omitted)).sorted { $0.path < $1.path }
            projection.manifest.omitted = zipResult.omitted
            try writeExportDocuments(
                sessionURL: sessionURL,
                projected: projection.manifest,
                excerpts: excerpts,
                projector: projector
            )
            try zipper.writeOmittedMarkdown(sessionURL: sessionURL, omitted: zipResult.omitted)
            folderBytes = PackBudget.exportFolderBytes(sessionURL: sessionURL)
        }
        timing.zipBytes = zipBytes
        timing.exportFolderBytes = folderBytes
        timing.omittedCount = zipResult.omitted.count
        recordPackagingSeconds(into: &timing)
        try timing.write(sessionURL: sessionURL)
        manifest.omitted = zipResult.omitted
        manifest.tasks = EvidenceValidator.mergeCanonicalStatuses(
            canonical: manifest.tasks,
            projected: projection.manifest.tasks
        )
        let exportReady = zipBytes > 0
            && zipBytes <= MediaBudget.maxZipBytes
            && folderBytes <= MediaBudget.maxZipBytes
            && projection.manifest.localProcedure?.sizeLimitExceeded != true
        await onStatus(
            .transcribing,
            exportReady
                ? "Transcription is incomplete; the local export is available and Retry Analysis can continue."
                : "Transcription is incomplete; the local export has size or evidence gaps, and Retry Analysis can continue."
        )
        AgentLog.event("incomplete_handoff", [
            "session": manifest.sessionId,
            "bytes": String(zipBytes),
            "folder_bytes": String(folderBytes),
            "omitted": String(zipResult.omitted.count)
        ])
    }

    private func writeExportDocuments(
        sessionURL: URL,
        projected: SessionManifest,
        excerpts: [String: String],
        projector: ExportProjector
    ) throws {
        PackBudget.removeEscapingExportLinks(
            exportDir: sessionURL.appendingPathComponent(ScrumTracePath.export)
        )
        if PackBudget.exportStillContainsSymlink(
            exportDir: sessionURL.appendingPathComponent(ScrumTracePath.export)
        ) {
            throw SessionRecorderError.writerFailed("export/ is a symbolic link.")
        }
        let markdown = agentRenderer.render(manifest: projected, sessionURL: sessionURL)
        let prompt = agentRenderer.prompt(manifest: projected, sessionURL: sessionURL)
        try ExportRel.writeExportText(markdown, relative: ScrumTracePath.agentContext, sessionURL: sessionURL)
        try ExportRel.writeExportText(prompt, relative: ScrumTracePath.agentPrompt, sessionURL: sessionURL)
        let html = briefRenderer.render(manifest: projected, excerpts: excerpts, sessionURL: sessionURL)
        try ExportRel.writeExportText(html, relative: ScrumTracePath.sessionBrief, sessionURL: sessionURL)
        try projector.writeProjectionManifest(projected, sessionURL: sessionURL)
        if let report = SessionTransferReviewReport.render(manifest: projected, sessionURL: sessionURL) {
            try ExportRel.writeExportText(report, relative: SessionTransferReviewReport.path, sessionURL: sessionURL)
        }
    }

    /// Save during Whisper can land annotated PNGs after the initial manifest load.
    func refreshShotsFromDisk(sessionId: String, manifest: inout SessionManifest) {
        func upsert(_ shot: ShotRecord) {
            if let idx = manifest.shots.firstIndex(where: { $0.id == shot.id }) {
                let current = manifest.shots[idx]
                if shot.annotatedPath != nil || current.annotatedPath == nil {
                    manifest.shots[idx] = shot
                }
            } else {
                manifest.shots.append(shot)
            }
        }
        // Corrupt catalog must not skip sidecar JSON already on disk (D7).
        if let latest = try? vault.loadManifest(id: sessionId) {
            for shot in latest.shots {
                upsert(shot)
            }
        }
        for shot in vault.loadShotSidecars(sessionId: sessionId) {
            upsert(shot)
        }
    }

    private func excerptMap(manifest: SessionManifest) -> [String: String] {
        guard let procedure = manifest.localProcedure else { return [:] }
        var map: [String: String] = [:]
        for task in manifest.tasks {
            let passages = procedure.steps
                .filter { $0.sliceIds.contains(task.sourceSliceId) }
                .sorted { $0.order < $1.order }
                .map(\.excerpt)
            if !passages.isEmpty { map[task.taskId] = passages.joined(separator: "\n") }
        }
        return map
    }
}
