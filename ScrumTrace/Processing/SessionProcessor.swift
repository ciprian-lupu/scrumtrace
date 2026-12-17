import AVFoundation
import CoreMedia
import Foundation

/// Resumable pipeline: transcribing → slicing → evaluating → synthesizing → completed.
/// Network failures mark slices `offline_failed` and still emit Markdown/HTML.
final class SessionProcessor: @unchecked Sendable {
    private let vault: SessionVault
    private let transcriber: WhisperTranscriber
    private let slicer = MeetingSlicer()
    private let exporter = ClipExporter()
    /// Last transcript this processor wrote. `loadTranscript` prefers disk,
    /// then this, so a decode miss cannot slice as if the room was silent.
    private var writtenTranscript: FullTranscript?

    private let evaluation: SessionEvaluation

    init(
        vault: SessionVault,
        transcriber: WhisperTranscriber,
        retryPolicy: ProviderRetryPolicy = .standard,
        retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        providerFactory: @escaping @Sendable (AIProviderConfiguration) -> any AIProvider = { AIEngine.make(configuration: $0) }
    ) {
        evaluation = SessionEvaluation(vault: vault, retryPolicy: retryPolicy, retrySleep: retrySleep,
                                       providerFactory: providerFactory)
        self.vault = vault
        self.transcriber = transcriber
    }

    /// Explicit comparison for an already captured session. This intentionally
    /// does not participate in normal `process`: the caller supplies only the
    /// configurations the user checked and consented to, and every invocation
    /// appends fresh private run records.
    func compareTranscriptions(
        sessionId: String,
        configurations: [TranscriptionServiceConfiguration]
    ) async throws -> [TranscriptionRun] {
        let sessionURL = vault.sessionURL(id: sessionId)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        return try await TranscriptionComparisonRunner(transcriber: transcriber)
            .run(sessionURL: sessionURL, configurations: configurations)
    }

    /// Retry must use an already selected, timestamped primary transcript
    /// exactly as stored. Profile edits only affect explicit new comparisons
    /// or recovery when this archive artifact is absent/corrupt.
    func hasValidPrimaryTranscript(sessionId: String) -> Bool {
        let sessionURL = vault.sessionURL(id: sessionId)
        guard ExportRel.isUsableSessionRoot(sessionURL),
              let transcript = SpeakerTimeline.load(sessionURL: sessionURL) else { return false }
        return transcript.hasTimedSegments && !transcript.needsTranscriptionRetry
    }

    enum PrimarySelection { case manual, defaultSpeech }

    /// Promote a reviewed comparative result to the normal transcript. Earlier
    /// runs remain private history. Dependent slices and AI outputs are cleared
    /// so no old analysis is presented as belonging to the new text.
    func selectPrimaryTranscription(
        sessionId: String, runID: String, origin: PrimarySelection = .manual
    ) throws -> FullTranscript {
        let sessionURL = vault.sessionURL(id: sessionId)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        var manifest = try vault.loadManifest(id: sessionId)
        manifest.slices = []
        manifest.tasks = []
        manifest.invalidate(from: .slicing)
        let transcript = try TranscriptionRunStore.selectPrimary(id: runID, sessionURL: sessionURL) {
            // A failed selection marker can leave the new transcript on disk.
            // Recovery may no longer use a cached copy of the previous text.
            writtenTranscript = nil
            guard origin == .manual else { return }
            // Persist Needs attention and revoke approval before replacing text.
            // Even a partial write must wait for Retry and fresh upload consent.
            manifest.markOfflineFailed()
            if manifest.uploadConsent.approved { manifest.uploadConsent = .denied }
            try vault.write(manifest: &manifest)
        }
        writtenTranscript = transcript
        manifest.complete(.transcribing)
        if origin == .defaultSpeech {
            // The chosen cloud service just produced this run's transcript.
            manifest.begin(.transcribing)
        }
        try vault.write(manifest: &manifest)
        // Remove stale brief, clips, projection and pack before any later Retry
        // can produce evidence from the newly selected transcript.
        _ = try ExportProjector().project(
            sessionURL: sessionURL,
            manifest: manifest,
            includeFullTranscript: manifest.includeFullTranscriptInZip
        )
        return transcript
    }

    func process(
        sessionId: String,
        pinTimes: [TimeInterval],
        configuration: AIProviderConfiguration,
        serviceConfigurations: [AIServiceConfiguration]? = nil,
        whisperModel: String,
        whisperSource: WhisperModelSource = .standard,
        identifySpeakers: Bool = false,
        localOnly: Bool = false,
        reviewUpload: UploadReview.Prompt? = nil,
        onProgress: @escaping @MainActor (String, Double?) -> Void = { _, _ in },
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void,
        onEvent: @escaping @MainActor (ProcessingEvent) -> Void = { _ in }
    ) async throws -> SessionManifest {
        let sessionURL = vault.sessionURL(id: sessionId)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        var manifest = try vault.loadManifest(id: sessionId)
        let recordedPins = vault.loadPinTimes(sessionId: sessionId)
        let effectivePins = recordedPins.isEmpty ? pinTimes : recordedPins
        if writtenTranscript?.sessionId != sessionId {
            writtenTranscript = nil
        }
        if manifest.pipelineStatus == .recording || manifest.pipelineStatus == .paused {
            let movie = sessionURL.appendingPathComponent(ScrumTracePath.sessionMovie)
            if ExportRel.existingSessionFile(ScrumTracePath.sessionMovie, sessionURL: sessionURL) != nil {
                let asset = AVURLAsset(url: movie)
                if let duration = try? await asset.load(.duration) {
                    manifest.duration.mediaSeconds = max(
                        manifest.duration.mediaSeconds,
                        CMTimeGetSeconds(duration)
                    )
                }
            }
            if manifest.pauses.isEmpty {
                let rebuilt = vault.pausesRebuiltFromEvents(sessionId: sessionId)
                if !rebuilt.isEmpty {
                    manifest.pauses = rebuilt
                }
            }
            manifest.begin(.transcribing)
            try vault.write(manifest: &manifest)
        }

        var timing = PipelineTiming.load(sessionURL: sessionURL) ?? PipelineTiming()
        let speech = SessionTranscription(vault: vault, transcriber: transcriber)
        let transcript = try await speech.prepare(
            manifest: &manifest, writtenTranscript: &writtenTranscript, timing: &timing,
            whisperModel: whisperModel, whisperSource: whisperSource,
            identifySpeakers: identifySpeakers, localOnly: localOnly, onStatus: onStatus, onEvent: onEvent
        )
        var delivery = SessionExport(vault: vault)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        delivery.refreshShotsFromDisk(sessionId: sessionId, manifest: &manifest)
        let identitiesBeforeSlicing = delivery.localShotMediaIdentities(shots: manifest.shots, sessionURL: sessionURL)
        let fingerprintBeforeSlicing = LocalProcedureBuilder.fingerprint(
            transcript: transcript, shots: manifest.shots, pins: effectivePins,
            duration: manifest.duration.mediaSeconds, context: manifest.productContext,
            slices: manifest.slices, mediaIdentities: identitiesBeforeSlicing
        )
        let localInputsChanged = manifest.localProcedure?.inputFingerprint != fingerprintBeforeSlicing
        if localInputsChanged {
            delivery.invalidateStaleProviderResults(manifest: &manifest)
            manifest.localProcedure = nil
            manifest.invalidate(from: .slicing)
            manifest.slices = []
            try vault.write(manifest: &manifest)
        }
        if !manifest.hasCompleted(.slicing) {
            let hasHumanAnchors = !manifest.shots.isEmpty || !effectivePins.isEmpty
            if manifest.hasCompleted(.transcribing) || hasHumanAnchors {
                try Task.checkCancellation()
                let slicingStarted = Date()
                manifest.begin(.slicing)
                try vault.write(manifest: &manifest)
                await onEvent(.stage(.slicing))
                await onStatus(.slicing, "Cutting evidence windows to the media budget")
                let slices = slicer.slice(
                    shots: manifest.shots,
                    pins: effectivePins,
                    transcript: transcript,
                    mediaDuration: manifest.duration.mediaSeconds
                )
                await onEvent(.progress(.count(done: 0, total: slices.count, unit: "clips")))
                var exported: [SliceRecord] = []
                let clipSource = ClipExporter.PreparedSource(sessionURL: sessionURL)
                defer { clipSource.cleanup() }
                for (index, slice) in slices.enumerated() {
                    try Task.checkCancellation()
                    await onProgress("Generating clips", Double(exported.count) / Double(max(1, slices.count)))
                    if ExportRel.existingSessionFile(ScrumTracePath.sessionMovie, sessionURL: sessionURL) != nil {
                        do {
                            let clipped = try await exporter.export(
                                sessionURL: sessionURL,
                                slice: slice,
                                mediaDuration: manifest.duration.mediaSeconds,
                                preparedSource: clipSource
                            )
                            exported.append(clipped.withExistingMedia(sessionURL: sessionURL))
                        } catch is CancellationError {
                            // Finish later: never record a slice without its clip because the run was asked to stop.
                            throw CancellationError()
                        } catch {
                            // Keep the slice (shot stills, transcript window). One bad
                            // clip must not abort the session. Do not keep a stale
                            // export clip path from a prior projection (C5).
                            var failed = slice
                            failed.exportClipPath = nil
                            exported.append(failed.withExistingMedia(sessionURL: sessionURL))
                        }
                    } else {
                        exported.append(slice.withExistingMedia(sessionURL: sessionURL))
                    }
                    await onEvent(.progress(.count(done: index + 1, total: slices.count, unit: "clips")))
                    await onProgress("Generating clips", Double(exported.count) / Double(max(1, slices.count)))
                }
                manifest.slices = exported
                manifest.complete(.slicing)
                timing.stageSeconds[ProcessingStage.slicing.rawValue] = Date().timeIntervalSince(slicingStarted)
                AgentLog.event("slice_done", [
                    "session": sessionId,
                    "clips": String(exported.count),
                    "shots": String(manifest.shots.count),
                    "pins": String(effectivePins.count)
                ])
                try vault.write(manifest: &manifest)
            } else {
                await onEvent(.skipped(.slicing, reason: ProcessingSkipReason.noAnchors.rawValue))
            }
        } else {
            await onEvent(.skipped(.slicing, reason: ProcessingSkipReason.alreadyDone.rawValue))
        }

        // Build from the refreshed inventory and final selected windows. This
        // state is deliberately separate from the eight task rows and twelve
        // clips, and is regenerated whenever any source fingerprint changes.
        try delivery.refreshLocalProcedure(
            sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest,
            transcript: transcript, pins: effectivePins
        )

        try await evaluation.run(
            manifest: &manifest, transcript: transcript, timing: &timing,
            configuration: configuration, serviceConfigurations: serviceConfigurations,
            localOnly: localOnly, reviewUpload: reviewUpload,
            onProgress: onProgress, onStatus: onStatus, onEvent: onEvent
        )

        try vault.requireUsableSession(sessionURL, id: sessionId)
        // Packaging is never interrupted: the last cancellation check of the run is here.
        try Task.checkCancellation()
        delivery.packagingStartedAt = Date()
        // The exporter refreshes its inventory from disk. Publish the stage before
        // either that read or the first progress callback can observe a stale status.
        manifest.begin(manifest.hasCompleted(.transcribing) ? .synthesizing : .transcribing)
        try vault.write(manifest: &manifest)
        await onEvent(.stage(.packaging))
        if !manifest.hasCompleted(.transcribing) {
            await onStatus(
                .transcribing,
                "Transcription is incomplete — the local export is available, and Retry Analysis can continue."
            )
            try await delivery.writeIncompleteHandoff(
                sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest,
                transcript: transcript, pins: effectivePins, timing: &timing, onStatus: onStatus
            )
            try vault.write(manifest: &manifest)
            return manifest
        } else {
            await onStatus(.synthesizing, "Writing AGENT_CONTEXT.md and SESSION_BRIEF.html")
        }
        return try await delivery.finishExport(sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest,
                                      transcript: transcript, pins: effectivePins, timing: &timing,
                                      completesAnalysis: true, onStatus: onStatus)
    }

    /// Local-only edits never call a provider or rerun task synthesis. Names
    /// apply to this recording only. Reanalysis is explicitly selected in UI.
    func updateSpeakers(sessionId: String, names: [String: String]?, assignments: [Int: String] = [:], reanalyze: Bool,
                        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void) async throws -> FullTranscript {
        let sessionURL = vault.sessionURL(id: sessionId)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        var manifest = try vault.loadManifest(id: sessionId)
        guard manifest.hasCompleted(.transcribing), var transcript = SpeakerTimeline.load(sessionURL: sessionURL) else {
            throw SettingsValidationError("Finish transcription with Retry Analysis before reviewing speakers.")
        }
        if reanalyze {
            await onStatus(.transcribing, "Identifying speakers locally (first use downloads models)…")
            transcript = await SpeakerDiarizer.shared.analyze(transcript, sessionURL: sessionURL)
        }
        if let names { transcript = SpeakerTimeline.names(names, appliedTo: transcript) }
        transcript = try SpeakerTimeline.correcting(assignments, in: transcript)
        try SpeakerTimeline.save(transcript, sessionURL: sessionURL)
        writtenTranscript = transcript
        for index in manifest.tasks.indices {
            manifest.tasks[index].quotes = manifest.tasks[index].quotes.map { quote in
                var updated = quote
                updated.speaker = SpeakerTimeline.quoteSpeaker(quote, transcript: transcript)
                return updated
            }
        }
        // Old packs may contain system-only audio. An explicit local speaker
        // analysis also refreshes those clips with microphone + call audio.
        if reanalyze {
            await onStatus(.slicing, "Updating clips with room and call audio…")
            let clipSource = ClipExporter.PreparedSource(sessionURL: sessionURL)
            defer { clipSource.cleanup() }
            for index in manifest.slices.indices where manifest.slices[index].clipPath != nil {
                manifest.slices[index] = try await exporter.export(sessionURL: sessionURL, slice: manifest.slices[index], mediaDuration: manifest.duration.mediaSeconds, preparedSource: clipSource)
            }
        }
        try vault.write(manifest: &manifest)
        var timing = PipelineTiming.load(sessionURL: sessionURL) ?? PipelineTiming()
        _ = try await SessionExport(vault: vault).finishExport(sessionId: sessionId, sessionURL: sessionURL, manifest: &manifest,
                                   transcript: transcript, pins: vault.loadPinTimes(sessionId: sessionId),
                                   timing: &timing, completesAnalysis: false, onStatus: onStatus)
        return transcript
    }

}

extension SessionVault {
    /// Re-check after Whisper / clip encode. A planted session-folder symlink
    /// must not receive the transcript, clips, or zip (C2).
    func requireUsableSession(_ sessionURL: URL, id: String) throws {
        guard ExportRel.isUsableSessionRoot(sessionURL) else {
            throw SessionVaultError.sessionMissing(id)
        }
        if (try? sessionURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            throw SessionVaultError.sessionMissing(id)
        }
    }
}
