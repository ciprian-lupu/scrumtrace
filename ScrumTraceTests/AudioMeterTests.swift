import AVFoundation
import XCTest
@testable import ScrumTrace

final class AudioMeterTests: XCTestCase {
    func testRecorderReportsIndependentMuteAndRefreshesBothMetersOnResume() {
        let session = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recorder = SessionRecorder(sessionURL: session, clock: ClockSynchronizer())
        recorder.setAudioMuted(all: false, microphone: true)
        XCTAssertEqual(recorder.audioMeters.microphone, .muted)
        XCTAssertEqual(recorder.audioMeters.system, .waiting)
        recorder.setAudioMuted(all: true, microphone: false)
        XCTAssertEqual(recorder.audioMeters.microphone, .muted)
        XCTAssertEqual(recorder.audioMeters.system, .muted)
        recorder.setPaused(true)
        recorder.setAudioMuted(all: false, microphone: false)
        XCTAssertEqual(recorder.audioMeters.microphone, .paused)
        XCTAssertEqual(recorder.audioMeters.system, .paused)
        recorder.setPaused(false)
        XCTAssertEqual(recorder.audioMeters.microphone, .waiting)
        XCTAssertEqual(recorder.audioMeters.system, .waiting)
    }

    func testMicrophoneDistinguishesSilenceFromMissingBuffersAndRecovers() throws {
        var meter = AudioMeter(now: 0)
        XCTAssertEqual(meter.reading(now: 0), .waiting)
        XCTAssertEqual(meter.reading(now: 3), .stopped)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8))
        pcm.frameLength = 8
        RecordingAudioMute.silencePCM(pcm)
        meter.receive(pcm, now: 4)
        XCTAssertEqual(meter.reading(now: 4), .level(0))
        pcm.floatChannelData?[1][7] = -0.5
        meter.receive(pcm, now: 5)
        XCTAssertEqual(meter.reading(now: 5), .level(0.5))
        XCTAssertEqual(meter.reading(now: 8), .stopped)
    }

    func testScreenCaptureKitStereoPeakAndSourceLossAreIndependentOfDisabledMic() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16,
            sampleRate: 48_000, channels: 2, interleaved: true))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        pcm.frameLength = 2
        RecordingAudioMute.silencePCM(pcm)
        pcm.int16ChannelData?[0][3] = -16384
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        XCTAssertEqual(CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil,
            dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: 2, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
        let input = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(input, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(input), noErr)
        var meter = AudioMeter(now: 0)
        meter.receive(input, now: 1)
        XCTAssertEqual(meter.reading(now: 1), .level(0.5))
        XCTAssertEqual(meter.reading(now: 2), .level(0))
        XCTAssertEqual(meter.reading(now: 4), .stopped)
        XCTAssertEqual(AudioMeter(enabled: false, now: 0).reading(now: 4), .disabled)
    }
}
