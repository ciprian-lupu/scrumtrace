import Foundation

/// Evaluates one recording at a time, retaining independent checkpoints for each provider.
/// Retries share a bounded budget. No model or capture device is needed to evaluate a saved transcript.
final class SessionEvaluation: @unchecked Sendable {
    private let vault: SessionVault
    private let providerFactory: @Sendable (AIProviderConfiguration) -> any AIProvider
    private let retryPolicy: ProviderRetryPolicy
    /// Waits between attempts. Tests replace it so a repeated call does not sleep.
    private let retrySleep: @Sendable (TimeInterval) async throws -> Void
    private let evalLock = NSLock()
    private var evalAuthFailed = false
    /// Extra provider attempts this evaluation run has spent; guarded by `evalLock`.
    private var evalRetriesSpent = 0

    init(
        vault: SessionVault,
        retryPolicy: ProviderRetryPolicy = .standard,
        retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        providerFactory: @escaping @Sendable (AIProviderConfiguration) -> any AIProvider = { AIEngine.make(configuration: $0) }
    ) {
        self.retryPolicy = retryPolicy
        self.retrySleep = retrySleep
        self.providerFactory = providerFactory
        self.vault = vault
    }

    func run(
        manifest: inout SessionManifest, transcript: FullTranscript, timing: inout PipelineTiming,
        configuration: AIProviderConfiguration, serviceConfigurations: [AIServiceConfiguration]?,
        localOnly: Bool, reviewUpload: UploadReview.Prompt?,
        onProgress: @escaping @MainActor (String, Double?) -> Void,
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void,
        onEvent: @escaping @MainActor (ProcessingEvent) -> Void
    ) async throws {
        let sessionId = manifest.sessionId
        let sessionURL = vault.sessionURL(id: sessionId)
        try vault.requireUsableSession(sessionURL, id: sessionId)
        let comparisonServices = serviceConfigurations ?? []
        let isComparison = serviceConfigurations != nil
        // A cloud speech request has its own audio consent. This decision covers
        // only the final text and JPEGs, once local speech and slicing have finished.
        if !localOnly, isComparison, manifest.hasCompleted(.transcribing), let reviewUpload {
            let previous = manifest.uploadConsent
            let destinations = comparisonServices.map(\.destination)
            if destinations.isEmpty {
                manifest.uploadConsent = .denied
            } else if previous.approved || previous.needsReprompt(destinations: destinations) {
                let review = try uploadReview(manifest: manifest, transcript: transcript,
                                              sessionURL: sessionURL, services: comparisonServices)
                if review.requiresDecision(previous) {
                    try Task.checkCancellation()
                    let decision = await reviewUpload(review)
                    try Task.checkCancellation()
                    try vault.requireUsableSession(sessionURL, id: sessionId)
                    let disk = try vault.loadManifest(id: sessionId)
                    guard disk.sessionId == sessionId, disk.uploadConsent == previous,
                          disk.slices == manifest.slices, disk.lifecycle == manifest.lifecycle,
                          disk.localProcedure == manifest.localProcedure else { throw ComparisonInputError.changed }
                    try review.apply(decision, to: &manifest)
                } else if review.entries.isEmpty && previous.needsReprompt(destinations: destinations) {
                    manifest.uploadConsent = .denied
                }
            }
            if manifest.uploadConsent != previous { try vault.write(manifest: &manifest) }
        }
        let needsEvaluate = (isComparison
            ? !manifest.hasCompleted(.evaluating) || manifest.slices.contains { slice in
                comparisonServices.contains { service in
                    !Self.completedEvaluation(slice, service: service)
                }
            }
            : !manifest.hasCompleted(.evaluating)
            || manifest.slices.contains { $0.analysisStatus == .offlineFailed || $0.analysisStatus == .pending }
            || (manifest.uploadConsent.approved
                && manifest.slices.contains { $0.analysisStatus == .skipped }))

        if needsEvaluate {
            if !manifest.hasCompleted(.transcribing) {
                // Retry Analysis transcribes first. Do not mark evaluating
                // complete from an empty transcript that Whisper never produced.
                // Synthesize is also withheld until transcribing completes (below).
                await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.transcriptionIncomplete.rawValue))
            } else if localOnly {
                await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.localOnly.rawValue))
                await onStatus(.evaluating, "Local-only export — provider evaluation disabled")
                // Existing successful findings survive only while their inputs
                // remain current; this branch never creates a provider.
                if manifest.slices.contains(where: { $0.analysisStatus != .success }) {
                    abandonEvaluate(manifest: &manifest, failedStatus: .skipped, markOffline: false)
                } else {
                    manifest.complete(.evaluating)
                }
                try vault.write(manifest: &manifest)
            } else if !manifest.uploadConsent.approved
                        || (isComparison && reviewUpload != nil && manifest.uploadConsent.reviewedInputs == nil) {
                await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.consent.rawValue))
                await onStatus(.evaluating, "Upload not approved — local export only")
                abandonEvaluate(manifest: &manifest, failedStatus: .skipped, markOffline: false)
                AgentLog.event("eval_done", [
                    "session": sessionId,
                    "clips": String(manifest.slices.count),
                    "approved": "0",
                    "provider": configuration.kind.rawValue
                ])
                try vault.write(manifest: &manifest)
            } else if isComparison {
                try Task.checkCancellation()
                let evaluatingStarted = Date()
                try await evaluateComparison(
                    manifest: &manifest,
                    transcript: transcript,
                    sessionURL: sessionURL,
                    services: comparisonServices,
                    onProgress: onProgress,
                    onStatus: onStatus,
                    onEvent: onEvent
                )
                timing.stageSeconds[ProcessingStage.evaluating.rawValue] = Date().timeIntervalSince(evaluatingStarted)
            } else if configuration.kind == .anthropic && (
                configuration.model.isEmpty
                    || AIProviderConfiguration.isRetiredAnthropic(configuration.model)
            ) {
                await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.modelRefused.rawValue))
                await onStatus(.evaluating, "Anthropic model missing or retired — local export only")
                abandonEvaluate(manifest: &manifest, failedStatus: .skipped, markOffline: false)
                AgentLog.event("eval_done", [
                    "session": sessionId,
                    "clips": String(manifest.slices.count),
                    "approved": "1",
                    "provider": configuration.kind.rawValue,
                    "error": "model_refused"
                ])
                try vault.write(manifest: &manifest)
            } else if configuration.kind.requiresAPIKey && configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.keyMissing.rawValue))
                await onStatus(.evaluating, "API key missing — local export only")
                // Local-only is a valid outcome, not a failed session. Retry
                // re-evaluates skipped slices once a key is saved.
                abandonEvaluate(manifest: &manifest, failedStatus: .skipped, markOffline: false)
                AgentLog.event("eval_done", [
                    "session": sessionId,
                    "clips": String(manifest.slices.count),
                    "approved": "1",
                    "provider": configuration.kind.rawValue,
                    "error": "key_missing"
                ])
                try vault.write(manifest: &manifest)
            } else {
                try Task.checkCancellation()
                let evaluatingStarted = Date()
                manifest.begin(.evaluating)
                try vault.write(manifest: &manifest)
                await onEvent(.stage(.evaluating))
                resetEvalAuthGate()
                await onStatus(.evaluating, "Evaluating slices with the configured model")
                let provider = providerFactory(configuration)
                var tasks = manifest.tasks.filter { task in
                    manifest.slices.first { $0.sliceId == task.sourceSliceId }?.analysisStatus == .success
                }
                var updatedSlices: [SliceRecord] = manifest.slices.filter {
                    $0.analysisStatus == .success
                }
                let toRun = manifest.slices.filter { $0.analysisStatus != .success }
                await onEvent(.progress(.count(done: 0, total: toRun.count, unit: "provider calls")))
                // Serial: a 401 must not leave other slices uploading stills (Gate 5).
                // Persist after each slice so a crash does not re-upload successes (D14).
                for (index, slice) in toRun.enumerated() {
                    try Task.checkCancellation()
                    await onProgress("Analyzing items", Double(updatedSlices.count) / Double(max(1, manifest.slices.count)))
                    let result = await self.evaluateSlice(
                        slice: slice,
                        manifest: manifest,
                        transcript: transcript,
                        sessionURL: sessionURL,
                        provider: provider,
                        configuration: configuration
                    )
                    // Finish later: a call the request interrupted stays pending instead of being persisted as failed.
                    try Task.checkCancellation()
                    updatedSlices.append(result.0)
                    tasks.append(contentsOf: result.1)
                    // Unique IDs only — do not rank/drop until every slice is in
                    // (a crash must not lose extras that later ranking needs).
                    tasks = uniquedTaskIds(tasks)
                    let done = Set(updatedSlices.map(\.sliceId))
                    let remaining = toRun.filter { !done.contains($0.sliceId) }
                    manifest.slices = (updatedSlices + remaining).sorted { $0.sliceId < $1.sliceId }
                    // Keep the full candidate list on disk. Rank only after every
                    // slice so a crash cannot drop extras that later ranking needs.
                    manifest.tasks = tasks
                    try vault.write(manifest: &manifest)
                    await onEvent(.progress(.count(done: index + 1, total: toRun.count, unit: "provider calls")))
                    await onProgress("Analyzing items", Double(updatedSlices.count) / Double(max(1, manifest.slices.count)))
                }
                manifest.slices = updatedSlices.sorted { $0.sliceId < $1.sliceId }
                mergeUncoveredReview(manifest: &manifest, kept: tasks)
                let anyFailed = manifest.slices.contains { $0.analysisStatus == .offlineFailed }
                manifest.complete(.evaluating)
                timing.stageSeconds[ProcessingStage.evaluating.rawValue] = Date().timeIntervalSince(evaluatingStarted)
                if anyFailed {
                    manifest.markOfflineFailed()
                }
                AgentLog.event("eval_done", [
                    "session": sessionId,
                    "clips": String(manifest.slices.count),
                    "approved": manifest.uploadConsent.approved ? "1" : "0",
                    "provider": configuration.kind.rawValue
                ])
                try vault.write(manifest: &manifest)
            }
        } else {
            await onEvent(.skipped(.evaluating, reason: ProcessingSkipReason.alreadyDone.rawValue))
        }
    }

    private func rejection(for config: AIProviderConfiguration) -> String? {
        if config.kind.requiresAPIKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "key_missing" }
        if config.kind == .anthropic && (config.model.isEmpty || AIProviderConfiguration.isRetiredAnthropic(config.model)) { return "model_refused" }
        if !config.acceptsText || !config.acceptsImages { return "comparison_requires_text_and_images" }
        do { try config.validate() } catch { return "configuration_invalid" }
        return nil
    }

    func uploadReview(
        manifest: SessionManifest, transcript: FullTranscript, sessionURL: URL,
        services: [AIServiceConfiguration]
    ) throws -> UploadReview {
        let eligible = services.filter { service in
            var config = service.configuration
            config.acceptsVideo = false
            return rejection(for: config) == nil
        }
        var entries: [UploadReview.Entry] = []
        for slice in manifest.slices {
            try Task.checkCancellation()
            let pending = eligible.filter { !Self.completedEvaluation(slice, service: $0) }
            guard var config = pending.first?.configuration else { continue }
            config.acceptsVideo = false
            guard let request = evidenceRequest(
                slice: slice, linked: shotsLinked(to: slice, in: manifest), manifest: manifest,
                transcript: transcript, sessionURL: sessionURL, configuration: config
            ).request else { continue }
            let input = ComparisonInput(request: request)
            entries.append(try UploadReview.Entry(slice: slice, destinations: pending.map(\.destination), input: input))
        }
        return UploadReview(destinations: services.map(\.destination), entries: entries)
    }

    /// Comparison runs one selected destination at a time, then one slice at a
    /// time. Results are never supplied to another model or folded into a
    /// consensus; the manifest persists the `(slice, service)` checkpoint after
    /// each request so Retry only resumes unfinished pairs.
    func evaluateComparison(
        manifest: inout SessionManifest,
        transcript: FullTranscript,
        sessionURL: URL,
        services: [AIServiceConfiguration],
        onProgress: @escaping @MainActor (String, Double?) -> Void = { _, _ in },
        onStatus: @escaping @MainActor (PipelineStatus, String) -> Void,
        onEvent: @escaping @MainActor (ProcessingEvent) -> Void = { _ in }
    ) async throws {
        guard manifest.uploadConsent.approved,
              !manifest.uploadConsent.needsReprompt(destinations: services.map(\.destination)) else {
            throw SettingsValidationError("Approve the selected comparison destinations before uploading.")
        }
        resetEvalAuthGate()
        manifest.begin(.evaluating)
        try vault.write(manifest: &manifest)
        await onEvent(.stage(.evaluating))
        try Task.checkCancellation()
        let cache = ComparisonInputCache(slices: manifest.slices, reviewed: manifest.uploadConsent.reviewedInputs)
        let totalCalls = services.count * manifest.slices.count
        var doneCalls = 0
        await onEvent(.progress(.count(done: 0, total: totalCalls, unit: "provider calls")))
        let total = services.reduce(0) { count, service in
            count + manifest.slices.filter { !Self.completedEvaluation($0, service: service) }.count
        }
        var finished = 0
        for service in services {
            var config = service.configuration
            // A common wire contract is mandatory, including single-service runs
            // that may have another model added on Retry.
            config.acceptsVideo = false
            if let invalid = rejection(for: config) {
                let skipped = manifest.slices.filter { !Self.completedEvaluation($0, service: service) }.count
                for index in manifest.slices.indices {
                    guard !Self.completedEvaluation(manifest.slices[index], service: service) else { continue }
                    setServiceEvaluation(&manifest.slices[index], service: service, status: .skipped, media: [], diagnostic: invalid)
                }
                AgentLog.event("eval_service", ["service": service.service.id, "status": "skipped", "error": invalid])
                finished += skipped
                try vault.write(manifest: &manifest)
                doneCalls += manifest.slices.count
                await onEvent(.progress(.count(done: doneCalls, total: totalCalls, unit: "provider calls")))
                continue
            }
            await onStatus(.evaluating, "Evaluating slices with \(service.service.name) — \(service.service.model)")
            let provider = ComparisonProvider(provider: providerFactory(config), cache: cache)
            for index in manifest.slices.indices {
                guard !Self.completedEvaluation(manifest.slices[index], service: service) else {
                    doneCalls += 1
                    await onEvent(.progress(.count(done: doneCalls, total: totalCalls, unit: "provider calls")))
                    continue
                }
                try Task.checkCancellation()
                let source = manifest.slices[index]
                await onProgress("Analyzing items with \(service.service.name)", Double(finished) / Double(max(1, total)))
                setServiceEvaluation(&manifest.slices[index], service: service, status: .pending, media: [])
                try vault.write(manifest: &manifest)
                let result = await evaluateSlice(
                    slice: source,
                    manifest: manifest,
                    transcript: transcript,
                    sessionURL: sessionURL,
                    provider: provider,
                    configuration: config
                )
                // Finish later: the pending row stays pending; a retry evaluates it again.
                try Task.checkCancellation()
                let fingerprint = await cache.fingerprint(for: source.sliceId)
                let diagnostic = await cache.diagnostic(for: source.sliceId)
                setServiceEvaluation(&manifest.slices[index], service: service, status: result.0.analysisStatus,
                    media: result.0.mediaSent ?? [], fingerprint: fingerprint,
                    diagnostic: diagnostic ?? (result.0.analysisStatus == .offlineFailed ? "provider_failed_or_auth_stopped" : nil))
                manifest.tasks.removeAll { $0.serviceId == service.service.id && $0.sourceSliceId == source.sliceId }
                manifest.tasks.append(contentsOf: tagged(result.1, service: service))
                try vault.write(manifest: &manifest)
                doneCalls += 1
                await onEvent(.progress(.count(done: doneCalls, total: totalCalls, unit: "provider calls")))
                finished += 1
                await onProgress("Analyzing items with \(service.service.name)", Double(finished) / Double(max(1, total)))
            }
        }
        for index in manifest.slices.indices { refreshLegacyStatus(&manifest.slices[index]) }
        manifest.complete(.evaluating)
        if manifest.slices.contains(where: { $0.serviceEvaluations.contains { $0.status == .offlineFailed } }) {
            manifest.markOfflineFailed()
        }
        AgentLog.event("eval_done", ["session": manifest.sessionId, "clips": String(manifest.slices.count), "services": String(services.count), "approved": manifest.uploadConsent.approved ? "1" : "0"])
        try vault.write(manifest: &manifest)
    }

    static func completedEvaluation(_ slice: SliceRecord, service: AIServiceConfiguration) -> Bool {
        slice.serviceEvaluations.contains {
            $0.serviceId == service.service.id && $0.status == .success
                && $0.destination == service.destination && $0.inputFingerprint != nil
        }
    }

    private func setServiceEvaluation(_ slice: inout SliceRecord, service: AIServiceConfiguration, status: SliceAnalysisStatus, media: [String], fingerprint: String? = nil, diagnostic: String? = nil) {
        let retainedFingerprint = fingerprint ?? slice.serviceEvaluations.first { $0.serviceId == service.service.id }?.inputFingerprint
        let entry = SliceServiceEvaluation(serviceId: service.service.id, serviceName: service.service.name, provider: service.service.provider.rawValue, model: service.service.model, status: status, mediaSent: media, inputFingerprint: retainedFingerprint, destination: service.destination, diagnostic: diagnostic)
        if let index = slice.serviceEvaluations.firstIndex(where: { $0.serviceId == service.service.id }) {
            slice.serviceEvaluations[index] = entry
        } else {
            slice.serviceEvaluations.append(entry)
        }
        refreshLegacyStatus(&slice)
    }

    private func refreshLegacyStatus(_ slice: inout SliceRecord) {
        guard !slice.serviceEvaluations.isEmpty else { return }
        let values = slice.serviceEvaluations.map(\.status)
        slice.analysisStatus = values.allSatisfy { $0 == .success } ? .success
            : values.contains(.offlineFailed) ? .offlineFailed
            : values.contains(.pending) ? .pending : .skipped
    }

    private func tagged(_ tasks: [TaskRecord], service: AIServiceConfiguration) -> [TaskRecord] {
        tasks.enumerated().map { index, task in
            var copy = task
            copy.taskId = "\(service.service.id)-\(task.sourceSliceId)-TASK-\(index + 1)"
            copy.serviceId = service.service.id
            copy.serviceName = service.service.name
            copy.serviceModel = service.service.model
            return copy
        }
    }

    private func evidenceRequest(
        slice: SliceRecord, linked: [ShotRecord], manifest: SessionManifest, transcript: FullTranscript,
        sessionURL: URL, configuration: AIProviderConfiguration
    ) -> (request: SliceEvaluationRequest?, media: [String]) {
        let shotNote = linked
            .filter { $0.tMedia >= slice.startMedia && $0.tMedia <= slice.endMedia }
            .filter { $0.id == slice.associatedShotId }
            .map(\.note)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        var excerpt = TranscriptQuery.excerpt(from: transcript, start: slice.startMedia, end: slice.endMedia)
        if !configuration.acceptsText {
            excerpt = ""
        }
        var images: [URL] = []
        var seenImage = Set<String>()
        func appendImage(_ relative: String) {
            guard !EvidenceValidator.ownedByOtherAssociatedShot(
                relative,
                slice: slice,
                shots: linked
            ) else { return }
            guard EvidenceValidator.framesOverlapSlice(
                [relative],
                slice: slice,
                shots: linked,
                sessionURL: sessionURL
            ) else { return }
            guard let contained = ExportRel.existingSessionFile(relative, sessionURL: sessionURL) else { return }
            let url = sessionURL.appendingPathComponent(contained)
            guard seenImage.insert(url.path).inserted else { return }
            images.append(url)
        }
        for shot in linked {
            for path in shot.stillCandidates {
                appendImage(path)
            }
        }
        for still in slice.stills {
            appendImage(still)
        }
        if !configuration.acceptsImages {
            images = []
        } else {
            // media_sent is what actually leaves the Mac (C4). Skip stills
            // jpegPayload cannot openat-read or JPEG-encode.
            images = images.filter { url in
                ImageBase64.jpegPayload(url: url, sessionRoot: sessionURL) != nil
            }
        }
        images = Array(images.prefix(4))
        var mediaSent: [String] = []
        if configuration.acceptsImages && !images.isEmpty {
            mediaSent.append("stills")
        }
        if !excerpt.isEmpty {
            mediaSent.append("transcript")
        }
        var clipURL: URL?
        if ProviderWireMedia.willUploadClip(configuration: configuration) {
            let clip = slice.exportClipPath ?? slice.clipPath
            var contained = clip.flatMap { ExportRel.existingSessionFile($0, sessionURL: sessionURL) }
            if contained == nil {
                for path in EvidenceValidator.sliceClipPaths(slice) {
                    if let found = ExportRel.existingSessionFile(path, sessionURL: sessionURL) {
                        contained = found
                        break
                    }
                }
            }
            if let contained {
                let candidate = sessionURL.appendingPathComponent(contained)
                if VideoBase64.mp4Payload(url: candidate, sessionRoot: sessionURL) != nil {
                    clipURL = candidate
                    mediaSent.append("video")
                }
            }
        }
        let hasStill = !images.isEmpty
        // No still + no wired video upload → needs_review, do not drop the slice.
        if !ProviderWireMedia.willUploadClip(configuration: configuration)
            && !hasStill && excerpt.isEmpty && shotNote.isEmpty {
            return (nil, mediaSent)
        }
        var promptSlice = slice
        promptSlice.stills = slice.stills.filter {
            EvidenceValidator.framesOverlapSlice(
                [$0],
                slice: slice,
                shots: linked,
                sessionURL: sessionURL
            ) && !EvidenceValidator.ownedByOtherAssociatedShot($0, slice: slice, shots: linked)
        }
        promptSlice.stills = images.compactMap { ExportRel.unfollowedRelative($0, sessionRoot: sessionURL) }
        let request = SliceEvaluationRequest(
            product: manifest.productContext,
            slice: promptSlice,
            transcriptExcerpt: excerpt,
            shotNote: shotNote,
            windowContext: vault.windowContext(
                sessionId: manifest.sessionId,
                start: slice.startMedia,
                end: slice.endMedia
            ),
            imageURLs: images,
            clipURL: clipURL,
            sessionURL: sessionURL
        )
        return (request, mediaSent)
    }

    private func evaluateSlice(
        slice: SliceRecord,
        manifest: SessionManifest,
        transcript: FullTranscript,
        sessionURL: URL,
        provider: any AIProvider,
        configuration: AIProviderConfiguration
    ) async -> (SliceRecord, [TaskRecord]) {
        var slice = slice
        let linked = shotsLinked(to: slice, in: manifest)
        if let aborted = abortedForAuth(
            slice: slice,
            shots: linked,
            product: manifest.productContext,
            sessionURL: sessionURL
        ) {
            return aborted
        }
        let (candidate, mediaSent) = evidenceRequest(
            slice: slice, linked: linked, manifest: manifest, transcript: transcript,
            sessionURL: sessionURL, configuration: configuration
        )
        slice.mediaSent = mediaSent
        guard let request = candidate else {
            slice.analysisStatus = .skipped
            let skipped = AIProviderError.skippedNoSendableMedia
            AgentLog.event("eval_slice", [
                "slice": slice.sliceId,
                "status": slice.analysisStatus.rawValue,
                "media": mediaSent.joined(separator: "+")
            ])
            return (slice, reviewTasks(
                shots: linked,
                slice: slice,
                error: skipped,
                product: manifest.productContext,
                sessionURL: sessionURL
            ))
        }
        if let aborted = abortedForAuth(
            slice: slice,
            shots: linked,
            product: manifest.productContext,
            sessionURL: sessionURL
        ) {
            return aborted
        }
        let hasStill = !request.imageURLs.isEmpty
        do {
            let response = try await evaluateWithRetry(provider: provider, request: request, sliceId: slice.sliceId)
            slice.analysisStatus = .success
            AgentLog.event("eval_slice", [
                "slice": slice.sliceId,
                "status": slice.analysisStatus.rawValue,
                "media": mediaSent.joined(separator: "+"),
                "tasks": String(response.candidates.count)
            ])
            let tasks = tasks(
                from: response,
                slice: slice,
                shots: linked,
                product: manifest.productContext,
                transcript: transcript,
                sessionURL: sessionURL,
                forceReview: !ProviderWireMedia.willUploadClip(configuration: configuration) && !hasStill
            )
            return (slice, tasks)
        } catch {
            if AIProviderError.isAuthFailure(error) {
                markEvalAuthFailed()
            }
            slice.analysisStatus = .offlineFailed
            AgentLog.event("eval_slice", [
                "slice": slice.sliceId,
                "status": slice.analysisStatus.rawValue,
                "error": AIProviderError.diagnosticCode(error)
            ])
            return (slice, reviewTasks(
                shots: linked,
                slice: slice,
                error: error,
                product: manifest.productContext,
                sessionURL: sessionURL
            ))
        }
    }

    private func tasks(
        from response: CandidateEvaluationResponse,
        slice: SliceRecord,
        shots: [ShotRecord],
        product: ProductContext,
        transcript: FullTranscript,
        sessionURL: URL,
        forceReview: Bool
    ) -> [TaskRecord] {
        var out: [TaskRecord] = []
        for (index, candidate) in response.candidates.enumerated() {
            var status: TaskStatus
            switch candidate.decision {
            case .keep:
                status = candidate.confidence < MediaBudget.keepConfidenceFloor ? .needsReview : .confirmed
            case .needsReview:
                status = .needsReview
            case .drop:
                status = .dropped
            }
            if forceReview && status == .confirmed {
                status = .needsReview
            }
            if status == .dropped {
                continue
            }
            let issues = EvidenceValidator.canConfirm(
                candidate: candidate,
                slice: slice,
                transcript: transcript,
                sessionURL: sessionURL,
                shots: shots
            )
            if !issues.isEmpty && status == .confirmed {
                status = .needsReview
            }
            let cited = EvidenceValidator.existingPaths(candidate.frameReferences, sessionURL: sessionURL)
            let resolvedFrames = cited
                .filter { EvidenceValidator.framesOverlapSlice([$0], slice: slice, shots: shots, sessionURL: sessionURL) }
                .filter { !EvidenceValidator.ownedByOtherAssociatedShot($0, slice: slice, shots: shots) }
            if resolvedFrames.isEmpty, !cited.isEmpty {
                let citedOther = cited.filter {
                    EvidenceValidator.ownedByOtherAssociatedShot($0, slice: slice, shots: shots)
                }
                if citedOther.count == cited.count {
                    continue
                }
            }
            let uniqueEvidence = uniquedPaths(
                {
                    let overlappingStills: [String] = slice.stills.filter { still in
                        guard EvidenceValidator.framesOverlapSlice(
                            [still],
                            slice: slice,
                            shots: shots,
                            sessionURL: sessionURL
                        ) else { return false }
                        return !EvidenceValidator.ownedByOtherAssociatedShot(still, slice: slice, shots: shots)
                    }
                    let exportedClip: String? = slice.exportClipPath.flatMap { exported in
                        ExportRel.existingSessionFile(exported, sessionURL: sessionURL) == nil ? nil : exported
                    }
                    let clipEvidence: [String] = [exportedClip ?? slice.clipPath].compactMap { $0 }
                    let associatedShotEvidence: [String] = shots.flatMap { (shot: ShotRecord) -> [String] in
                        guard let associated = slice.associatedShotId, shot.id == associated else {
                            return [String]()
                        }
                        let exportPaths: [String] = [shot.exportPath].compactMap { $0 }
                        let combined: [String] = exportPaths + shot.stillCandidates
                        return combined.filter { path in
                            EvidenceValidator.framesOverlapSlice(
                                [path],
                                slice: slice,
                                shots: shots,
                                sessionURL: sessionURL
                            )
                        }
                    }
                    return resolvedFrames + overlappingStills + clipEvidence + associatedShotEvidence
                }(),
                sessionURL: sessionURL
            )
            var instructions = AgentInstructionTemplate.render(
                kind: candidate.kind,
                product: product
            )
            if status == .needsReview {
                let draft = candidate.agentInstructionsDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !draft.isEmpty {
                    instructions += "\(AgentInstructionTemplate.modelNotesMarker)\(PromptTemplates.wrapUntrustedInline(draft))"
                }
            }
            out.append(
                TaskRecord(
                    taskId: String(format: "TASK-%02d", out.count + 1),
                    sourceSliceId: slice.sliceId,
                    kind: candidate.kind,
                    status: status,
                    title: candidate.title.isEmpty ? "Untitled candidate \(index + 1)" : candidate.title,
                    observed: candidate.observed,
                    stated: candidate.stated,
                    inferred: candidate.inferred,
                    agentInstructions: instructions,
                    quotes: candidate.quotes.map { quote in
                        var copy = quote
                        copy.speaker = SpeakerTimeline.quoteSpeaker(quote, transcript: transcript)
                        return copy
                    },
                    evidenceMedia: uniqueEvidence,
                    confidence: candidate.confidence
                )
            )
        }
        if out.isEmpty {
            // Empty `candidates[]` is not an explicit drop. Keep a review row so a
            // transcript-only keyword slice cannot vanish (D7). All-drop with no
            // Shot still omits — those candidates were decided. All-drop with a
            // Shot becomes Shot review rows, not resurrected `drop` candidates (C5).
            if response.candidates.isEmpty || !shots.isEmpty {
                out.append(
                    contentsOf: reviewTasks(
                        shots: shots,
                        slice: slice,
                        error: AIProviderError.noKeepableCandidate,
                        product: product,
                        sessionURL: sessionURL
                    )
                )
            }
        }
        return out
    }

    /// D7: overlapping Shots that merged onto one slice each stay visible.
    private func reviewTasks(
        shots: [ShotRecord],
        slice: SliceRecord,
        error: Error?,
        product: ProductContext,
        sessionURL: URL
    ) -> [TaskRecord] {
        if shots.isEmpty {
            let err = error ?? AIProviderError.noKeepableCandidate
            return [fallbackOffline(slice: slice, error: err, product: product, sessionURL: sessionURL)]
        }
        return shots.enumerated().map { index, shot in
            var task = fallbackTask(shot: shot, slice: slice, error: error, product: product, sessionURL: sessionURL)
            task.taskId = String(format: "TASK-%02d", index + 1)
            return task
        }
    }

    private func rankedTasks(_ tasks: [TaskRecord]) -> [TaskRecord] {
        TaskRanking.selectForPack(tasks)
    }

    /// Stable unique `TASK-NN` ids without dropping or reordering by pack rank.
    private func uniquedTaskIds(_ tasks: [TaskRecord]) -> [TaskRecord] {
        tasks.enumerated().map { index, task in
            var copy = task
            copy.taskId = String(format: "TASK-%02d", index + 1)
            return copy
        }
    }

    static func reviewTitle(_ note: String, fallback: String) -> String {
        let text = note.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return fallback }
        return text.count > 100 ? String(text.prefix(99)) + "…" : text
    }

    private func fallbackTask(
        shot: ShotRecord,
        slice: SliceRecord,
        error: Error?,
        product: ProductContext,
        sessionURL: URL
    ) -> TaskRecord {
        // D7: a merge-clamped Shot still gets a review row. C5: that row
        // must not inherit this slice's clip or another moment's stills.
        let inWindow = shot.tMedia >= slice.startMedia && shot.tMedia <= slice.endMedia
        var evidence = shot.stillCandidates.filter { still in
            !inWindow || EvidenceValidator.framesOverlapSlice(
                [still],
                slice: slice,
                shots: [shot],
                sessionURL: sessionURL
            )
        }
        if let exportPath = shot.exportPath {
            evidence.append(exportPath)
        }
        if inWindow {
            if let exported = slice.exportClipPath,
               ExportRel.existingSessionFile(exported, sessionURL: sessionURL) != nil {
                evidence.append(exported)
            } else if let clip = slice.clipPath {
                evidence.append(clip)
            }
        }
        return TaskRecord(
            taskId: "TASK-SHOT",
            sourceSliceId: slice.sliceId,
            kind: .bug,
            status: .needsReview,
            title: Self.reviewTitle(shot.note, fallback: "Captured note requires review"),
            observed: "Human-captured frame at t_media \(shot.tMedia)s.",
            stated: shot.note,
            inferred: error.map { "Analysis unavailable: \($0.localizedDescription)" } ?? "Requires manual review.",
            agentInstructions: "[Requires Manual Review - API Offline] \(AgentInstructionTemplate.render(kind: .bug, product: product))",
            quotes: [],
            evidenceMedia: uniquedPaths(evidence, sessionURL: sessionURL),
            confidence: 0
        )
    }

    private func fallbackOffline(
        slice: SliceRecord,
        error: Error,
        product: ProductContext,
        sessionURL: URL
    ) -> TaskRecord {
        TaskRecord(
            taskId: "TASK-OFFLINE",
            sourceSliceId: slice.sliceId,
            kind: .unknown,
            status: .needsReview,
            title: "Unanalyzed slice \(slice.sliceId)",
            observed: "Slice \(slice.startMedia)s–\(slice.endMedia)s was not evaluated.",
            stated: "",
            inferred: error.localizedDescription,
            agentInstructions: "[Requires Manual Review - API Offline] \(AgentInstructionTemplate.render(kind: .unknown, product: product))",
            quotes: [],
            evidenceMedia: uniquedPaths(
                {
                    let overlappingStills: [String] = slice.stills.filter {
                        EvidenceValidator.framesOverlapSlice(
                            [$0],
                            slice: slice,
                            shots: [],
                            sessionURL: sessionURL
                        )
                    }
                    let exportedClip: String? = slice.exportClipPath.flatMap { exported in
                        ExportRel.existingSessionFile(exported, sessionURL: sessionURL) == nil ? nil : exported
                    }
                    let clipEvidence: [String] = [exportedClip ?? slice.clipPath].compactMap { $0 }
                    return overlappingStills + clipEvidence
                }(),
                sessionURL: sessionURL
            ),
            confidence: 0
        )
    }

    /// Shots on this slice after overlap merge: associated id, still-path
    /// overlap, or `t_media` inside the (possibly clamped) window (D7).
    private func shotsLinked(to slice: SliceRecord, in manifest: SessionManifest) -> [ShotRecord] {
        var out: [ShotRecord] = []
        var seen = Set<String>()
        func append(_ shot: ShotRecord?) {
            guard let shot, seen.insert(shot.id).inserted else { return }
            out.append(shot)
        }
        if let id = slice.associatedShotId {
            append(manifest.shots.first { $0.id == id })
        }
        for still in slice.stills {
            append(manifest.shots.first { shot in
                if shot.stillCandidates.contains(still) || shot.rawPath == still || shot.annotatedPath == still {
                    return true
                }
                if let exportPath = shot.exportPath, exportPath == still {
                    return true
                }
                guard let want = EvidenceValidator.shotStillStem(still) else { return false }
                let paths = shot.stillCandidates
                    + [shot.rawPath]
                    + [shot.annotatedPath, shot.exportPath].compactMap { $0 }
                return paths.contains { EvidenceValidator.shotStillStem($0) == want }
            })
        }
        for shot in manifest.shots where shot.tMedia >= slice.startMedia && shot.tMedia <= slice.endMedia {
            append(shot)
        }
        return out
    }

    private func uniquedPaths(_ paths: [String], sessionURL: URL) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in paths where !path.isEmpty {
            guard let contained = ExportRel.existingSessionFile(path, sessionURL: sessionURL),
                  ExportRel.isVisualEvidence(contained),
                  seen.insert(contained).inserted else { continue }
            out.append(contained)
        }
        return out
    }

    private func abortedForAuth(
        slice: SliceRecord,
        shots: [ShotRecord],
        product: ProductContext,
        sessionURL: URL
    ) -> (SliceRecord, [TaskRecord])? {
        guard evalAuthHasFailed() else { return nil }
        var slice = slice
        slice.analysisStatus = .offlineFailed
        AgentLog.event("eval_slice", [
            "slice": slice.sliceId,
            "status": slice.analysisStatus.rawValue,
            "error": "auth_skipped"
        ])
        let skipped = AIProviderError.httpStatus(
            401,
            "Skipped remaining slices after provider authentication failed."
        )
        return (slice, reviewTasks(
            shots: shots,
            slice: slice,
            error: skipped,
            product: product,
            sessionURL: sessionURL
        ))
    }

    /// One provider call, repeated while the failure is transient, the call has attempts left and the run still has
    /// retry budget. The last error is thrown unchanged, so the caller's sign-in gate and diagnostics see what they saw
    /// before. Cancellation (Finish later) ends the wait and is never retried.
    private func evaluateWithRetry(
        provider: any AIProvider,
        request: SliceEvaluationRequest,
        sliceId: String
    ) async throws -> CandidateEvaluationResponse {
        var attempt = 1
        while true {
            do {
                return try await provider.evaluate(request: request)
            } catch {
                guard attempt < retryPolicy.maxAttempts,
                      ProviderRetryPolicy.isTransient(error),
                      !Task.isCancelled,
                      takeEvalRetry() else {
                    throw error
                }
                attempt += 1
                AgentLog.event("eval_retry", [
                    "slice": sliceId,
                    "attempt": String(attempt),
                    "error": AIProviderError.diagnosticCode(error)
                ])
                try await retrySleep(retryPolicy.delay(beforeAttempt: attempt))
            }
        }
    }

    /// Spends one extra attempt from the run's budget. False when the budget is used up.
    private func takeEvalRetry() -> Bool {
        evalLock.lock()
        defer { evalLock.unlock() }
        guard evalRetriesSpent < retryPolicy.runBudget else { return false }
        evalRetriesSpent += 1
        return true
    }

    private func resetEvalAuthGate() {
        evalLock.lock()
        evalAuthFailed = false
        evalRetriesSpent = 0
        evalLock.unlock()
    }

    private func evalAuthHasFailed() -> Bool {
        evalLock.lock()
        defer { evalLock.unlock() }
        return evalAuthFailed
    }

    private func markEvalAuthFailed() {
        evalLock.lock()
        evalAuthFailed = true
        evalLock.unlock()
    }

    /// D14: a denied retry or missing key must not erase slices that already evaluated.
    func abandonEvaluate(
        manifest: inout SessionManifest,
        failedStatus: SliceAnalysisStatus,
        markOffline: Bool
    ) {
        if manifest.slices.contains(where: { !$0.serviceEvaluations.isEmpty }) {
            // A denied Retry must preserve every service's success, including
            // slices where another service failed. Never apply global ranking.
            manifest.tasks = manifest.tasks.filter { task in
                guard let id = task.serviceId else { return true }
                return manifest.slices.first { $0.sliceId == task.sourceSliceId }?
                    .serviceEvaluations.contains { $0.serviceId == id && $0.status == .success } == true
            }
            for index in manifest.slices.indices {
                for serviceIndex in manifest.slices[index].serviceEvaluations.indices {
                    if manifest.slices[index].serviceEvaluations[serviceIndex].status != .success {
                        manifest.slices[index].serviceEvaluations[serviceIndex].status = failedStatus
                        manifest.slices[index].serviceEvaluations[serviceIndex].diagnostic = "upload_not_approved"
                    }
                }
                refreshLegacyStatus(&manifest.slices[index])
            }
            manifest.complete(.evaluating)
            return
        }
        let kept = manifest.tasks.filter { task in
            manifest.slices.first { $0.sliceId == task.sourceSliceId }?.analysisStatus == .success
        }
        for index in manifest.slices.indices where manifest.slices[index].analysisStatus != .success {
            manifest.slices[index].analysisStatus = failedStatus
        }
        // D7: pin/keyword clips still in export/ must not vanish because a Shot
        // already produced a kept task (or because consent was denied on retry).
        mergeUncoveredReview(manifest: &manifest, kept: kept)
        manifest.complete(.evaluating)
        if markOffline {
            manifest.markOfflineFailed()
        }
    }

    /// Shots whose slice was dropped by the 12-window cap, and pin/keyword
    /// windows with no keepable candidate, still get a review row (D7).
    /// A Shot whose stills were clamped out of an evaluated slice is not
    /// "covered" by that slice's task list.
    private func mergeUncoveredReview(manifest: inout SessionManifest, kept: [TaskRecord]) {
        let local = localReviewTasks(manifest: manifest)
        let covered = Set(kept.map(\.sourceSliceId))
        let keptShotStems = shotStems(kept.flatMap(\.evidenceMedia))
        let extra = local.filter { task in
            if TaskRanking.isShotBacked(task) {
                return shotStems(task.evidenceMedia).isDisjoint(with: keptShotStems)
            }
            return !covered.contains(task.sourceSliceId)
        }
        manifest.tasks = rankedTasks(kept + extra)
    }

    /// `001.annotated.jpg` and `001.png` share a stem so the annotated twin
    /// is not a second D7 review row.
    private func shotStems(_ paths: [String]) -> Set<String> {
        Set(paths.compactMap { path in
            guard path.lowercased().contains("shots/") else { return nil }
            return EvidenceValidator.shotStillStem(path)
        })
    }

    private func localReviewTasks(manifest: SessionManifest) -> [TaskRecord] {
        let prefix = "[Requires Manual Review] "
        let sessionURL = vault.sessionURL(id: manifest.sessionId)
        var coveredIds = Set<String>()
        var tasks: [TaskRecord] = []
        for shot in manifest.shots {
            let slice = sliceMatching(shot, in: manifest)
            if let id = slice?.sliceId, !id.isEmpty {
                coveredIds.insert(id)
            }
            tasks.append(
                TaskRecord(
                    taskId: String(format: "TASK-%02d", tasks.count + 1),
                    sourceSliceId: slice?.sliceId ?? "slice-\(shot.id)",
                    kind: .unknown,
                    status: .needsReview,
                    title: Self.reviewTitle(shot.note, fallback: "Captured note requires review"),
                    observed: "Human-captured frame at t_media \(shot.tMedia)s.",
                    stated: shot.note,
                    inferred: "AI analysis has not completed for this evidence.",
                    agentInstructions: prefix + AgentInstructionTemplate.render(kind: .unknown, product: manifest.productContext),
                    quotes: [],
                    evidenceMedia: uniquedPaths(
                        {
                            let exportPaths: [String] = [shot.exportPath].compactMap { $0 }
                            let shotStills: [String] = shot.stillCandidates
                            let overlappingSliceStills: [String] = (slice?.stills ?? []).filter { still in
                                guard let slice else { return false }
                                guard shot.tMedia >= slice.startMedia && shot.tMedia <= slice.endMedia else {
                                    return false
                                }
                                if shot.stillCandidates.contains(still)
                                    || shot.rawPath == still
                                    || shot.annotatedPath == still
                                    || shot.exportPath == still {
                                    return true
                                }
                                guard let want = EvidenceValidator.shotStillStem(still) else {
                                    return false
                                }
                                let annotatedAndExport: [String] = [shot.annotatedPath, shot.exportPath].compactMap { $0 }
                                let paths: [String] = shot.stillCandidates + [shot.rawPath] + annotatedAndExport
                                return paths.contains { EvidenceValidator.shotStillStem($0) == want }
                            }
                            let clipEvidence: [String] = [slice?.exportClipPath, slice?.clipPath].compactMap { $0 }.filter { _ in
                                guard let slice else { return false }
                                return shot.tMedia >= slice.startMedia && shot.tMedia <= slice.endMedia
                            }
                            return exportPaths + shotStills + overlappingSliceStills + clipEvidence
                        }(),
                        sessionURL: sessionURL
                    ),
                    confidence: 0
                )
            )
        }
        let uncovered = manifest.slices.filter { slice in
            !coveredIds.contains(slice.sliceId)
                && (!slice.stills.isEmpty
                    || !(slice.clipPath ?? "").isEmpty
                    || !(slice.exportClipPath ?? "").isEmpty)
        }
        for slice in uncovered {
            tasks.append(
                TaskRecord(
                    taskId: String(format: "TASK-%02d", tasks.count + 1),
                    sourceSliceId: slice.sliceId,
                    kind: .unknown,
                    status: .needsReview,
                    title: "Marked moment · \(Int(slice.startMedia))–\(Int(slice.endMedia))s",
                    observed: "Selected recording from \(Int(slice.startMedia))s to \(Int(slice.endMedia))s.",
                    stated: "",
                    inferred: "Triggered by \(slice.trigger.rawValue). AI analysis has not completed for this evidence.",
                    agentInstructions: prefix + AgentInstructionTemplate.render(kind: .unknown, product: manifest.productContext),
                    quotes: [],
                    evidenceMedia: uniquedPaths(
                        {
                            let overlappingStills: [String] = slice.stills.filter {
                                EvidenceValidator.framesOverlapSlice(
                                    [$0],
                                    slice: slice,
                                    shots: shotsLinked(to: slice, in: manifest),
                                    sessionURL: sessionURL
                                )
                            }
                            let exportedClip: String? = slice.exportClipPath.flatMap { exported in
                                ExportRel.existingSessionFile(exported, sessionURL: sessionURL) == nil ? nil : exported
                            }
                            let clipEvidence: [String] = [exportedClip ?? slice.clipPath].compactMap { $0 }
                            return overlappingStills + clipEvidence
                        }(),
                        sessionURL: sessionURL
                    ),
                    confidence: 0
                )
            )
        }
        if tasks.isEmpty {
            return [
                TaskRecord(
                    taskId: "TASK-01",
                    sourceSliceId: manifest.slices.first?.sliceId ?? "slice-00",
                    kind: .unknown,
                    status: .needsReview,
                    title: "Session requires review",
                    observed: "No analyzed findings are available for this session.",
                    stated: "",
                    inferred: "Evaluation did not run. Local stills and clips stay on this Mac. Inspect this export folder after synthesis.",
                    agentInstructions: prefix + AgentInstructionTemplate.render(kind: .unknown, product: manifest.productContext),
                    quotes: [],
                    evidenceMedia: uniquedPaths(
                        manifest.slices.flatMap { (slice: SliceRecord) -> [String] in
                            let overlappingStills: [String] = slice.stills.filter {
                                EvidenceValidator.framesOverlapSlice(
                                    [$0],
                                    slice: slice,
                                    shots: shotsLinked(to: slice, in: manifest),
                                    sessionURL: sessionURL
                                )
                            }
                            let exportedClip: String? = slice.exportClipPath.flatMap { exported in
                                ExportRel.existingSessionFile(exported, sessionURL: sessionURL) == nil ? nil : exported
                            }
                            let clipEvidence: [String] = [exportedClip ?? slice.clipPath].compactMap { $0 }
                            return overlappingStills + clipEvidence
                        },
                        sessionURL: sessionURL
                    ),
                    confidence: 0
                )
            ]
        }
        return TaskRanking.selectForPack(tasks)
    }

    /// Match a Shot to its slice by `associated_shot_id`, then still-path
    /// overlap after an overlapping merge dropped the second shot's id (D7).
    /// Do not use `t_media` here: a capped-out Shot can sit inside another
    /// window and would be treated as covered, then vanish from extras.
    private func sliceMatching(_ shot: ShotRecord, in manifest: SessionManifest) -> SliceRecord? {
        if let match = manifest.slices.first(where: { $0.associatedShotId == shot.id }) {
            return match
        }
        return manifest.slices.first { slice in
            slice.stills.contains { still in
                if shot.stillCandidates.contains(still) || shot.rawPath == still || shot.annotatedPath == still {
                    return true
                }
                if let exportPath = shot.exportPath, exportPath == still {
                    return true
                }
                guard let want = EvidenceValidator.shotStillStem(still) else { return false }
                let paths = shot.stillCandidates
                    + [shot.rawPath]
                    + [shot.annotatedPath, shot.exportPath].compactMap { $0 }
                return paths.contains { EvidenceValidator.shotStillStem($0) == want }
            }
        }
    }
}
