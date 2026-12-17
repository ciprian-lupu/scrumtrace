import Foundation

/// Resolves the selected transcript, resumes interrupted work and persists a new local pass.
/// The caller owns the last successful in-memory pass between attempts.
struct SessionTranscription {
    let vault: SessionVault
    let transcriber: WhisperTranscriber

    func prepare(
        manifest: inout SessionManifest, writtenTranscript: inout FullTranscript?, timing: inout PipelineTiming,
        whisperModel: String, whisperSource: WhisperModelSource, identifySpeakers: Bool, localOnly: Bool,
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void,
        onEvent: @escaping @MainActor (ProcessingEvent) -> Void
    ) async throws -> FullTranscript {
        let sessionId = manifest.sessionId
        let sessionURL = vault.sessionURL(id: sessionId)
        // A selected primary is a complete, timestamped archive artifact.
        // Retry Analysis must be able to resume from it even if an older
        // manifest was interrupted before recording the transcribing stage.
        if !manifest.hasCompleted(.transcribing),
           let primary = SpeakerTimeline.load(sessionURL: sessionURL),
           primary.hasTimedSegments, !primary.needsTranscriptionRetry {
            manifest.complete(.transcribing)
            manifest.begin(.transcribing)
            try vault.write(manifest: &manifest)
        }
        if manifest.hasCompleted(.transcribing),
           let archived = SpeakerTimeline.load(sessionURL: sessionURL), archived.needsTranscriptionRetry {
            manifest.invalidate(from: .transcribing)
            manifest.begin(.transcribing)
            try vault.write(manifest: &manifest)
        }

        var justFinishedTranscribing = false
        var diarizedArchive = false
        if !localOnly && !manifest.hasCompleted(.transcribing) {
            timing.whisperIncomplete = false
            try timing.write(sessionURL: sessionURL)
            manifest.begin(.transcribing)
            try vault.write(manifest: &manifest)
            await onStatus(.transcribing, "Loading Whisper model…")
            let whisperStarted = Date()
            try Task.checkCancellation()
            let transcribed = try await transcribe(
                sessionURL: sessionURL,
                model: whisperModel,
                source: whisperSource,
                onStatus: onStatus,
                onEvent: onEvent
            )
            // Finish later: WhisperKit checks cancellation per window but not after the last one, so a decode can
            // return after the request. Nothing below may be written for a cancelled run.
            try Task.checkCancellation()
            var transcript = transcribed.transcript
            transcript.sessionId = sessionId
            if transcribed.incomplete, let previous = SpeakerTimeline.load(sessionURL: sessionURL), previous.hasUsableText {
                let analysis = transcript.transcriptionAnalysis
                transcript = previous
                transcript.transcriptionAnalysis = analysis
                AgentLog.event("whisper_previous_retained", ["session": sessionId])
            }
            if identifySpeakers, !localOnly, !transcribed.incomplete {
                await onStatus(.transcribing, "Identifying speakers locally (first use downloads models)…")
                transcript = await SpeakerDiarizer.shared.analyze(transcript, sessionURL: sessionURL)
                try Task.checkCancellation()
            }
            timing.whisperIncomplete = transcribed.incomplete
            timing.whisperLoadSeconds = transcribed.modelLoadSeconds
            if let load = transcribed.modelLoadSeconds {
                timing.stageSeconds[ProcessingStage.loadingModel.rawValue] = load
            }
            timing.stageSeconds[ProcessingStage.transcribing.rawValue] = max(0, Date().timeIntervalSince(whisperStarted) - (transcribed.modelLoadSeconds ?? 0))
            try vault.requireUsableSession(sessionURL, id: sessionId)
            let persistablePass = !(transcript.sources ?? []).isEmpty || !transcript.segments.isEmpty
            // A failed Whisper pass must not replace a transcript already on
            // disk. Retry can transcribe again; slicing waits until this stage
            // completes (C5 / D14).
            if persistablePass
                || ExportRel.existingSessionFile(ScrumTracePath.fullTranscript, sessionURL: sessionURL) == nil {
                let data = try JSONEncoder().encode(transcript)
                try ExportRel.writeContainedData(
                    data,
                    relative: ScrumTracePath.fullTranscript,
                    sessionURL: sessionURL
                )
                writtenTranscript = transcript
            }
            timing.whisperWallSeconds = Date().timeIntervalSince(whisperStarted)
            timing.whisperSources = transcript.sources ?? []
            try timing.write(sessionURL: sessionURL)
            let hadAudio = ExportRel.existingSessionFile(ScrumTracePath.audioWav, sessionURL: sessionURL) != nil
                || ExportRel.existingSessionFile(ScrumTracePath.sessionMovie, sessionURL: sessionURL) != nil
            // If Whisper never loaded, or every audio pass threw, leave the
            // stage open so Retry can try again. Empty speech after a
            // successful load still completes (sources is non-empty).
            if transcriber.isReady || !hadAudio {
                let ranAPass = !(transcript.sources ?? []).isEmpty || !transcript.segments.isEmpty
                if !hadAudio || (ranAPass && !transcribed.incomplete) {
                    manifest.complete(.transcribing)
                    justFinishedTranscribing = true
                }
            }
            try vault.write(manifest: &manifest)
        }

        if identifySpeakers, !localOnly, manifest.hasCompleted(.transcribing),
           let archived = SpeakerTimeline.load(sessionURL: sessionURL), archived.speakerAnalysis == nil {
            try Task.checkCancellation()
            if !justFinishedTranscribing {
                await onEvent(.skipped(.loadingModel, reason: ProcessingSkipReason.alreadyDone.rawValue))
                await onEvent(.stage(.transcribing))
                diarizedArchive = true
            }
            await onStatus(.transcribing, "Identifying speakers locally (first use downloads models)…")
            let analyzed = await SpeakerDiarizer.shared.analyze(archived, sessionURL: sessionURL)
            try Task.checkCancellation()
            try SpeakerTimeline.save(analyzed, sessionURL: sessionURL)
            writtenTranscript = analyzed
        }
        if localOnly && !manifest.hasCompleted(.transcribing) {
            await onStatus(.transcribing, "Local-only export uses the existing transcript; transcription was not rerun.")
            await onEvent(.skipped(.loadingModel, reason: ProcessingSkipReason.localOnly.rawValue))
            await onEvent(.skipped(.transcribing, reason: ProcessingSkipReason.localOnly.rawValue))
        } else if !(!localOnly && !manifest.hasCompleted(.transcribing)) && !justFinishedTranscribing && !diarizedArchive {
            // A retry that found the transcript complete on disk.
            await onEvent(.skipped(.loadingModel, reason: ProcessingSkipReason.alreadyDone.rawValue))
            await onEvent(.skipped(.transcribing, reason: ProcessingSkipReason.alreadyDone.rawValue))
        }
        let transcript = loadTranscript(sessionURL: sessionURL, sessionId: sessionId, writtenTranscript: writtenTranscript)
        var recoveredReadableTranscript = false
        if manifest.hasCompleted(.transcribing), transcriptArchiveUnreadable(sessionURL: sessionURL) {
            // Corrupt archive/full_transcript.json must not slice as silence (C5).
            if let written = writtenTranscript, written.sessionId == sessionId {
                let data = try JSONEncoder().encode(written)
                try ExportRel.writeContainedData(
                    data,
                    relative: ScrumTracePath.fullTranscript,
                    sessionURL: sessionURL
                )
                recoveredReadableTranscript = true
            } else {
                manifest.invalidate(from: .transcribing)
                manifest.begin(.transcribing)
                manifest.tasks = []
                try vault.write(manifest: &manifest)
            }
        }

        if justFinishedTranscribing || recoveredReadableTranscript {
            manifest.invalidate(from: .slicing)
            manifest.tasks = []
            // Persist immediately so a crash during clip export cannot leave
            // slicing marked complete on disk while the new transcript is unused.
            try vault.write(manifest: &manifest)
        }
        return transcript
    }

    /// Throws only `CancellationError` (Finish later): every other failure is folded into `incomplete`, as before,
    /// so a cancelled pass can never become a persistable partial transcript.
    private func transcribe(
        sessionURL: URL,
        model: String,
        source: WhisperModelSource,
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void,
        onEvent: @escaping @MainActor (ProcessingEvent) -> Void = { _ in }
    ) async throws -> (transcript: FullTranscript, incomplete: Bool, modelLoadSeconds: TimeInterval?) {
        let resolved = WhisperTranscriber.whisperKitModelName(model)
        var modelLoadSeconds: TimeInterval?
        do {
            if !transcriber.isReady(for: model, source: source) {
                await onEvent(.stage(.loadingModel))
                let loadStarted = Date()
                try await waitForPrepare(model: model, source: source, resolved: resolved, onStatus: onStatus)
                modelLoadSeconds = Date().timeIntervalSince(loadStarted)
            } else {
                await onEvent(.skipped(.loadingModel, reason: ProcessingSkipReason.alreadyLoaded.rawValue))
            }
            await onEvent(.stage(.transcribing))
            await onStatus(.transcribing, "Transcribing locally with WhisperKit")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AgentLog.event("whisper_pass_fail", [
                "source": "prepare",
                "error": AgentLog.sanitize(error.localizedDescription)
            ])
            return (FullTranscript(sessionId: "", language: "en", segments: []), true, modelLoadSeconds)
        }
        let layout = CaptureAudioLayout.load(sessionURL: sessionURL)
        let wavExists = ExportRel.existingSessionFile(ScrumTracePath.audioWav, sessionURL: sessionURL) != nil
        let movieExists = ExportRel.existingSessionFile(ScrumTracePath.sessionMovie, sessionURL: sessionURL) != nil
        let wav = sessionURL.appendingPathComponent(ScrumTracePath.audioWav)
        let movie = sessionURL.appendingPathComponent(ScrumTracePath.sessionMovie)
        let wantsMoviePass = layout.systemAudioInMovie && (layout.microphoneWav || !wavExists)
        // Real progress: seconds of audio decoded out of the inputs this run will decode. A pass that is silent,
        // missing or fails still counts its seconds as done so the bar reaches the end.
        let willDecodeMovie = movieExists && layout.shouldTranscribeMovie(wavExists: wavExists, movieExists: movieExists)
        let wavSeconds = wavExists ? ((try? await WhisperTranscriber.audioSeconds(of: wav)) ?? 0) : 0
        let movieSeconds = willDecodeMovie ? ((try? await WhisperTranscriber.audioSeconds(of: movie)) ?? 0) : 0
        let totalSeconds = wavSeconds + movieSeconds
        let passCount = (wavExists ? 1 : 0) + (willDecodeMovie ? 1 : 0)
        let report: @Sendable (Double) -> Void = { done in
            guard totalSeconds > 0 else { return }
            Task { @MainActor in
                onEvent(.progress(.audioSeconds(done: min(done, totalSeconds), total: totalSeconds, passes: passCount)))
            }
        }
        var passes: [TranscriptQuery.SourcePass] = []
        var requiredFailed = false
        if wavExists {
            do {
                let speaker = layout.microphoneWav ? "room" : "system"
                let wavTranscript = try await transcriber.transcribeFile(at: wav, sessionURL: sessionURL, onProgress: { done, _ in
                    report(min(done, wavSeconds))
                })
                requiredFailed = requiredFailed || wavTranscript.needsTranscriptionRetry
                passes.append(
                    TranscriptQuery.SourcePass(
                        speaker: speaker,
                        transcript: wavTranscript,
                        offsetSeconds: layout.wavStartMediaSeconds ?? 0
                    )
                )
                AgentLog.event("whisper_pass_ok", [
                    "source": "wav",
                    "segments": String(wavTranscript.segments.count)
                ])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep shots/clips; Retry Analysis can transcribe again.
                requiredFailed = true
                AgentLog.event("whisper_pass_fail", [
                    "source": "wav",
                    "error": AgentLog.sanitize(error.localizedDescription)
                ])
            }
            report(wavSeconds)
        }
        if wantsMoviePass && !movieExists {
            requiredFailed = true
            AgentLog.event("whisper_pass_fail", [
                "source": "movie",
                "error": "archive/session.mp4 is missing"
            ])
        } else if layout.shouldTranscribeMovie(wavExists: wavExists, movieExists: movieExists) {
            if !Self.volumeHasRoom(sessionURL: sessionURL, neededBytes: Self.movieCopyBudget(sessionURL: sessionURL)) {
                requiredFailed = true
                AgentLog.event("whisper_pass_fail", [
                    "source": "movie",
                    "error": "Not enough free disk space for the Whisper movie pass"
                ])
            } else {
            do {
                let movieTranscript = try await transcriber.transcribeMovieAudio(at: movie, sessionURL: sessionURL, onProgress: { done, _ in
                    report(wavSeconds + min(done, movieSeconds))
                })
                requiredFailed = requiredFailed || movieTranscript.needsTranscriptionRetry
                passes.append(TranscriptQuery.SourcePass(speaker: "system", transcript: movieTranscript))
                AgentLog.event("whisper_pass_ok", [
                    "source": "movie",
                    "segments": String(movieTranscript.segments.count)
                ])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                requiredFailed = true
                AgentLog.event("whisper_pass_fail", [
                    "source": "movie",
                    "error": AgentLog.sanitize(error.localizedDescription)
                ])
            }
            }
            report(totalSeconds)
        }
        if passes.isEmpty {
            return (FullTranscript(sessionId: "", language: "en", segments: []), true, modelLoadSeconds)
        }
        var merged = TranscriptQuery.merge(passes, sessionId: "")
        let completedSources = Set(passes.map(\.speaker))
        var expectedSources: Set<String> = []
        if wavExists { expectedSources.insert(layout.microphoneWav ? "room" : "system") }
        if wantsMoviePass { expectedSources.insert("system") }
        for source in expectedSources.subtracting(completedSources) {
            merged.transcriptionAnalysis?.append(TranscriptionAnalysis(source: source, status: "failed"))
        }
        return (merged, requiredFailed, modelLoadSeconds)
    }

    private func waitForPrepare(
        model: String,
        source: WhisperModelSource,
        resolved: String,
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void
    ) async throws {
        await onStatus(.transcribing, "Loading Whisper model (\(resolved))…")
        // The prepare is a structured child: cancelling the group (Finish later, or the timeout) releases this
        // caller through `CancellableAwait`, while the detached load inside the transcriber keeps going for the
        // next caller. The panel shows the elapsed time, so there is no status ticker here any more.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.transcriber.prepare(model: model, source: source)
            }
            group.addTask {
                try await Task.sleep(
                    nanoseconds: UInt64(WhisperTranscriber.prepareTimeoutSeconds * 1_000_000_000)
                )
                throw NSError(
                    domain: "ScrumTrace",
                    code: 12,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Whisper model load timed out after 12 minutes. Check the network or pick a smaller model in Settings."
                    ]
                )
            }
            try await group.next()
            group.cancelAll()
        }
    }

    private static func volumeHasRoom(sessionURL: URL, neededBytes: Int64) -> Bool {
        let values = try? sessionURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let cap = values?.volumeAvailableCapacityForImportantUsage, cap > 0 {
            return cap > neededBytes
        }
        return true
    }

    private static func movieCopyBudget(sessionURL: URL) -> Int64 {
        let bytes = ExportRel.regularFileByteCount(
            relative: ScrumTracePath.sessionMovie,
            sessionURL: sessionURL
        ) ?? 0
        return max(Int64(bytes) / 8, 64 * 1024 * 1024)
    }

    private func loadTranscript(sessionURL: URL, sessionId: String, writtenTranscript: FullTranscript?) -> FullTranscript {
        if ExportRel.existingSessionFile(ScrumTracePath.fullTranscript, sessionURL: sessionURL) != nil,
           let data = ExportRel.readContainedData(
            relative: ScrumTracePath.fullTranscript,
            sessionURL: sessionURL
           ),
           let transcript = try? JSONDecoder().decode(FullTranscript.self, from: data) {
            return transcript
        }
        if let written = writtenTranscript, written.sessionId == sessionId {
            return written
        }
        return FullTranscript(sessionId: sessionId, language: "en", segments: [])
    }

    /// Completed transcribing with a missing or non-JSON archive transcript
    /// is not a silent room. Retry must run Whisper again (C5 / D14).
    private func transcriptArchiveUnreadable(sessionURL: URL) -> Bool {
        guard ExportRel.existingSessionFile(ScrumTracePath.fullTranscript, sessionURL: sessionURL) != nil else {
            return true
        }
        guard let data = ExportRel.readContainedData(
            relative: ScrumTracePath.fullTranscript,
            sessionURL: sessionURL
        ) else {
            return true
        }
        return (try? JSONDecoder().decode(FullTranscript.self, from: data)) == nil
    }
}
