import Combine
import Foundation
#if os(macOS)
import AppKit
import CoreGraphics
#endif

@MainActor
final class SessionController: ObservableObject {
    @Published var phase: PipelineStatus = .idle {
        didSet { updateSleepGuard() }
    }
    @Published var mediaElapsed: TimeInterval = 0
    @Published var wallElapsed: TimeInterval = 0
    @Published var statusLine: String = "Ready" {
        didSet { if isBusy { reportProcessingProgress(statusLine) } }
    }
    @Published private(set) var processingProgress: ProcessingProgress?
    private var pipelineProgress: ProcessingProgress?
    private enum ProgressOperation: Equatable {
        case stage(PipelineStatus)
        case speechActivity(String)
    }
    private var pipelineProgressOperation: ProgressOperation?

    var displayStatusLine: String {
        isBusy ? processingProgress?.statusLine ?? statusLine : statusLine
    }

    func reportProcessingProgress(_ message: String, fraction: Double? = nil) {
        let operation: ProgressOperation = phase == .transcribing ? .speechActivity(message) : .stage(phase)
        if var current = pipelineProgress, pipelineProgressOperation == operation {
            current.message = message
            if let fraction = ProcessingProgress.validFraction(fraction) {
                current.fraction = max(current.fraction ?? 0, fraction)
            }
            pipelineProgress = current
        } else {
            pipelineProgress = ProcessingProgress(message: message, fraction: fraction)
        }
        pipelineProgressOperation = operation
        sampleProcessingProgress()
    }

    func sampleProcessingProgress(at now: Date = Date()) {
        let speech = (phase == .transcribing || transcriber.isPreparing) ? transcriber.progressReporter.snapshot : nil
        processingProgress = (speech ?? pipelineProgress)?.refreshed(at: now)
    }
    @Published var lastError: String?
    @Published var lastSessionId: String?
    @Published var isBusy = false {
        didSet { updateSleepGuard() }
    }
    /// Keeps the Mac awake while a recording or its processing runs. Tests replace it to observe the holds.
    var sleepGuard = SleepGuard() {
        didSet {
            oldValue.update(recording: false, working: false)
            updateSleepGuard()
        }
    }
    private func updateSleepGuard() {
        sleepGuard.update(recording: isRecording, working: isBusy)
    }
    /// Free bytes on the volume holding a folder; nil when unknown. Tests replace it.
    var freeDiskBytes: @MainActor (URL) -> Int64? = { RecordingDiskBudget.freeBytes(at: $0) }
    /// One low-disk warning per recording.
    private var diskLowWarned = false
    @Published var suppressHUD = false
    @Published private(set) var startInFlight = false
    /// The run the processing panel shows: set by `runProcessor`, cleared by Close, the Done auto-clear or the next
    /// run. Read-only outside the controller; `setProcessingForTesting` is the test seam.
    @Published private(set) var processing: ProcessingStatus?
    /// The inner task of the current run (`runProcessorBody`). Finish later cancels it; the run's caller keeps its
    /// own task and finishes its cleanup as before.
    private var processingTask: Task<Void, Never>?
    private var processingTicker: Task<Void, Never>?
    private var processingHistoryTask: Task<Void, Never>?
    private var processingAutoClear: Task<Void, Never>?
    /// Tests shorten the Done auto-clear.
    var processingDoneAutoClearSeconds: TimeInterval = ProcessingStatus.doneAutoClearSeconds
    @Published private(set) var allAudioMuted = false
    @Published private(set) var microphoneMuted = false
    var isMicrophoneEffectivelyMuted: Bool { allAudioMuted || microphoneMuted }

    func toggleAllAudioMute() {
        guard phase == .recording || phase == .paused else { return }
        allAudioMuted.toggle()
        applyAudioMute()
    }

    func toggleMicrophoneMute() {
        guard phase == .recording || phase == .paused else { return }
        microphoneMuted.toggle()
        applyAudioMute()
    }

    private func applyAudioMute() {
        recorder?.setAudioMuted(all: allAudioMuted, microphone: microphoneMuted)
        shotWindow?.setMicrophoneMuted(isMicrophoneEffectivelyMuted)
        AgentLog.event("audio_mute", ["all": allAudioMuted ? "1" : "0", "mic": microphoneMuted ? "1" : "0"])
    }


    let settings: AppSettings
    let vault: SessionVault
    let transcriber: WhisperTranscriber
    let sampler = MetadataSampler()
    let privacy = PrivacyGuard()
    let clock = ClockSynchronizer()

    private var recorder: SessionRecorder?
    /// The window the current recording is limited to. Nil records the capture area.
    private var recordingWindow: CaptureWindowTarget?
    /// Display and region modes: the display pinned at Start. Shots read it; nil in window mode.
    private var recordingDisplayID: UInt32?
    private var processor: SessionProcessor?
    private var hudTimer: Timer?
    private var hudTickCount = 0
    private var metadataTimer: Timer?
    private var pinTimes: [TimeInterval] = []
    private var pinTimesSessionId: String?
    private var sessionURL: URL?
    private var manifest: SessionManifest?
    private var shotWindow: ShotNoteWindow?
    private var pausedByPrivacy = false
    private var lastMetaSignature = ""
    private var terminateRequested = false
    private let transcriptionReviewPresenter = TranscriptionReviewPresenter()
    let captureFreeze: CaptureFreeze
    #if os(macOS)
    /// True while the main window is open, minimized included. The main window's presenter connects it, so
    /// Relaunch ScrumTrace brings the window back only when it was open.
    var isMainWindowOpen: @MainActor () -> Bool = { false }
    /// Opens a new ScrumTrace with these arguments and quits this one. Tests replace it.
    var relaunchApplication: @MainActor ([String]) -> Void = { CapturePermissions.relaunchRunningApp(arguments: $0) }
    var presentAudioUploadConsent: @MainActor (NSAlert) -> Bool = { $0.runModal() == .alertFirstButtonReturn }
    #endif
    /// Tests only. Answers the upload consent question in place of the modal alert, which would block the test.
    var uploadConsentPromptForTesting: (@MainActor () -> UploadConsent)?

    /// Platform handoff seam; tests capture the destination without opening another app or sending session data.
    var openAgentExport: @MainActor (SessionVault, String, LocalCodingCLI, CodexHandoffDestination) throws -> Void = {
        vault, id, cli, destination in
        if cli == .chatGPT && destination == .app {
            try vault.openExportInCodexApp(sessionId: id)
        } else {
            try vault.openExportInLocalCLI(sessionId: id, cli: cli)
        }
    }

    var openAgentArchive: @MainActor (SessionVault, String) async throws -> Void = { vault, id in
        try await vault.openPrivateArchiveInCodexApp(sessionId: id)
    }
    private(set) var codexArchiveTask: Task<Void, Never>?

    init(settings: AppSettings, vault: SessionVault = SessionVault(), transcriber: WhisperTranscriber = WhisperTranscriber()) {
        self.settings = settings
        self.vault = vault
        self.transcriber = transcriber
        self.processor = SessionProcessor(vault: vault, transcriber: transcriber)
        // Every load this process starts, including the one at recording start, feeds the panel's expectations.
        transcriber.setModelLoadSink { [defaults = settings.processingDefaults] seconds in
            ProcessingTimingHistory.recordModelLoad(seconds: seconds, defaults: defaults)
        }
        let freeze = CaptureFreeze(sampler: sampler)
        self.captureFreeze = freeze
        privacy.freezeCapture = { freeze.freeze() }
        privacy.onTrip = { [weak self] bundle in
            Task { @MainActor in
                self?.privacyPause(bundle: bundle)
            }
        }
        privacy.onClear = { [weak self] in
            Task { @MainActor in
                self?.privacyResume()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .scrumTraceCaptureFailed,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let message = (notification.object as? String) ?? "Screen capture stopped."
            Task { @MainActor in
                self?.handleCaptureStreamFailure(message)
            }
        }
        vault.pruneAbandonedStarts()
        if let recent = vault.recentSessions(limit: 1).first {
            lastSessionId = recent.sessionId
            let lifecycle = recent.lifecycle
            if lifecycle.isUnfinished {
                let sessionURL = vault.sessionURL(id: recent.sessionId)
                // The timing file is read only when it can matter, as before.
                let facts = ArchiveFacts(
                    lastTranscriptionPassFailed: lifecycle.status == .transcribing && !lifecycle.isDone(.transcribing)
                        && PipelineTiming.load(sessionURL: sessionURL)?.whisperIncomplete == true
                )
                if lifecycle.awaitsTranscriptionRetry(facts) {
                    statusLine = "Transcription is incomplete — Retry Analysis to try again"
                } else if lifecycle.isInterrupted {
                    statusLine = "Recording was interrupted — Retry Analysis processes what was captured"
                } else if lifecycle.status == .offlineFailed {
                    let probe = SessionExportProbe.probe(sessionURL: sessionURL)
                    statusLine = lifecycle.isExportReady(ArchiveFacts(probe))
                        ? "Export is ready — AI analysis needs review; Retry Analysis to try again"
                        : "Recording needs attention — Retry Analysis to try again"
                } else {
                    statusLine = "Last session is unfinished — Retry Analysis to finish"
                }
                AgentLog.event("interrupted_session", ["status": lifecycle.status.rawValue])
                if lifecycle.isResumable(facts) {
                    interruptedSessionId = recent.sessionId
                }
            }
        }
    }

    /// The newest session when a previous process died mid-pipeline (the app was quit, killed or reinstalled while
    /// transcribing). Cleared once `resumeInterruptedSession()` has started the retry.
    private(set) var interruptedSessionId: String?

    /// Finishes the session a previous process left mid-pipeline. The app calls this once after launch, so a quit,
    /// crash or reinstall during transcription no longer leaves a recording stuck until someone finds Retry Analysis.
    /// True when a retry started.
    @discardableResult
    func resumeInterruptedSession() -> Bool {
        guard let id = interruptedSessionId else { return false }
        guard !isBusy, !isRecording, !startInFlight else {
            AgentLog.event("resume_interrupted_skipped", ["session": id, "reason": isBusy ? "busy" : "recording"])
            return false
        }
        interruptedSessionId = nil
        AgentLog.event("resume_interrupted", ["session": id])
        statusLine = "Finishing the interrupted session…"
        retryAnalysis(sessionId: id, origin: .launchResume)
        return true
    }

    var isRecording: Bool {
        phase == .recording || phase == .paused
    }

    var canChangeCaptureSettings: Bool {
        !isRecording && !isBusy && !startInFlight
    }

    /// Serialize local transfer work with capture, processing and deletion.
    func beginSessionTransfer() -> Bool {
        guard canChangeCaptureSettings else { return false }
        isBusy = true
        return true
    }

    func endSessionTransfer() {
        isBusy = false
    }

    /// The session this controller holds in memory: the one being recorded or processed, and afterwards
    /// the last one it recorded or processed (retries included), until another recording starts, another
    /// session is retried, `forgetSession(id:)` drops it, or the app relaunches. Read-only. The main window
    /// treats it as held only while recording or analysis runs; once both finish, it can be deleted.
    var activeSessionId: String? {
        manifest?.sessionId
    }

    /// The main window is deleting this session, or deleted it, so nothing may point at its folder any more. The
    /// in-memory manifest and the capture folder are dropped when they name it (in any spelling), so a later Retry
    /// Analysis cannot write the manifest back into a new folder. When the menu's last session names it, the menu moves
    /// to `newestRemaining`, the newest recording the window still lists besides it, or to none when nil: the
    /// last-session items stay usable while other recordings remain. Other sessions are left alone.
    ///
    /// While recording, analysis or a start runs it changes nothing and returns false: a Retry Analysis of the
    /// same session may have started while the folder was being removed, and a run keeps its session until it
    /// ends. The caller asks again once the controller is idle.
    @discardableResult
    func forgetSession(id: String, newestRemaining: String? = nil) -> Bool {
        guard canChangeCaptureSettings else { return false }
        func names(_ other: String?) -> Bool {
            other.map { $0.caseInsensitiveCompare(id) == .orderedSame } ?? false
        }
        if names(manifest?.sessionId) { manifest = nil }
        if names(sessionURL?.lastPathComponent) { sessionURL = nil }
        if names(lastSessionId) { lastSessionId = names(newestRemaining) ? nil : newestRemaining }
        return true
    }

    /// The recording pill. A pipeline run shows the processing panel instead; other busy work (a transfer, a speaker
    /// update, a Codex archive copy) keeps the pill with its status line.
    var hudShouldShow: Bool {
        (isRecording || startInFlight || (isBusy && processing?.isRunning != true)) && !suppressHUD
    }

    // MARK: Processing panel

    /// The processing panel, in the main window and floating next to where the HUD goes. A finished, failed or
    /// deferred status stays until Close, the Done auto-clear or the next run, but steps aside while other busy
    /// work shows the pill.
    var processingPanelShouldShow: Bool {
        guard let processing else { return false }
        if isBusy && !processing.isRunning { return false }
        return !suppressHUD
    }

    /// Finish later works while a run is before packaging.
    var canFinishLater: Bool {
        processing?.canFinishLater == true && processingTask != nil
    }

    /// Finish later: stops waiting on the current run at its next stage boundary, so Start recording comes back.
    /// The recording keeps its manifest status and is resumable from Recordings, the menu and the next launch. A
    /// speech model still loading keeps loading in the background for the next run.
    func finishLater() {
        guard let status = processing, status.canFinishLater, let task = processingTask else { return }
        AgentLog.event("processing_defer", [
            "session": status.sessionId,
            "stage": status.current?.rawValue ?? "",
            "elapsed": String(Int(status.totalElapsed))
        ])
        task.cancel()
    }

    /// The panel's Retry: the same Retry analysis as the menu, from the panel.
    func retryFromProcessingPanel() {
        guard let status = processing, status.outcome.needsRetry else { return }
        AgentLog.event("panel_retry", ["session": status.sessionId])
        retryAnalysis(sessionId: status.sessionId)
    }

    /// The panel's Close, for a run that has ended.
    func dismissProcessing() {
        guard let status = processing, !status.isRunning else { return }
        AgentLog.event("panel_close", ["session": status.sessionId])
        processingAutoClear?.cancel()
        processingAutoClear = nil
        processing = nil
    }

    private func beginProcessing(sessionId: String, origin: ProcessingOrigin, manifest: SessionManifest?) {
        processingTicker?.cancel()
        processingHistoryTask?.cancel()
        processingAutoClear?.cancel()
        processingAutoClear = nil
        let status = ProcessingStatus(
            sessionId: sessionId,
            recordedAt: manifest?.createdAt,
            mediaSeconds: manifest?.duration.mediaSeconds ?? 0,
            origin: origin
        )
        processing = status
        AgentLog.event("processing_stage", [
            "session": sessionId,
            "stage": ProcessingStage.resuming.rawValue,
            "origin": origin.rawValue
        ])
        let runID = status.runID
        processingTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, var current = self.processing, current.runID == runID, current.isRunning else { return }
                current.now = Date()
                self.processing = current
            }
        }
        // Earlier runs' timing files and model loads: decoded off the main actor and merged when ready.
        let vault = self.vault
        let defaults = settings.processingDefaults
        processingHistoryTask = Task.detached(priority: .utility) { [weak self] in
            let history = ProcessingTimingHistory.load(vault: vault, defaults: defaults)
            await MainActor.run {
                guard let self, var current = self.processing, current.runID == runID else { return }
                current.history = history
                self.processing = current
            }
        }
    }

    private func applyProcessingEvent(_ event: ProcessingEvent) {
        guard var status = processing, status.isRunning else { return }
        let now = Date()
        switch event {
        case .stage(let stage):
            let transition = status.enter(stage, at: now)
            if transition.entered {
                var fields = ["session": status.sessionId, "stage": stage.rawValue]
                if let previous = transition.previous {
                    fields["prev"] = previous.rawValue
                    fields["prev_seconds"] = String(Int(transition.previousSeconds ?? 0))
                }
                AgentLog.event("processing_stage", fields)
            }
        case let .skipped(stage, reason):
            status.skip(stage, reason: reason, at: now)
            AgentLog.event("processing_skip", ["session": status.sessionId, "stage": stage.rawValue, "reason": reason])
        case .progress(let value):
            status.update(progress: value)
        }
        processing = status
    }

    private func finishProcessing(_ outcome: ProcessingOutcome, sessionId: String) {
        processingTicker?.cancel()
        processingTicker = nil
        guard var status = processing, status.sessionId == sessionId, status.isRunning else { return }
        let now = Date()
        let open = status.current
        status.finish(outcome, at: now)
        processing = status
        if case .done = outcome {
            var fields = ["session": sessionId, "stage": ProcessingStage.done.rawValue]
            if let open {
                fields["prev"] = open.rawValue
                fields["prev_seconds"] = String(Int(status.record(for: open)?.elapsed(at: now) ?? 0))
            }
            AgentLog.event("processing_stage", fields)
            let runID = status.runID
            let delay = processingDoneAutoClearSeconds
            processingAutoClear = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                guard !Task.isCancelled, let self, self.processing?.runID == runID else { return }
                self.processing = nil
            }
        }
    }

    func startRecording() {
        startRecording(product: settings.productContext)
    }

    func startRecording(product: ProductContext, window: CaptureWindowTarget? = nil) {
        guard !isRecording, !isBusy, !startInFlight else {
            AgentLog.event("start_ignored", [
                "recording": isRecording ? "1" : "0",
                "busy": isBusy ? "1" : "0",
                "inflight": startInFlight ? "1" : "0",
            ])
            return
        }
        #if os(macOS)
        // Do not open System Settings or call ScreenCaptureKit here. Those
        // both look like "the app is asking again" when the user already
        // flipped a ScrumTrace row that belongs to a different binary.
        let readiness = CapturePermissions.readiness(requireMicrophone: settings.includeMicrophone)
        if !readiness.allowsStart {
            lastError = readiness.userMessage
            statusLine = readiness.menuLabel
            AgentLog.event("start_blocked", ["reason": CapturePermissions.readinessLabel()])
            return
        }
        #endif
        startInFlight = true
        captureFreeze.markStartInFlight(true)
        statusLine = "Starting capture…"
        AgentLog.event("start_requested", [:])
        Task { await startRecordingAsync(product: product, window: window) }
    }

    func stopRecording() {
        AgentLog.event("stop_clicked", [
            "session": manifest?.sessionId ?? "",
            "recording": isRecording ? "1" : "0",
            "busy": isBusy ? "1" : "0",
            "inflight": startInFlight ? "1" : "0"
        ])
        // Freeze before the unstructured Task hop so HUD/menu Stop cannot
        // leave a window where SCStream still appends (C1).
        recorder?.freezeWriters()
        sampler.isSuspended = true
        NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
        Task { await stopRecordingAsync() }
    }

    /// SCStream died. Freeze already happened on the writer queue. Finish the
    /// session through Stop so Whisper still runs on whatever was captured.
    private func handleCaptureStreamFailure(_ message: String) {
        guard isRecording else { return }
        lastError = message
        statusLine = "Capture ended: \(message)"
        AgentLog.event("capture_stream_failed", ["error": AgentLog.sanitize(message)])
        stopRecording()
    }

    func togglePause() {
        guard isRecording else { return }
        // Follow the writer, not `phase`. Privacy freeze pauses the recorder
        // before MainActor sets `.paused`; Opt+⌘P must not take the Pause
        // branch and clear `pausedByPrivacy` (C1).
        if captureState == .paused {
            if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil {
                statusLine = "Still auto-paused for a password manager"
                AgentLog.event("resume_blocked", ["reason": "privacy"])
                return
            }
            if !unpauseCaptureIfPrivacyClear() {
                statusLine = "Still auto-paused for a password manager"
                AgentLog.event("resume_blocked", ["reason": "privacy"])
                return
            }
            pausedByPrivacy = false
            phase = .recording
            statusLine = "Recording"
            AgentLog.event("resume_ok", ["source": "toggle"])
            log(.resume, [:])
            persistLivePipelineStatus()
            NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.recording)
            kickMetadataSample()
        } else {
            pausedByPrivacy = false
            recorder?.setPaused(true)
            sampler.isSuspended = true
            phase = .paused
            statusLine = "Paused — nothing is written"
            AgentLog.event("pause_ok", [
                "source": "toggle",
                "t_media": String(clock.currentMediaSeconds())
            ])
            log(.pause, [:])
            persistLivePipelineStatus()
            NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
        }
    }

    func pin() {
        if !isRecording {
            AgentLog.event("pin_ignored", ["reason": "not_recording"])
        }
        guard isRecording else { return }
        guard captureState.allowsNewCapture else {
            AgentLog.event("pin_ignored", ["reason": "paused"])
            return
        }
        let media = clock.currentMediaSeconds()
        pinTimes.append(media)
        pinTimesSessionId = manifest?.sessionId
        AgentLog.event("pin_ok", ["t_media": String(format: "%.2f", media)])
        log(.pin, ["t_media": String(format: "%.2f", media)])
        statusLine = "Pinned \(Self.clock(media))"
        flashStatus()
    }

    var captureState: CaptureSessionState {
        // Privacy freeze can pause the recorder on a background queue before
        // MainActor updates `phase`. Shot/Pin/Hold-to-Talk must follow the writer.
        if recorder?.isPaused == true {
            return .paused
        }
        return phase == .paused ? .paused : (phase == .recording ? .recording : .paused)
    }

    var canResumeFromPause: Bool {
        phase == .paused
            && !privacy.isCurrentlyTripped
            && privacy.currentCredentialApp() == nil
    }

    func openShot() {
        if !isRecording {
            AgentLog.event("shot_ignored", ["reason": "not_recording"])
        }
        guard isRecording else { return }
        guard captureState.allowsNewCapture else {
            statusLine = "Paused — Shot is disabled"
            AgentLog.event("shot_ignored", ["reason": "paused"])
            return
        }
        AgentLog.event("shot_begin", ["session": manifest?.sessionId ?? ""])
        Task { await captureShot() }
    }

    func retryAnalysis() {
        guard let id = lastSessionId ?? manifest?.sessionId else {
            AgentLog.event("retry_ignored", ["reason": "no_session"])
            return
        }
        retryAnalysis(sessionId: id)
    }

    func retryAnalysis(sessionId: String) {
        retryAnalysis(sessionId: sessionId, origin: .retry)
    }

    private func retryAnalysis(sessionId: String, origin: ProcessingOrigin) {
        if (try? vault.loadManifest(id: sessionId).importOrigin?.kind) == .imported {
            statusLine = "Use Analyze a copy in Recordings to preserve the imported results."
            return
        }
        guard !isBusy, !isRecording, !startInFlight else {
            statusLine = isBusy ? "Already processing a session" : "Stop recording before retry"
            AgentLog.event("retry_ignored", [
                "reason": isBusy ? "busy" : "recording",
                "session": sessionId
            ])
            return
        }
        guard AgentLog.setSessionContext(sessionId) else {
            statusLine = "Could not bind retry diagnostics to this session"
            AgentLog.event("retry_ignored", ["reason": "session_context"])
            return
        }
        isBusy = true
        AgentLog.event("retry_begin", ["session": sessionId])
        let retry = RetryOrigin(lastSessionId: lastSessionId)
        lastSessionId = sessionId
        Task { await runProcessor(sessionId: sessionId, origin: origin, retry: retry) }
    }

    func regenerateLocalExport(sessionId: String) {
        if (try? vault.loadManifest(id: sessionId).importOrigin?.kind) == .imported {
            statusLine = "Use Analyze a copy in Recordings to preserve the imported results."
            return
        }
        guard !isBusy, !isRecording, !startInFlight else {
            statusLine = isBusy ? "Already processing a session" : "Stop recording before regenerating the local export"
            return
        }
        guard AgentLog.setSessionContext(sessionId) else {
            statusLine = "Could not bind retry diagnostics to this session"
            return
        }
        isBusy = true
        statusLine = "Regenerating local export without transcription or provider calls…"
        AgentLog.event("local_export_begin", ["session": sessionId])
        let retry = RetryOrigin(lastSessionId: lastSessionId)
        lastSessionId = sessionId
        Task { await runProcessor(sessionId: sessionId, origin: .localExport, retry: retry, localOnly: true) }
    }

    /// A Retry Analysis run, with the last session the controller named before the retry started.
    private struct RetryOrigin {
        let lastSessionId: String?
    }

    /// This is intentionally separate from Retry Analysis: it runs only the
    /// checked speech profiles against the already-recorded canonical audio and
    /// never replaces the current transcript without a later explicit choice.
    func compareTranscriptions(sessionId: String) {
        guard canChangeCaptureSettings, let processor else {
            statusLine = "Wait for recording or processing to finish."
            return
        }
        let configurations = settings.transcriptionServiceConfigurations(includedOnly: true)
        guard !configurations.isEmpty else {
            statusLine = "Choose one or more transcription services in Settings → Speech."
            return
        }
        let cloud = configurations.filter { $0.service.backend.requiresCredential }
        guard cloud.isEmpty || requestAudioUploadConsent(sessionId: sessionId, services: cloud) else {
            statusLine = "Transcription comparison kept local; audio was not uploaded."
            return
        }
        isBusy = true; lastSessionId = sessionId; statusLine = "Comparing transcriptions serially…"
        Task {
            do {
                let runs = try await processor.compareTranscriptions(sessionId: sessionId, configurations: configurations)
                let succeeded = runs.filter { $0.status == .succeeded }.count
                statusLine = "Saved \(succeeded) of \(runs.count) transcription comparison results."
                AgentLog.event("transcription_compare_ok", ["session": sessionId, "runs": String(runs.count), "succeeded": String(succeeded)])
                // Selection itself invalidates outputs, so it must not be
                // rejected by the busy guard left by the comparison task.
                isBusy = false
                presentPrimaryTranscriptionPicker(sessionId: sessionId, runs: runs)
            } catch {
                statusLine = error.localizedDescription; lastError = error.localizedDescription
                AgentLog.event("transcription_compare_fail", ["session": sessionId, "error": AgentLog.sanitize(error.localizedDescription)])
            }
            isBusy = false
        }
    }

    func selectPrimaryTranscription(sessionId: String, runID: String) {
        guard canChangeCaptureSettings, let processor else { statusLine = "Wait for recording or processing to finish."; return }
        do {
            _ = try processor.selectPrimaryTranscription(sessionId: sessionId, runID: runID)
            lastSessionId = sessionId
            statusLine = "Selected transcript is now primary. Re-run analysis to generate results for it."
        } catch { statusLine = error.localizedDescription; lastError = error.localizedDescription }
        // A partial promotion can also invalidate earlier results. Retry must
        // never merge the previous completion back into this recording.
        if manifest?.sessionId == sessionId {
            manifest = try? vault.loadManifest(id: sessionId)
        }
    }

    private func requestAudioUploadConsent(sessionId: String, services: [TranscriptionServiceConfiguration]) -> Bool {
        #if os(macOS)
        let duration = (try? vault.loadManifest(id: sessionId))?.duration.mediaSeconds ?? 0
        let durationText: String
        if let seconds = Int(exactly: duration.rounded(.up)), seconds > 0 {
            durationText = "about \(seconds) seconds"
        } else {
            durationText = "duration unknown"
        }
        let sessionURL = vault.sessionURL(id: sessionId)
        let audioSources = TranscriptionComparisonRunner.uploadDescription(sessionURL: sessionURL)
        let rows = services.map { "• \($0.service.name)\n  \($0.service.endpoint)\n  Model: \($0.service.model)" }.joined(separator: "\n")
        let alert = NSAlert()
        alert.messageText = "Send meeting audio to transcription services?"
        alert.informativeText = """
        The selected cloud services receive only this captured audio (\(durationText)), serially: \(audioSources). This is audio upload, separate from AI-analysis consent.

        \(rows)

        The archive master movie and all other archive data stay on this Mac. When system audio is in the movie, ScrumTrace extracts a private audio-only M4A locally; the movie itself is never uploaded. Saved API keys and comparison checkboxes are not consent. Temporary upload copies are removed after each request.
        """
        alert.addButton(withTitle: "Approve audio upload")
        alert.addButton(withTitle: "Cancel")
        let approved = presentAudioUploadConsent(alert)
        AgentLog.event("transcription_audio_consent", ["approved": approved ? "1" : "0", "destinations": String(services.count)])
        return approved
        #else
        return false
        #endif
    }

    private func presentPrimaryTranscriptionPicker(sessionId: String, runs: [TranscriptionRun]) {
        #if os(macOS)
        let successful = runs.filter { $0.status == .succeeded }
        guard !successful.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Transcription comparison complete"
        alert.informativeText = transcriptionReviewText(sessionId: sessionId, runs: successful) + "\n\nChoose a timestamped result to make it primary. Existing results stay in the private archive."
        for run in successful {
            alert.addButton(withTitle: "Use \(run.configuration.name) · \(run.resolvedModel ?? run.configuration.requestedModel)")
        }
        alert.addButton(withTitle: "Keep current transcript")
        let choice = Int(alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
        guard successful.indices.contains(choice) else { return }
        selectPrimaryTranscription(sessionId: sessionId, runID: successful[choice].id)
        #endif
    }

    /// Reopens private comparison evidence without starting a new request.
    /// It deliberately renders a compact preview only; archive run files never
    /// enter export/ until a timestamped choice is promoted and reprocessed.
    func reviewTranscriptions(sessionId: String) {
        #if os(macOS)
        guard canChangeCaptureSettings else { statusLine = "Wait for recording or analysis to finish."; return }
        transcriptionReviewPresenter.show(controller: self, sessionID: sessionId)
        #endif
    }

    private func transcriptionReviewText(sessionId: String, runs: [TranscriptionRun]) -> String {
        let sessionURL = vault.sessionURL(id: sessionId)
        return runs.map { run in
            let transcript = TranscriptionRunStore.loadTranscript(id: run.id, sessionURL: sessionURL)
            let timestamps = transcript?.hasTimedSegments == true ? "timestamps: available" : "timestamps: unavailable (cannot promote)"
            let input = run.inputs.map { "\($0.source) · \($0.transform) · \($0.bytes) bytes" }.joined(separator: "; ")
            let allText = TranscriptionReviewText.fullText(transcript)
            let preview = allText.prefix(280)
            return "\(run.configuration.name) · requested \(run.configuration.requestedModel)\nstatus: \(run.status.rawValue) · duration: \(Int(run.processingSeconds ?? 0))s · \(timestamps)\naudio: \(input)\n\(preview)"
        }.joined(separator: "\n\n")
    }

    func updateSpeakers(sessionId: String, names: [String: String]? = nil, assignments: [Int: String] = [:], reanalyze: Bool = false) async throws -> FullTranscript {
        guard canChangeCaptureSettings, let processor else {
            throw SettingsValidationError("Wait for recording or analysis to finish.")
        }
        let previousPhase = phase
        isBusy = true
        lastSessionId = sessionId
        defer { isBusy = false; phase = previousPhase }
        do {
            let transcript = try await processor.updateSpeakers(sessionId: sessionId, names: names, assignments: assignments, reanalyze: reanalyze) { [weak self] phase, message in
                self?.phase = phase
                self?.statusLine = message
            }
            statusLine = "Speaker review saved locally; export updated"
            return transcript
        } catch {
            statusLine = "Could not finish updating the speaker export"
            throw error
        }
    }

    func revealLast() {
        if let id = lastSessionId ?? manifest?.sessionId {
            vault.revealInFinder(sessionId: id)
        }
    }

    func openInClaude(sessionId: String? = nil) {
        openInLocalCLI(.claude, sessionId: sessionId)
    }

    func openInChatGPT(sessionId: String? = nil) {
        openInLocalCLI(.chatGPT, sessionId: sessionId)
    }

    /// Every entry point uses the same archive/name dialog and shared desktop project. Serialize the
    /// potentially multi-GB copy with recording, processing, transfers and deletion.
    @discardableResult
    func openPrivateArchiveInCodex(sessionId: String? = nil) -> Task<Void, Never>? {
        guard let id = sessionId ?? lastSessionId ?? manifest?.sessionId else {
            statusLine = LocalCodingCLI.chatGPT.noSessionStatus
            return nil
        }
        guard beginSessionTransfer() else {
            statusLine = "Finish recording or processing before opening the archive in Codex."
            return nil
        }
        statusLine = "Preparing archive for Codex…"
        let task = Task { [self] in
            defer {
                endSessionTransfer()
                codexArchiveTask = nil
            }
            do {
                try await openAgentArchive(vault, id)
                statusLine = "Opened archive in Codex"
                AgentLog.event("codex_private_archive_handoff", ["session": id])
            } catch let error as ClaudeCLIHandoffError {
                statusLine = error.localizedDescription
                if error != .handoffCancelled {
                    AgentLog.event("codex_private_archive_handoff_fail", ["session": id, "reason": error.logReason])
                }
            } catch {
                statusLine = ClaudeCLIHandoffError.codexWorkspaceFailed.localizedDescription
                AgentLog.event("codex_private_archive_handoff_fail", ["session": id,
                    "reason": ClaudeCLIHandoffError.codexWorkspaceFailed.logReason])
            }
        }
        codexArchiveTask = task
        return task
    }

    func openInLocalCLI(_ cli: LocalCodingCLI, sessionId: String? = nil) {
        guard codexArchiveTask == nil else {
            statusLine = "Wait for the Codex archive copy to finish."
            return
        }
        guard let id = sessionId ?? lastSessionId ?? manifest?.sessionId else {
            statusLine = cli.noSessionStatus
            AgentLog.event(cli.logFail, ["reason": "no_session"])
            return
        }
        let destination: CodexHandoffDestination = cli == .chatGPT ? settings.codexHandoffDestination : .terminal
        do {
            try openAgentExport(vault, id, cli, destination)
            statusLine = cli.successStatus
            AgentLog.event(cli.logSuccess, ["session": id, "destination": destination.rawValue])
        } catch let error as ClaudeCLIHandoffError {
            statusLine = error.localizedDescription
            if error == .handoffCancelled { return }
            AgentLog.event(cli.logFail, [
                "session": id,
                "destination": destination.rawValue,
                "reason": error.logReason
            ])
        } catch {
            statusLine = ClaudeCLIHandoffError.launchFailed.localizedDescription
            AgentLog.event(cli.logFail, [
                "session": id,
                "reason": ClaudeCLIHandoffError.launchFailed.logReason
            ])
        }
    }

    /// Opt+⌘P already froze writers on the Carbon thread. Do not treat that
    /// freeze as Resume (`captureState` follows `recorder.isPaused`).
    func applyHotkeyPause(didFreezeWriters: Bool) {
        if startInFlight && !isRecording {
            captureFreeze.holdPauseThroughStart()
            sampler.isSuspended = true
            AgentLog.event("pause_ok", [
                "source": "hotkey_hold_start",
                "t_media": String(clock.currentMediaSeconds())
            ])
            return
        }
        guard isRecording else { return }
        if didFreezeWriters {
            pausedByPrivacy = false
            sampler.isSuspended = true
            phase = .paused
            statusLine = "Paused — nothing is written"
            AgentLog.event("pause_ok", [
                "source": "hotkey",
                "t_media": String(clock.currentMediaSeconds())
            ])
            log(.pause, ["source": "hotkey"])
            persistLivePipelineStatus()
            return
        }
        togglePause()
    }

    /// Process is quitting: freeze capture. Do not start Whisper/AI on a dying process.
    func haltCaptureForTermination() {
        terminateRequested = true
        AgentLog.event("halt", ["recording": isRecording ? "1" : "0", "inflight": startInFlight ? "1" : "0"])
        if !isRecording {
            // Start is awaiting Screen Recording permission / startCapture.
            // Freeze the attached recorder so writers cannot outlive Quit.
            if startInFlight {
                captureFreeze.freeze()
                privacy.stop()
            }
            return
        }
        privacy.stop()
        sampler.isSuspended = true
        hudTimer?.invalidate()
        hudTimer = nil
        metadataTimer?.invalidate()
        metadataTimer = nil
        recorder?.freezeWriters()
        do {
            try recorder?.persistCaptureLayout()
        } catch {
            lastError = error.localizedDescription
        }
        NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
        NotificationCenter.default.post(name: .scrumTraceSessionEnding, object: nil)
        // Written before the movie closes: if the process is killed during the wait below, the manifest says what a
        // crash would have left.
        persistInterruptedCapture(captureClosed: false)
        let rec = recorder
        recorder = nil
        captureFreeze.attach(nil)
        phase = .idle
        isBusy = false
        statusLine = "Stopped"
        // Close the movie/WAV before the process is killed. Do not start Whisper/AI.
        let lock = DispatchSemaphore(value: 0)
        let stopBox = HaltStopBox()
        Task.detached {
            do {
                try await rec?.stop()
            } catch {
                stopBox.message = error.localizedDescription
            }
            lock.signal()
        }
        let waitResult = lock.wait(timeout: .now() + 5)
        if let message = stopBox.message {
            lastError = message
            AgentLog.event("halt_stop_fail", ["error": AgentLog.sanitize(message)])
            log(.error, ["reason": "quit-stop", "error": message])
        } else if waitResult == .timedOut {
            lastError = "Quit wait for movie close timed out."
            AgentLog.event("halt_stop_timeout", [:])
            log(.error, ["reason": "quit-stop-timeout"])
        } else {
            AgentLog.event("halt_stop_ok", [:])
            // The movie and WAV are closed: the next launch finishes this recording on its own.
            persistInterruptedCapture(captureClosed: true)
        }
        if let sessionId = manifest?.sessionId {
            AgentLog.clearSessionContext(matching: sessionId)
        }
        AgentLog.setRecording(false, sessionId: nil)
    }

    /// The manifest status a Quit leaves on the recording it interrupted. Once the movie and WAV have closed, the
    /// archive is complete and only processing is missing, which is what a normal Stop writes: the next launch
    /// finishes it without a click. If the close failed or timed out, the recording is in the state a crash leaves and
    /// stays a manual Retry Analysis. Never `.idle`, which reads as "nothing to do" and hid the recording from the
    /// launch resume, the Unfinished filter and Needs attention. The one exception is a Quit that landed before
    /// anything was captured (during Start): that stays `.idle`, the only state the abandoned-start prune removes, so
    /// an empty folder is not listed as an interrupted recording or processed for nothing.
    static func pipelineStatusAfterQuit(captureClosed: Bool, hasMedia: Bool) -> PipelineStatus {
        var lifecycle = SessionLifecycle.new
        lifecycle.recordQuit(hasMedia: hasMedia, captureClosed: captureClosed)
        return lifecycle.status
    }

    private func persistInterruptedCapture(captureClosed: Bool) {
        guard var local = manifest else { return }
        local.duration = DurationPair(
            wallSeconds: clock.currentWallSeconds(),
            mediaSeconds: clock.currentMediaSeconds()
        )
        local.pauses = clock.snapshotPauses()
        local.recordQuit(
            hasMedia: local.duration.mediaSeconds > 0,
            captureClosed: captureClosed
        )
        do {
            try vault.write(manifest: &local)
        } catch {
            lastError = error.localizedDescription
        }
        manifest = local
        if !captureClosed {
            log(.stop, ["reason": "quit"])
        }
    }

    private func startRecordingAsync(product: ProductContext, window: CaptureWindowTarget?) async {
        defer { startInFlight = false }
        defer { captureFreeze.markStartInFlight(false) }
        guard !isRecording, !isBusy else {
            AgentLog.event("start_aborted", [
                "recording": isRecording ? "1" : "0",
                "busy": isBusy ? "1" : "0"
            ])
            return
        }
        lastError = nil
        var abandonedId: String?
        do {
            // Before any folder is created: a recording that cannot fit must not leave an abandoned session behind.
            let freeAtStart = freeDiskBytes(vault.rootURL)
            if let refusal = RecordingDiskBudget.startRefusal(freeBytes: freeAtStart) {
                AgentLog.event("start_disk_low", ["free_mb": String((freeAtStart ?? 0) / 1_000_000)])
                throw SessionRecorderError.writerFailed(refusal)
            }
            diskLowWarned = false
            let created = try vault.createSession(product: product)
            abandonedId = created.manifest.sessionId
            guard AgentLog.setSessionContext(created.manifest.sessionId) else {
                throw SessionRecorderError.writerFailed(
                    "Could not bind diagnostics to the new session."
                )
            }
            sessionURL = created.url
            var createdManifest = created.manifest
            createdManifest.captureEnvironment = .current()
            createdManifest.includeFullTranscriptInZip = settings.includeFullTranscriptInZip
            try vault.write(manifest: &createdManifest)
            manifest = createdManifest
            lastMetaSignature = ""
            pausedByPrivacy = false
            allAudioMuted = false
            microphoneMuted = false
            clock.reset()
            // Do not touch Accessibility on Record. Silent AX checks belong
            // in MetadataSampler.readFrontmost. prompt:true lives only on
            // the Settings button. Screen Recording is preflighted above.
            let recorder = SessionRecorder(sessionURL: created.url, clock: clock)
            // Window mode samples titles and URLs only while the recorded app is in front. Set before the
            // first sample of this session; nil lifts the limit left by an earlier window recording.
            sampler.restrictedProcessID = window.map { pid_t($0.processID) }
            recordingWindow = window
            // Display and region modes: pin the one display now, before privacy and the recorder start, so
            // titles and URLs are sampled only from windows on it and the recorder can only land on it.
            let pinnedDisplayID: UInt32? = window == nil
                ? CaptureDisplayResolver.pinnedDisplayID(for: settings.captureArea, mainID: UInt32(CGMainDisplayID()))
                : nil
            sampler.restrictedDisplayID = pinnedDisplayID
            recordingDisplayID = pinnedDisplayID
            captureFreeze.attach(recorder)
            // Tick before startCapture: a credential app during the permission
            // sheet must freeze writers, not wait until start() returns (C1).
            privacy.start()
            statusLine = "Starting ScreenCaptureKit…"
            let pauseGate: @Sendable () -> Bool = { [privacy, captureFreeze] in
                privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil || captureFreeze.isHeldThroughStart
            }
            // Lock before startCapture so a crash mid-start is visible to the
            // LaunchAgent (CL-05). Keep it through Whisper so a rebuild cannot
            // pkill during finishWriting or processing.
            AgentLog.setRecording(true, sessionId: created.manifest.sessionId)
            // Await (do not Task.detached.value from MainActor). A detached
            // wrapper that MainActor waits on deadlocks if SCKit hops to main.
            try await recorder.start(
                shouldPauseCapture: pauseGate,
                captureArea: settings.captureArea,
                captureWindow: window,
                pinnedDisplayID: pinnedDisplayID,
                showCursor: settings.showCursor,
                includeMicrophone: settings.includeMicrophone
            )
            abandonedId = nil
            self.recorder = recorder
            lastSessionId = created.manifest.sessionId
            let captureSize = recorder.configuredCaptureSize
            AgentLog.event("start_ok", [
                "session": created.manifest.sessionId,
                "area": window != nil ? "window" : (settings.captureArea.isEntireDisplay ? "display" : "region"),
                "display": window != nil ? "window" : String(recorder.recordedDisplayID ?? 0),
                "width": String(captureSize?.width ?? 0),
                "height": String(captureSize?.height ?? 0)
            ])
            pinTimes = []
            pinTimesSessionId = created.manifest.sessionId
            // Quit may have frozen writers while start() was still awaiting.
            // Do not unpause, and finish through halt instead of the privacy timer.
            if terminateRequested {
                phase = .paused
                haltCaptureForTermination()
                return
            }
            if let writeFail = recorder.audioWriteFailure {
                lastError = writeFail
                phase = .recording
                statusLine = writeFail
                AgentLog.event("start_audio_write_fail", ["error": AgentLog.sanitize(writeFail)])
                stopRecording()
                return
            }
            if captureFreeze.consumeHoldThroughStart() {
                recorder.setPaused(true)
                sampler.isSuspended = true
                pausedByPrivacy = false
                phase = .paused
                statusLine = "Paused — nothing is written"
                log(.pause, ["source": "hotkey"])
                persistLivePipelineStatus()
                NotificationCenter.default.post(
                    name: .scrumTraceCaptureGate,
                    object: CaptureSessionState.paused
                )
            } else if let bundle = privacy.currentCredentialApp() {
                recorder.setPaused(true)
                sampler.isSuspended = true
                pausedByPrivacy = true
                phase = .paused
                statusLine = "Auto-paused for \(bundle)"
                log(.privacyPause, ["bundle": bundle])
                NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
            } else {
                if recorder.isPaused {
                    recorder.setPaused(false)
                }
                // CaptureFreeze can land between currentCredentialApp() == nil
                // and this unpause. Do not unsuspend metadata from `phase`
                // alone — that would clear a freeze that just posted (C1).
                if unpauseCaptureIfPrivacyClear() {
                    phase = .recording
                    if let window {
                        statusLine = "Recording \(window.summary)"
                    } else {
                        statusLine = settings.captureArea.targetsMainDisplay
                            ? "Recording"
                            : "Recording \(settings.captureArea.summary)"
                    }
                    NotificationCenter.default.post(
                        name: .scrumTraceCaptureGate,
                        object: CaptureSessionState.recording
                    )
                } else {
                    pausedByPrivacy = true
                    phase = .paused
                    let bundle = privacy.currentCredentialApp() ?? "a password manager"
                    statusLine = "Auto-paused for \(bundle)"
                    log(.privacyPause, ["bundle": bundle])
                    NotificationCenter.default.post(
                        name: .scrumTraceCaptureGate,
                        object: CaptureSessionState.paused
                    )
                }
            }
            if var local = manifest {
                if let capture = CapturePhase(phase) {
                    local.recordCapture(capture)
                }
                do {
                    try vault.write(manifest: &local)
                } catch {
                    lastError = error.localizedDescription
                }
                manifest = local
            }
            startTimer()
            log(.start, [:])
            let transcriber = self.transcriber
            let target = settings.localSpeechTarget
            Task.detached {
                do {
                    try await transcriber.prepare(target: target)
                } catch {
                    let message = error.localizedDescription
                    await MainActor.run { [weak self] in
                        self?.lastError = message
                    }
                }
            }
        } catch {
            privacy.stop()
            captureFreeze.attach(nil)
            clock.reset()
            if let id = abandonedId {
                if manifest?.sessionId == id {
                    manifest = nil
                }
                if sessionURL?.lastPathComponent == id {
                    sessionURL = nil
                }
                vault.removeAbandonedSession(id: id)
                AgentLog.clearSessionContext(matching: id)
            }
            lastError = error.localizedDescription
            statusLine = error.localizedDescription
            AgentLog.setRecording(false, sessionId: nil)
            AgentLog.event("start_fail", ["error": AgentLog.sanitize(error.localizedDescription)])
            #if os(macOS)
            Self.presentStartFailureAlert(error.localizedDescription)
            #endif
        }
    }

    private func stopRecordingAsync() async {
        guard isRecording else {
            AgentLog.event("stop_ignored", ["reason": "not_recording"])
            return
        }
        isBusy = true
        statusLine = "Stopping capture"
        AgentLog.event("stop_requested", ["session": manifest?.sessionId ?? ""])
        privacy.stop()
        sampler.isSuspended = true
        // Freeze writers immediately without resuming a paused session (C1).
        recorder?.freezeWriters()
        NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
        NotificationCenter.default.post(name: .scrumTraceSessionEnding, object: nil)
        phase = .transcribing
        do {
            if let recorder {
                try await Self.stopWithTimeout(recorder)
            }
            AgentLog.event("stop_capture_ok", ["session": manifest?.sessionId ?? ""])
        } catch {
            lastError = error.localizedDescription
            AgentLog.event("stop_capture_fail", ["error": AgentLog.sanitize(error.localizedDescription)])
        }
        do {
            try recorder?.reclaimLiveCaptureIfRewritten()
        } catch {
            lastError = error.localizedDescription
        }
        hudTimer?.invalidate()
        hudTimer = nil
        metadataTimer?.invalidate()
        metadataTimer = nil
        var local = manifest
        local?.recordStop()
        local?.duration = DurationPair(
            wallSeconds: clock.currentWallSeconds(),
            mediaSeconds: clock.currentMediaSeconds()
        )
        local?.pauses = clock.snapshotPauses()
        if var local {
            do {
                try vault.write(manifest: &local)
            } catch {
                lastError = error.localizedDescription
                statusLine = "Could not persist session catalog; Stop still continues with in-memory shots."
            }
            manifest = local
            log(.stop, recorder?.captureFailureReason.map { ["error": $0] } ?? [:])
            await runProcessor(sessionId: local.sessionId, origin: .stop)
        } else {
            isBusy = false
            phase = .offlineFailed
            statusLine = "Session manifest missing after stop"
            AgentLog.event("stop_manifest_missing", [:])
            if let sessionId = lastSessionId ?? sessionURL?.lastPathComponent {
                AgentLog.clearSessionContext(matching: sessionId)
            }
        }
        recorder = nil
        captureFreeze.attach(nil)
        AgentLog.setRecording(false, sessionId: nil)
    }

    static let stopCaptureTimeoutSeconds: TimeInterval = 30

    /// `SCStream.stopCapture` / `finishWriting` have no deadline of their own. A
    /// hung teardown must not leave the HUD on "Stopping capture" with Start and
    /// Retry disabled forever; processing continues on whatever reached disk.
    private static func stopWithTimeout(_ recorder: SessionRecorder) async throws {
        // Not a task group: `stop()` ends in a non-cancellable finishWriting
        // continuation, and a group would keep waiting on it after cancelAll().
        let outcome: Result<Void, Error> = await withCheckedContinuation { continuation in
            let once = StopResumeOnce()
            Task.detached {
                do {
                    try await recorder.stop()
                    once.resume(continuation, .success(()))
                } catch {
                    once.resume(continuation, .failure(error))
                }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(stopCaptureTimeoutSeconds * 1_000_000_000))
                let fired = once.resume(continuation, .failure(NSError(
                    domain: "ScrumTrace",
                    code: 13,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Capture teardown timed out after \(Int(stopCaptureTimeoutSeconds))s; processing what was written."
                    ]
                )))
                if fired {
                    AgentLog.event("stop_capture_timeout", ["seconds": String(Int(stopCaptureTimeoutSeconds))])
                }
            }
        }
        try outcome.get()
    }

    /// True while anything sits at the session folder's path, a link included: `lstat`, never following it.
    private static func sessionFolderExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private func runProcessor(sessionId: String, origin: ProcessingOrigin, retry: RetryOrigin? = nil, localOnly: Bool = false) async {
        pipelineProgress = nil
        pipelineProgressOperation = nil
        isBusy = true
        reportProcessingProgress("Preparing recording for processing…")
        let progressTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.sampleProcessingProgress()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        defer {
            progressTicker.cancel()
            processingProgress = nil
            pipelineProgress = nil
            pipelineProgressOperation = nil
            AgentLog.clearSessionContext(matching: sessionId)
        }
        // The main window deleted this session while a Retry Analysis of it started, from a menu item built before the
        // delete. Nothing is left to analyse, and writing the manifest held in memory would recreate the folder and list
        // a recording with no archive or export. The retry is ignored: nothing is written, the controller goes back to
        // idle without an offline-failed state, the menu's status line says why, and the menu names the session it named
        // before. True when the retry was ignored.
        func ignoreRetryOfMissingSession() -> Bool {
            guard let retry, !Self.sessionFolderExists(vault.sessionURL(id: sessionId)) else { return false }
            AgentLog.event("retry_ignored", ["reason": "session_missing", "session": sessionId])
            statusLine = "Recording was deleted — nothing to retry"
            if lastSessionId == sessionId { lastSessionId = retry.lastSessionId }
            isBusy = false
            return true
        }
        let diskManifest = try? vault.loadManifest(id: sessionId)
        if diskManifest == nil, ignoreRetryOfMissingSession() { return }
        AgentLog.event("processor_begin", ["session": sessionId])
        beginProcessing(sessionId: sessionId, origin: origin, manifest: diskManifest)
        // The pipeline runs in an inner task so Finish later can cancel it while this caller (Stop, Retry, the launch
        // resume, the local export) keeps its own task and its cleanup. `isBusy` is released only after the inner
        // task has unwound, so nothing in the pipeline can still write.
        let work = Task { @MainActor [weak self] () -> Void in
            guard let self else { return }
            await self.runProcessorBody(
                sessionId: sessionId,
                diskManifest: diskManifest,
                ignoreRetryOfMissingSession: ignoreRetryOfMissingSession,
                localOnly: localOnly
            )
        }
        processingTask = work
        await work.value
        processingTask = nil
        if processing?.isRunning == true {
            // The body returned without an outcome (the retry was ignored): nothing to show.
            processingTicker?.cancel()
            processing = nil
        }
        isBusy = false
    }

    private func runProcessorBody(
        sessionId: String,
        diskManifest: SessionManifest?,
        ignoreRetryOfMissingSession: () -> Bool,
        localOnly: Bool
    ) async {
        do {
            // Only a live Stop can recover an unsaved recording from memory.
            // A retry must never restore cached approval for a different transcript.
            guard diskManifest != nil || processing?.origin == .stop else {
                throw SettingsValidationError("Could not read the recording manifest. The recording was not changed.")
            }
            var local = diskManifest
            if let memory = manifest, memory.sessionId == sessionId {
                if let disk = local {
                    local = Self.mergeLiveCatalog(disk: disk, memory: memory)
                } else {
                    local = memory
                }
            }
            let services = localOnly ? [] : settings.comparisonServiceConfigurations
            if var local {
                local.includeFullTranscriptInZip = settings.includeFullTranscriptInZip
                let destinations = services.map(\.destination)
                let canUseService = services.contains { $0.configuration.kind.usesSubscription || !$0.configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                // Without a key or subscription service, nothing can leave this Mac; asking a first-time
                // local-only user to approve an upload would only confuse them.
                if localOnly {
                    // Preserve the session's explicit consent record, but bypass
                    // every provider/consent branch for this local regeneration.
                } else if services.isEmpty {
                    local.uploadConsent = .denied
                } else if !canUseService {
                    local.uploadConsent.approved = false
                    AgentLog.event("consent_skipped", ["reason": "key_missing"])
                } else if local.uploadConsent.needsReprompt(destinations: destinations) {
                    let previous = local.uploadConsent
                    let askedBefore = !previous.destinations.isEmpty || !previous.provider.isEmpty
                    local.uploadConsent = uploadConsentPromptForTesting?() ?? requestUploadConsent(destinations: destinations)
                    if local.uploadConsent.approved && askedBefore && (previous.needsReprompt(destinations: destinations)
                        || previous.includesClipVideo != local.uploadConsent.includesClipVideo) {
                        local.invalidate(from: .evaluating)
                        let unchanged = Set(destinations.filter { previous.destinations.contains($0) }.map(\.serviceId))
                        local.tasks.removeAll { !unchanged.contains($0.serviceId ?? "") }
                        for index in local.slices.indices {
                            local.slices[index].analysisStatus = .pending
                            local.slices[index].serviceEvaluations.removeAll { !unchanged.contains($0.serviceId) }
                        }
                    }
                }
                // The upload consent alert above can stay open while the window's delete removes the folder, and writing
                // the manifest would create the folder again, so a retry looks for it once more right before the write.
                if ignoreRetryOfMissingSession() { return }
                try vault.write(manifest: &local)
                manifest = local
            }
            let storedPins = vault.loadPinTimes(sessionId: sessionId)
            let livePins = pinTimesSessionId == sessionId ? pinTimes : []
            let pins = Self.mergePins(livePins, storedPins)
            // The saved speech default is independent from the selected AI
            // analysis service. Cloud speech is completed first and promoted
            // to the normal transcript only for this normal-processing path;
            // explicit comparison never promotes automatically.
            let defaultSpeech = settings.selectedTranscriptionServiceConfiguration()
            let hasReusablePrimary = processor!.hasValidPrimaryTranscript(sessionId: sessionId)
            if !localOnly && !hasReusablePrimary {
                // A manual retry has started a fresh pass, including any model preparation below.
                try PipelineTiming.markTranscriptionStarted(sessionURL: vault.sessionURL(id: sessionId))
            }
            let localTarget = settings.localSpeechTarget
            let whisperModel: String
            if localOnly {
                whisperModel = settings.whisperModel
            } else if let speech = defaultSpeech, speech.service.backend == .openAITranscription {
                if hasReusablePrimary {
                    // Retry Analysis is deterministic with respect to the
                    // selected primary. Do not re-consent or make a new cloud
                    // request merely because a default profile changed.
                    whisperModel = settings.whisperModel
                } else {
                    guard requestAudioUploadConsent(sessionId: sessionId, services: [speech]) else {
                        throw SettingsValidationError("Audio upload was not approved, so the cloud transcription service was not used.")
                    }
                    let runs = try await processor!.compareTranscriptions(sessionId: sessionId, configurations: [speech])
                    guard let success = runs.last(where: { $0.status == .succeeded }) else {
                        throw SettingsValidationError(runs.last?.diagnostic ?? "Cloud transcription did not return a usable result.")
                    }
                    _ = try processor!.selectPrimaryTranscription(sessionId: sessionId, runID: success.id, origin: .defaultSpeech)
                    whisperModel = settings.whisperModel
                }
            } else if let speech = defaultSpeech {
                if !hasReusablePrimary, !transcriber.isReady(for: LocalSpeechTarget(service: speech.service)) {
                    // The saved speech profile loads before `process`; the panel shows the same stage for it.
                    applyProcessingEvent(.stage(.loadingModel))
                }
                whisperModel = try await prepareLocalTranscriptionIfNeeded(
                    transcriber: transcriber,
                    service: speech.service,
                    reusingPrimaryTranscript: hasReusablePrimary
                )
            } else {
                transcriber.setLanguage(localTarget.language)
                whisperModel = localTarget.model
            }
            let result = try await processor?.process(
                sessionId: sessionId,
                pinTimes: pins,
                configuration: services.first?.configuration ?? settings.providerConfiguration(includeKey: false),
                serviceConfigurations: localOnly ? nil : services,
                whisperModel: whisperModel,
                whisperSource: localTarget.source,
                identifySpeakers: settings.identifySpeakers,
                localOnly: localOnly,
                onProgress: { [weak self] message, fraction in
                    self?.reportProcessingProgress(message, fraction: fraction)
                },
                onStatus: { [weak self] status, line in
                    AgentLog.event("pipeline_status", [
                        "status": status.rawValue,
                        "line": AgentLog.sanitize(line)
                    ])
                    self?.phase = status
                    self?.statusLine = line
                },
                onEvent: { [weak self] event in
                    self?.applyProcessingEvent(event)
                }
            )
            if let result {
                AgentLog.event("processor_ok", [
                    "session": result.sessionId,
                    "phase": result.pipelineStatus.rawValue
                ])
                manifest = result
                lastSessionId = result.sessionId
                phase = result.pipelineStatus
                // Done only when the manifest says so; an incomplete transcription or offline-failed evaluation
                // returns normally and keeps Retry.
                finishProcessing(ProcessingStatus.outcome(forReturned: result.pipelineStatus, line: statusLine), sessionId: sessionId)
                if !localOnly { vault.revealInFinder(sessionId: result.sessionId) }
            } else {
                AgentLog.event("processor_fail", ["session": sessionId, "error": "processor_missing"])
                finishProcessing(.failed("The processor is missing."), sessionId: sessionId)
            }
        } catch is CancellationError {
            // Finish later releases the live controls. The saved status may still
            // describe an interrupted capture if a retry was loading the model.
            phase = .idle
            statusLine = "Finish later — Retry analysis finishes this recording"
            AgentLog.event("processor_deferred", [
                "session": sessionId,
                "stage": processing?.current?.rawValue ?? ""
            ])
            finishProcessing(.deferred, sessionId: sessionId)
        } catch {
            lastError = error.localizedDescription
            phase = .offlineFailed
            statusLine = error.localizedDescription
            AgentLog.event("processor_fail", [
                "session": sessionId,
                "error": AgentLog.sanitize(error.localizedDescription)
            ])
            finishProcessing(.failed(error.localizedDescription), sessionId: sessionId)
        }
    }

    private func requestUploadConsent(destinations: [UploadDestination]) -> UploadConsent {
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Send evidence to selected AI services?"
        // `includesClipVideo` was snapshotted from ProviderWireMedia.willUploadClip
        // for every selected service before this consent sheet is displayed.
        let uploadsClip = destinations.contains(where: \.includesClipVideo)
        let details = destinations.map { destination in
            "• \(destination.serviceName) — \(destination.provider)\n  \(destination.endpoint)\n  Model: \(destination.model.isEmpty ? "(none)" : destination.model)\n  \(destination.includesClipVideo ? "Google may receive the size-capped clip video (including clip audio)." : "Stills and transcript excerpts only; no clip video.")"
        }.joined(separator: "\n")
        let payload = uploadsClip
            ? "Stills and transcript excerpts, window titles, scrubbed URLs, Shot notes, and product context may leave this Mac. Selected Google services may also receive the size-capped clip video; clip audio will leave this Mac with that clip."
            : "Stills and transcript excerpts, window titles, scrubbed URLs, Shot notes, and product context may leave this Mac. Clip video and the master movie are not uploaded."
        alert.informativeText = """
        Destinations (serial upload):
        \(details.isEmpty ? "No valid selected service." : details)

        \(payload) The archive (session.mp4, full transcript, raw events) stays local. Keychain storage is not consent. This sheet runs at Stop before transcription.
        """
        alert.addButton(withTitle: "Approve upload")
        alert.addButton(withTitle: "Local export only")
        let approved = alert.runModal() == .alertFirstButtonReturn
        AgentLog.event("consent_result", [
            "approved": approved ? "1" : "0",
            "destinations": String(destinations.count),
            "clip": (approved && uploadsClip) ? "1" : "0"
        ])
        return UploadConsent(
            approved: approved,
            approvedAt: Date(),
            provider: destinations.first?.provider ?? "",
            endpoint: destinations.first?.endpoint ?? "",
            model: destinations.first?.model ?? "",
            includesClipAudio: approved && uploadsClip,
            includesClipVideo: approved && uploadsClip,
            includesStills: approved,
            destinations: destinations
        )
        #else
        return .denied
        #endif
    }

    private func captureShot() async {
        guard let sessionURL, let manifest else { return }
        suppressHUD = true
        NotificationCenter.default.post(name: .scrumTraceHUDSuppress, object: nil)
        await Task.yield()
        try? await Task.sleep(nanoseconds: 100_000_000)
        defer {
            suppressHUD = false
            NotificationCenter.default.post(name: .scrumTraceHUDSuppress, object: nil)
        }
        if !captureState.allowsNewCapture {
            AgentLog.event("shot_fail", ["reason": "paused"])
        }
        guard captureState.allowsNewCapture else { return }
        let media = clock.currentMediaSeconds()
        // Window mode: the Shot is the recorded window only. Never fall back to the display.
        let snapped: NSImage?
        if recordingWindow != nil {
            if let recorder, recorder.capturesSingleWindow {
                snapped = await ScreenSnap.capture(windowOf: recorder)
            } else {
                snapped = nil
            }
        } else {
            snapped = ScreenSnap.capture(area: settings.captureArea, displayID: recordingDisplayID)
        }
        guard let image = snapped else {
            lastError = "Could not capture the display."
            statusLine = "Shot failed: could not capture the display."
            AgentLog.event("shot_fail", ["reason": "display"])
            return
        }
        // Pause can land during CGDisplayCreateImage. Do not persist that frame (C1).
        if !captureState.allowsNewCapture {
            AgentLog.event("shot_fail", ["reason": "paused"])
        }
        guard captureState.allowsNewCapture else { return }
        let index = vault.nextShotIndex(sessionId: manifest.sessionId)
        let stem = String(format: "%03d", index)
        let rawPath = "\(ScrumTracePath.shots)/\(stem).png"
        let annotatedPath = "\(ScrumTracePath.shots)/\(stem).annotated.png"
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            lastError = "Could not encode the Shot PNG."
            AgentLog.event("shot_fail", ["reason": "encode"])
            return
        }
        do {
            try ExportRel.writeContainedData(png, relative: rawPath, sessionURL: sessionURL)
        } catch {
            lastError = error.localizedDescription
            statusLine = "Could not write the Shot PNG."
            AgentLog.event("shot_fail", [
                "reason": "write",
                "error": AgentLog.sanitize(error.localizedDescription)
            ])
            return
        }
        let record = ShotRecord(
            id: String(format: "shot-%03d", index),
            tMedia: media,
            rawPath: rawPath,
            annotatedPath: nil,
            note: "",
            source: .typed
        )
        // Persist the raw frame immediately so Stop/Quit cannot drop an unsaved Shot window.
        // `manifest` is already unwrapped by the function guard.
        var local = manifest
        if let idx = local.shots.firstIndex(where: { $0.id == record.id }) {
            local.shots[idx] = record
        } else {
            local.shots.append(record)
        }
        do {
            try vault.write(manifest: &local)
        } catch {
            lastError = error.localizedDescription
            statusLine = "Shot frame captured; catalog write failed. Save still."
        }
        self.manifest = local
        let meta = await sampler.sample()
        // Re-check after the 200 ms AX wait: Pause can land while we were sampling (C1).
        if captureState.allowsNewCapture {
            if let url = meta?.url {
                log(.url, ["url": url, "title": meta?.windowTitle ?? ""])
            } else if let meta {
                log(.window, ["app": meta.appName, "title": meta.windowTitle])
            }
        }
        shotWindow = ShotNoteWindow(
            screenshot: image,
            transcriber: transcriber,
            whisperModel: settings.localSpeechTarget.model,
            whisperSource: settings.localSpeechTarget.source,
            speechLanguage: settings.localSpeechTarget.language,
            allowsNewCapture: { [weak self] in
                self?.captureState.allowsNewCapture == true
            }
        ) { [weak self] note, annotated, source in
            self?.finishShot(
                record: record,
                note: note,
                annotated: annotated,
                source: source,
                annotatedPath: annotatedPath
            )
        }
        shotWindow?.setMicrophoneMuted(isMicrophoneEffectivelyMuted)
        shotWindow?.show()
    }

    private func finishShot(
        record: ShotRecord,
        note: String,
        annotated: NSImage,
        source: ShotSource,
        annotatedPath: String
    ) {
        guard let sessionURL, var manifest else { return }
        if let tiff = annotated.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            do {
                try ExportRel.writeContainedData(png, relative: annotatedPath, sessionURL: sessionURL)
            } catch {
                lastError = error.localizedDescription
                statusLine = "Could not write the annotated Shot."
                return
            }
        } else {
            lastError = "Could not encode the annotated Shot."
            AgentLog.event("shot_fail", ["reason": "annotate_encode"])
            return
        }
        let jsonRel = "\(ScrumTracePath.shots)/\(stemFrom(record.id)).json"
        var stored = record
        stored.note = note
        stored.source = source
        stored.annotatedPath = annotatedPath
        var sidecarFailed = false
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(stored)
            try ExportRel.writeContainedData(data, relative: jsonRel, sessionURL: sessionURL)
        } catch {
            sidecarFailed = true
            lastError = error.localizedDescription
        }
        if let idx = manifest.shots.firstIndex(where: { $0.id == stored.id }) {
            manifest.shots[idx] = stored
        } else {
            manifest.shots.append(stored)
        }
        self.manifest = manifest
        do {
            try vault.write(manifest: &manifest)
            if sidecarFailed {
                statusLine = "Shot annotated; sidecar JSON write failed."
            } else {
                lastError = nil
                statusLine = "Shot \(stored.id) saved"
            }
        } catch {
            lastError = error.localizedDescription
            statusLine = "Shot annotated; catalog write failed. Stop still keeps this Shot."
        }
        AgentLog.event("shot_save", [
            "id": stored.id,
            "source": source.rawValue,
            "note_chars": String(note.count),
            "t_media": String(stored.tMedia)
        ])
        log(.shot, ["id": stored.id, "note": note])
        shotWindow = nil
    }

    private func privacyPause(bundle: String) {
        guard isRecording else { return }
        if !privacy.isCurrentlyTripped && privacy.currentCredentialApp() == nil {
            // CaptureFreeze paused the writer on the timer queue. If the
            // credential app is already gone before this MainActor hop,
            // do not stick in a paused writer with phase still `.recording`.
            unstickWriterIfPrivacyMissed()
            return
        }
        if phase == .paused {
            // User Pause already owns the session. Do not steal Resume by
            // setting `pausedByPrivacy`, and do not overwrite the HUD line.
            if pausedByPrivacy {
                statusLine = "Still auto-paused for a password manager"
            }
            return
        }
        pausedByPrivacy = true
        recorder?.setPaused(true)
        sampler.isSuspended = true
        phase = .paused
        statusLine = "Auto-paused for \(bundle)"
        AgentLog.event("privacy_pause", ["bundle": bundle])
        log(.privacyPause, ["bundle": bundle])
        persistLivePipelineStatus()
        NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.paused)
    }

    private func privacyResume() {
        guard isRecording else { return }
        if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil { return }
        if pausedByPrivacy, phase == .paused {
            if !unpauseCaptureIfPrivacyClear() { return }
            pausedByPrivacy = false
            phase = .recording
            statusLine = "Recording"
            AgentLog.event("privacy_resume", [:])
            log(.resume, ["reason": "privacy_clear"])
            persistLivePipelineStatus()
            NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.recording)
            kickMetadataSample()
            return
        }
        unstickWriterIfPrivacyMissed()
    }

    /// Unpause writers and metadata only when a credential app is not frontmost.
    /// Re-check after unpause and after unsuspend: CaptureFreeze can freeze on
    /// the privacy timer between the MainActor check and `setPaused(false)` (C1).
    private func unpauseCaptureIfPrivacyClear() -> Bool {
        if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil {
            recorder?.setPaused(true)
            sampler.isSuspended = true
            return false
        }
        recorder?.setPaused(false)
        if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil {
            recorder?.setPaused(true)
            sampler.isSuspended = true
            return false
        }
        sampler.isSuspended = false
        if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil || recorder?.isPaused == true {
            recorder?.setPaused(true)
            sampler.isSuspended = true
            return false
        }
        return true
    }

    /// Writer paused by CaptureFreeze, phase not yet `.paused`, credential app gone.
    /// Do not treat a user Pause (`phase == .paused`, `pausedByPrivacy == false`) as this.
    private func unstickWriterIfPrivacyMissed() {
        guard !pausedByPrivacy, phase == .recording, recorder?.isPaused == true else { return }
        if privacy.isCurrentlyTripped || privacy.currentCredentialApp() != nil { return }
        if !unpauseCaptureIfPrivacyClear() { return }
        statusLine = "Recording"
        NotificationCenter.default.post(name: .scrumTraceCaptureGate, object: CaptureSessionState.recording)
        kickMetadataSample()
    }

    private func startTimer() {
        wallElapsed = clock.currentWallSeconds()
        mediaElapsed = clock.currentMediaSeconds()
        hudTickCount = 0
        hudTimer?.invalidate()
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.wallElapsed = self.clock.currentWallSeconds()
                self.mediaElapsed = self.clock.currentMediaSeconds()
                self.hudTickCount += 1
                if self.isRecording && self.hudTickCount % 300 == 0 {
                    self.persistLivePipelineStatus()
                    self.checkDiskSpaceWhileRecording()
                }
            }
        }
        metadataTimer?.invalidate()
        metadataTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.sampleMetadataTick()
            }
        }
        kickMetadataSample()
    }

    private func sampleMetadataTick() async {
        guard captureState.allowsNewCapture else { return }
        guard let meta = await sampler.sample() else { return }
        // Re-check after the 200 ms AX wait: Pause can land while we were sampling (C1).
        guard captureState.allowsNewCapture else { return }
        let signature = "\(meta.bundleIdentifier)|\(meta.windowTitle)|\(meta.url ?? "")"
        guard signature != lastMetaSignature else { return }
        lastMetaSignature = signature
        AgentLog.event("meta_frontmost", [
            "bundle": meta.bundleIdentifier,
            "has_url": (meta.url?.isEmpty == false) ? "1" : "0"
        ])
        if let url = meta.url, !url.isEmpty {
            log(.url, ["url": url, "title": meta.windowTitle, "app": meta.appName])
        } else {
            log(.window, ["app": meta.appName, "title": meta.windowTitle])
        }
    }

    /// The 2 s timer would miss the Keynote/browser window that is already
    /// front at Start or the instant Pause lifts (D12).
    private func kickMetadataSample() {
        Task { await sampleMetadataTick() }
    }

    private func log(_ kind: SessionEventKind, _ payload: [String: String]) {
        guard shouldPersistEvent(kind) else { return }
        guard let id = manifest?.sessionId else { return }
        let event = SessionEvent(
            tWall: clock.currentWallSeconds(),
            tMedia: clock.currentMediaSeconds(),
            kind: kind,
            payload: payload
        )
        do {
            try vault.appendEvent(event, sessionId: id)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func shouldPersistEvent(_ kind: SessionEventKind) -> Bool {
        switch kind {
        case .start, .stop, .pause, .resume, .shot, .privacyPause, .error:
            return true
        case .pin, .url, .window:
            return captureState.allowsNewCapture
        }
    }

    /// Runs on the 30 s recording tick. Warns once when the disk is getting full and stops the recording through the
    /// normal Stop while there is still room to close the movie and process it; waiting for the writer to fail leaves
    /// an unfinished movie and a manifest that can no longer be written.
    func checkDiskSpaceWhileRecording() {
        guard isRecording, !isBusy else { return }
        guard let free = freeDiskBytes(sessionURL ?? vault.rootURL) else { return }
        switch RecordingDiskBudget.level(freeBytes: free) {
        case .enough:
            break
        case .low:
            // A paused recording shows its own status line; the warning waits for a tick that can show it.
            guard !diskLowWarned, captureState == .recording else { return }
            diskLowWarned = true
            AgentLog.event("disk_low", ["free_mb": String(free / 1_000_000)])
            statusLine = RecordingDiskBudget.lowMessage(freeBytes: free)
        case .stop:
            AgentLog.event("disk_low_stop", ["free_mb": String(free / 1_000_000)])
            lastError = RecordingDiskBudget.stopMessage(freeBytes: free)
            statusLine = "Disk almost full — stopping the recording"
            stopRecording()
        }
    }

    /// Recent menu reads disk. Pause must not leave `pipeline_status: recording`
    /// while the HUD already follows a paused writer (privacy freeze).
    private func persistLivePipelineStatus() {
        guard var local = manifest else { return }
        if isRecording {
            local.recordCapture(captureState == .paused ? .paused : .recording)
            local.pauses = clock.snapshotPauses()
            local.duration = DurationPair(
                wallSeconds: clock.currentWallSeconds(),
                mediaSeconds: clock.currentMediaSeconds()
            )
        } else if let capture = CapturePhase(phase) {
            local.recordCapture(capture)
        }
        do {
            try vault.write(manifest: &local)
        } catch {
            lastError = error.localizedDescription
        }
        manifest = local
    }

    private func flashStatus() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard let self else { return }
            // Pause/privacy can land while this task is sleeping. Restoring
            // "Recording" then would look like the session is still live.
            guard self.phase == .recording, self.captureState.allowsNewCapture else { return }
            self.statusLine = "Recording"
        }
    }

    #if os(macOS)
    fileprivate static func presentStartFailureAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Recording did not start"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    static func openScreenCaptureSettings() {
        SystemPrivacySettings.openScreenRecording()
    }

    static func openMicrophoneSettings() {
        SystemPrivacySettings.openMicrophone()
    }

    /// The new instance returns to the menu bar unless the main window is open now, so Relaunch from the menu
    /// with the window closed, or from the agent loop's `--background` instance, shows no window.
    func relaunchForPermissions() {
        guard canChangeCaptureSettings else {
            AgentLog.event("relaunch_ignored", ["reason": "session_active"])
            return
        }
        relaunchApplication(MainWindowLaunchPolicy.relaunchArguments(
            currentArguments: ProcessInfo.processInfo.arguments,
            windowOpen: isMainWindowOpen()
        ))
    }
    #endif

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    nonisolated static func mergePins(_ live: [TimeInterval], _ stored: [TimeInterval]) -> [TimeInterval] {
        var seen = Set<String>()
        var out: [TimeInterval] = []
        for value in live + stored {
            let key = String(format: "%.2f", value)
            if seen.insert(key).inserted {
                out.append(value)
            }
        }
        return out.sorted()
    }

    /// Disk catalog can lag a failed `vault.write` during Shot. Prefer in-memory shots.
    nonisolated static func mergeLiveCatalog(disk: SessionManifest, memory: SessionManifest) -> SessionManifest {
        var local = disk
        for shot in memory.shots {
            if let idx = local.shots.firstIndex(where: { $0.id == shot.id }) {
                local.shots[idx] = shot
            } else {
                local.shots.append(shot)
            }
        }
        local.duration = memory.duration
        local.pauses = memory.pauses
        local.takeStatus(from: memory.lifecycle)
        return local
    }

    private func stemFrom(_ shotId: String) -> String {
        shotId.replacingOccurrences(of: "shot-", with: "")
    }
}

/// Retry Analysis reuses the chosen archive transcript before it touches a
/// local model source. Keeping this small decision at the call site makes it
/// impossible for a missing custom WhisperKit folder to block analysis only.
@MainActor
func prepareLocalTranscriptionIfNeeded(
    transcriber: WhisperTranscriber,
    service: SavedTranscriptionService,
    reusingPrimaryTranscript: Bool
) async throws -> String {
    guard !reusingPrimaryTranscript else { return service.model }
    try await transcriber.prepare(target: LocalSpeechTarget(service: service))
    return service.model
}

#if os(macOS)
enum SystemPrivacySettings {
    static func openScreenRecording() {
        open(
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            fallback: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )
    }

    static func openMicrophone() {
        open(
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone",
            fallback: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    private static func open(_ primary: String, fallback: String) {
        if let url = URL(string: primary), NSWorkspace.shared.open(url) {
            return
        }
        if let url = URL(string: fallback) {
            NSWorkspace.shared.open(url)
        }
    }
}
#endif

/// Stop's teardown-vs-timeout race must resume its continuation exactly once.
private final class StopResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    @discardableResult
    func resume(
        _ continuation: CheckedContinuation<Result<Void, Error>, Never>,
        _ value: Result<Void, Error>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        continuation.resume(returning: value)
        return true
    }
}

enum ScreenSnap {
    /// Still of the recorded display only. `displayID` is the id pinned at Start; nil (no recording pinned)
    /// resolves the area the same way. There is no fallback to the main display and a failed crop fails the
    /// Shot: a still must never show more than the movie.
    static func capture(area: CaptureArea = .entireDisplay, displayID: UInt32? = nil) -> NSImage? {
        #if os(macOS)
        let target = displayID
            ?? CaptureDisplayResolver.pinnedDisplayID(for: area, mainID: UInt32(CGMainDisplayID()))
        guard let cg = CGDisplayCreateImage(CGDirectDisplayID(target)) else { return nil }
        guard let cropped = crop(cg, to: area) else { return nil }
        let scaled = downscale(cropped, maxEdge: MediaBudget.stillMaxWidth)
        return NSImage(cgImage: scaled, size: NSSize(width: scaled.width, height: scaled.height))
        #else
        return nil
        #endif
    }

    static func capture(windowOf recorder: SessionRecorder) async -> NSImage? {
        #if os(macOS)
        guard let cg = await recorder.captureWindowStill() else { return nil }
        let scaled = downscale(cg, maxEdge: MediaBudget.stillMaxWidth)
        return NSImage(cgImage: scaled, size: NSSize(width: scaled.width, height: scaled.height))
        #else
        return nil
        #endif
    }

    /// Nil when the region cannot be cut out of the image; callers fail the Shot rather than widen it.
    static func crop(_ image: CGImage, to area: CaptureArea) -> CGImage? {
        guard !area.isEntireDisplay else { return image }
        let rect = area.pixelCrop(imageWidth: image.width, imageHeight: image.height)
        return image.cropping(to: rect)
    }

    /// CG-09: Shot PNGs are capped at `stillMaxWidth` so 20 Retina captures
    /// do not add tens of megabytes to `archive/`.
    static func downscale(_ image: CGImage, maxEdge: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > maxEdge else { return image }
        let scale = CGFloat(maxEdge) / CGFloat(longest)
        let nw = max(Int((CGFloat(w) * scale).rounded(.toNearestOrEven)), 2)
        let nh = max(Int((CGFloat(h) * scale).rounded(.toNearestOrEven)), 2)
        let evenW = nw - nw % 2
        let evenH = nh - nh % 2
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: evenW,
            height: evenH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: evenW, height: evenH))
        return ctx.makeImage() ?? image
    }
}

/// Carries `stop()` failure off `Task.detached` onto MainActor halt (C2).
private final class HaltStopBox: @unchecked Sendable {
    var message: String?
}

extension SessionController {
    /// Tests only. `startRecording` sets `startInFlight` after Screen Recording passes and then starts a
    /// real capture, so tests of views that follow the flag set it here.
    func setStartInFlightForTesting(_ value: Bool) {
        startInFlight = value
    }

    /// Tests only. The processing panel's status, for view and snapshot tests that do not run the pipeline.
    func setProcessingForTesting(_ status: ProcessingStatus?) {
        processingTicker?.cancel()
        processingAutoClear?.cancel()
        processing = status
    }

    /// Tests only. Leaves the controller as `runProcessor` leaves it when a recording or a retry finishes:
    /// the processed manifest stays in memory and names the last session. Running the real processor would
    /// transcribe the fixture.
    func holdProcessedSessionForTesting(_ processed: SessionManifest) {
        manifest = processed
        lastSessionId = processed.sessionId
        phase = processed.pipelineStatus
    }
}
