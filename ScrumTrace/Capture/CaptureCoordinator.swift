import Foundation

protocol CaptureWriter: Sendable {
    func freezeWriters()
    func stop() async throws
    func reclaimLiveCaptureIfRewritten() throws
}

extension SessionRecorder: CaptureWriter {}

/// Capture teardown has two clients. Stop may proceed to transcription, Quit may only
/// checkpoint the closed media and leave processing to the next launch.
enum CaptureCoordinator {
    struct Outcome {
        var closeError: String?
        var reclaimError: String?
    }

    @MainActor
    static func finish(_ writer: (any CaptureWriter)?, timeout: TimeInterval = 30,
                       didFreeze: () -> Void) async -> Outcome {
        // A paused writer stays paused through finalization (C1). The UI leaves
        // recording mode synchronously, before stop() can suspend or fail.
        writer?.freezeWriters()
        didFreeze()
        var outcome = Outcome()
        guard let writer else { return outcome }
        do {
            try await stopWithTimeout(writer, timeout: timeout)
        } catch {
            outcome.closeError = error.localizedDescription
        }
        do {
            try writer.reclaimLiveCaptureIfRewritten()
        } catch {
            outcome.reclaimError = error.localizedDescription
        }
        return outcome
    }

    enum QuitResult: Equatable {
        case closed, timedOut, failed(String)
    }

    /// The app delegate cannot suspend termination. Read the result only after
    /// the semaphore signals, since a writer may outlive the five-second wait.
    static func finishForQuit(_ writer: (any CaptureWriter)?, timeout: TimeInterval = 5) -> QuitResult {
        let lock = DispatchSemaphore(value: 0)
        let result = HaltStopBox()
        Task.detached(priority: .high) {
            do {
                try await writer?.stop()
            } catch {
                result.message = error.localizedDescription
            }
            lock.signal()
        }
        guard lock.wait(timeout: .now() + timeout) == .success else { return .timedOut }
        if let message = result.message { return .failed(message) }
        return .closed
    }

    /// `SCStream.stopCapture` / `finishWriting` have no deadline of their own. A
    /// hung teardown must not leave the HUD on "Stopping capture" with Start and
    /// Retry disabled forever; processing continues on whatever reached disk.
    private static func stopWithTimeout(_ recorder: any CaptureWriter, timeout: TimeInterval) async throws {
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
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                let fired = once.resume(continuation, .failure(NSError(
                    domain: "ScrumTrace",
                    code: 13,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Capture teardown timed out after \(Int(timeout))s; processing what was written."
                    ]
                )))
                if fired {
                    AgentLog.event("stop_capture_timeout", ["seconds": String(Int(timeout))])
                }
            }
        }
        try outcome.get()
    }
}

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

/// Carries `stop()` failure off `Task.detached` onto MainActor halt (C2).
private final class HaltStopBox: @unchecked Sendable {
    var message: String?
}
