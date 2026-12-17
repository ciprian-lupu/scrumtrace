import XCTest
@testable import ScrumTrace

/// A quit, crash or reinstall while a recording is being processed must not strand it at "transcribing".
final class InterruptedSessionTests: XCTestCase {
    private struct Bench {
        let vault: SessionVault
        let defaults: UserDefaults
        let log: URL
    }

    @MainActor
    private func withBench(_ body: (Bench) async throws -> Void) async throws {
        let id = "ScrumTrace.InterruptedSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let log = root.appendingPathComponent("agent.jsonl")
        AgentLog.setFileURLForTesting(log)
        defer {
            AgentLog.setFileURLForTesting(nil)
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        let vault = SessionVault(rootURL: root.appendingPathComponent("sessions"))
        try await body(Bench(vault: vault, defaults: defaults, log: log))
    }

    @MainActor
    private func makeController(_ bench: Bench) async -> SessionController {
        let controller = SessionController(settings: AppSettings(defaults: bench.defaults, keyStore: .empty), vault: bench.vault)
        await controller.prepareForLaunch().value
        return controller
    }

    private func makeSession(in vault: SessionVault, status: PipelineStatus, age: TimeInterval = 0) throws -> String {
        var manifest = try vault.createSession(product: .empty).manifest
        manifest.fixtureStatus = status
        manifest.createdAt = Date().addingTimeInterval(-age)
        try vault.write(manifest: &manifest)
        // A movie keeps controller start-up from pruning the session as an abandoned start.
        let movie = vault.sessionURL(id: manifest.sessionId).appendingPathComponent(ScrumTracePath.sessionMovie)
        try FileManager.default.createDirectory(at: movie.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 64).write(to: movie)
        return manifest.sessionId
    }

    private func logRows(at url: URL) throws -> [[String: String]] {
        _ = AgentLog.snapshotFieldsForTesting()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: String]
        }
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @MainActor
    func testConstructingAControllerDoesNotReadOrDeleteRecordingsOnTheMainThread() async throws {
        try await withBench { bench in
            let abandoned = try bench.vault.createSession(product: .empty)
            _ = try makeSession(in: bench.vault, status: .transcribing)
            let controller = SessionController(settings: AppSettings(defaults: bench.defaults, keyStore: .empty), vault: bench.vault)
            XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.url.path))
            XCTAssertNil(controller.lastSessionId)
            let launch = controller.prepareForLaunch()
            XCTAssertFalse(controller.hudShouldShow, "A background library scan should never bring up capture controls")
            XCTAssertFalse(controller.canChangeCaptureSettings)
            XCTAssertFalse(controller.beginSessionTransfer())
            await launch.value
            XCTAssertTrue(controller.canChangeCaptureSettings)
            XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.url.path))
            XCTAssertEqual(controller.lastSessionId, controller.library.entries.first?.id)
        }
    }

    @MainActor
    func testLaunchCleanupNeverDeletesAnEmptyStartOwnedByALiveRecorder() async throws {
        try await withBench { bench in
            let active = try bench.vault.createSession(product: .empty)
            AgentLog.setRecording(true, sessionId: active.manifest.sessionId)
            defer { AgentLog.setRecording(false, sessionId: nil) }
            XCTAssertNotNil(AgentLog.liveRecordingLock())
            _ = await makeController(bench)
            XCTAssertTrue(FileManager.default.fileExists(atPath: active.url.path))
        }
    }

    @MainActor
    func testAKilledTranscriptionIsPickedUpAtTheNextLaunch() async throws {
        try await withBench { bench in
            let stuck = try makeSession(in: bench.vault, status: .transcribing)
            let controller = await makeController(bench)
            XCTAssertEqual(controller.interruptedSessionId, stuck, "Start-up notices the session the last process left mid-pipeline")
            XCTAssertEqual(controller.lastSessionId, stuck)
            XCTAssertTrue(try logRows(at: bench.log).contains { $0["event"] == "interrupted_session" && $0["status"] == "transcribing" })

            // The folder goes away before the resume so the retry ends on the existing "session missing" path instead
            // of running Whisper in a unit test. What matters is that the launch started the retry by itself.
            try FileManager.default.removeItem(at: bench.vault.sessionURL(id: stuck))
            XCTAssertTrue(controller.resumeInterruptedSession(), "The launch resumes the recording without a click")
            XCTAssertNil(controller.interruptedSessionId, "Resumed once")
            let ended = await waitUntil { !controller.isBusy }
            XCTAssertTrue(ended)
            let rows = try logRows(at: bench.log)
            XCTAssertTrue(rows.contains { $0["event"] == "resume_interrupted" && $0["session"] == stuck })
            XCTAssertTrue(rows.contains { $0["event"] == "retry_begin" && $0["session"] == stuck }, "Resume is a Retry Analysis")
            XCTAssertFalse(controller.resumeInterruptedSession(), "A second call at the same launch does nothing")
        }
    }

    @MainActor
    func testEveryProcessingStageResumes() async throws {
        for status in [PipelineStatus.slicing, .evaluating, .synthesizing] {
            try await withBench { bench in
                let stuck = try makeSession(in: bench.vault, status: status)
                let controller = await makeController(bench)
                XCTAssertEqual(controller.interruptedSessionId, stuck, "\(status) resumes")
            }
        }
    }

    @MainActor
    func testACrashWhileRecordingOrAFailedRunStaysAManualRetry() async throws {
        for status in [PipelineStatus.recording, .paused, .offlineFailed] {
            try await withBench { bench in
                let unfinished = try makeSession(in: bench.vault, status: status)
                let controller = await makeController(bench)
                XCTAssertNil(controller.interruptedSessionId, "\(status) is not resumed on its own")
                XCTAssertFalse(controller.resumeInterruptedSession())
                XCTAssertEqual(controller.lastSessionId, unfinished)
                XCTAssertTrue(controller.statusLine.contains("Retry Analysis"), "The menu still points at Retry Analysis")
                XCTAssertFalse(controller.statusLine.contains("unfinished"), "Capture interruption and failure have their own outcomes")
                XCTAssertFalse(try logRows(at: bench.log).contains { $0["event"] == "resume_interrupted" })
            }
        }
    }

    /// Quit used to leave the recording at "idle": no launch resume, not listed as unfinished, nothing under Needs
    /// attention, so a clean Quit was treated worse than a crash.
    @MainActor
    func testAQuitWhileRecordingLeavesARecordingTheNextLaunchPicksUp() async throws {
        let closed = SessionController.pipelineStatusAfterQuit(captureClosed: true, hasMedia: true)
        let unclosed = SessionController.pipelineStatusAfterQuit(captureClosed: false, hasMedia: true)
        XCTAssertEqual(closed, .transcribing, "The movie closed: only processing is missing, as after a normal Stop")
        XCTAssertEqual(unclosed, .recording, "The close failed or timed out: what a crash leaves")
        for captureClosed in [true, false] {
            XCTAssertEqual(SessionController.pipelineStatusAfterQuit(captureClosed: captureClosed, hasMedia: false), .idle,
                "A Quit during Start captured nothing: the abandoned-start prune removes the empty folder")
        }
        try await withBench { bench in
            let id = try makeSession(in: bench.vault, status: closed)
            let controller = await makeController(bench)
            XCTAssertEqual(controller.interruptedSessionId, id, "The next launch finishes it without a click")
        }
        try await withBench { bench in
            let id = try makeSession(in: bench.vault, status: unclosed)
            let controller = await makeController(bench)
            XCTAssertNil(controller.interruptedSessionId)
            XCTAssertEqual(controller.lastSessionId, id)
            XCTAssertTrue(controller.statusLine.contains("Retry Analysis"), "Still offered as a manual retry, never silent")
        }
    }

    @MainActor
    func testACompletedLastSessionNeedsNothing() async throws {
        try await withBench { bench in
            _ = try makeSession(in: bench.vault, status: .transcribing, age: 600)
            let done = try makeSession(in: bench.vault, status: .completed)
            let controller = await makeController(bench)
            XCTAssertEqual(controller.lastSessionId, done, "Only the newest recording decides")
            XCTAssertNil(controller.interruptedSessionId)
            XCTAssertFalse(controller.resumeInterruptedSession())
        }
    }

    @MainActor
    func testResumeWaitsWhenAStartIsAlreadyInFlight() async throws {
        try await withBench { bench in
            let stuck = try makeSession(in: bench.vault, status: .transcribing)
            let controller = await makeController(bench)
            controller.setStartInFlightForTesting(true)
            XCTAssertFalse(controller.resumeInterruptedSession(), "Never fight a recording that is starting")
            XCTAssertEqual(controller.interruptedSessionId, stuck, "The session is still remembered for Retry Analysis")
            XCTAssertTrue(try logRows(at: bench.log).contains { $0["event"] == "resume_interrupted_skipped" && $0["session"] == stuck })
            controller.setStartInFlightForTesting(false)
        }
    }

    @MainActor
    func testAnIncompleteTranscriptionWaitsForManualRetryAcrossLaunches() async throws {
        try await withBench { bench in
            let id = try makeSession(in: bench.vault, status: .transcribing)
            let url = bench.vault.sessionURL(id: id)
            try PipelineTiming(whisperIncomplete: true).write(sessionURL: url)
            for _ in 0..<2 {
                let controller = await makeController(bench)
                XCTAssertNil(controller.interruptedSessionId)
                XCTAssertFalse(controller.resumeInterruptedSession())
                XCTAssertEqual(controller.statusLine, "Transcription is incomplete — Retry Analysis to try again")
            }
            XCTAssertFalse(try logRows(at: bench.log).contains { $0["event"] == "resume_interrupted" })
            let controller = await makeController(bench)
            try FileManager.default.removeItem(at: url)
            controller.retryAnalysis(sessionId: id)
            let ended = await waitUntil { !controller.isBusy }
            XCTAssertTrue(ended)
            XCTAssertTrue(try logRows(at: bench.log).contains { $0["event"] == "retry_begin" })
        }
    }

    @MainActor
    func testFreshTranscriptionClearsThePreviousOutcomeBeforeSlowWork() async throws {
        try await withBench { bench in
            let id = try makeSession(in: bench.vault, status: .transcribing)
            let url = bench.vault.sessionURL(id: id)
            try PipelineTiming(whisperWallSeconds: 42, whisperIncomplete: true).write(sessionURL: url)
            let transcriber = WhisperTranscriber(loadModel: { _ in
                XCTAssertEqual(PipelineTiming.load(sessionURL: url)?.whisperIncomplete, false)
                XCTAssertEqual(PipelineTiming.load(sessionURL: url)?.whisperWallSeconds, 42)
                let interrupted = await self.makeController(bench).interruptedSessionId
                XCTAssertEqual(interrupted, id, "A crash during this fresh pass is resumable")
                throw SettingsValidationError("Fixture unavailable model")
            })
            let processor = SessionProcessor(vault: bench.vault, transcriber: transcriber)
            let configuration = AIProviderConfiguration(kind: .openaiCompatible, baseURL: "https://example.invalid", model: "unused", apiKey: "", acceptsText: true, acceptsImages: false, acceptsVideo: false)
            let result = try await processor.process(sessionId: id, pinTimes: [], configuration: configuration,
                whisperModel: "tiny", identifySpeakers: false) { _, _ in }
            XCTAssertEqual(result.pipelineStatus, .transcribing)
            XCTAssertEqual(PipelineTiming.load(sessionURL: url)?.whisperIncomplete, true)
            let relaunched = await makeController(bench)
            XCTAssertNil(relaunched.interruptedSessionId, "The failed pass finished rather than crashed")
        }
    }

    @MainActor
    func testCompletedTranscriptionIsNotBlockedByAnOlderIncompleteOutcome() async throws {
        try await withBench { bench in
            let id = try makeSession(in: bench.vault, status: .transcribing)
            var manifest = try bench.vault.loadManifest(id: id)
            manifest.complete(.transcribing)
            try bench.vault.write(manifest: &manifest)
            try PipelineTiming(whisperIncomplete: true).write(sessionURL: bench.vault.sessionURL(id: id))
            let relaunched = await makeController(bench)
            XCTAssertEqual(relaunched.interruptedSessionId, id)
        }
    }
}
