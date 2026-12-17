import AVFoundation
import Accelerate

enum AudioMeterReading: Equatable {
    case waiting, stopped, paused, muted, disabled
    case level(Float)
}

struct RecordingAudioMeters {
    var system: AudioMeterReading = .waiting
    var microphone: AudioMeterReading = .waiting
}

/// Writer-queue state. Only a peak and monotonic arrival times outlive a buffer.
struct AudioMeter {
    let enabled: Bool
    private var lastArrival: TimeInterval
    private var peak: Float?

    init(enabled: Bool = true, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.enabled = enabled
        lastArrival = now
    }

    mutating func receive(_ sample: CMSampleBuffer, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0,
              let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        try? sample.withAudioBufferList { buffers, _ in
            receive(buffers, format: asbd, now: now)
        }
    }

    mutating func receive(_ buffer: AVAudioPCMBuffer, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard buffer.frameLength > 0 else { return }
        receive(UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList),
                format: buffer.format.streamDescription.pointee, now: now)
    }

    private mutating func receive(_ buffers: UnsafeMutableAudioBufferListPointer,
                                  format: AudioStreamBasicDescription, now: TimeInterval) {
        guard enabled, format.mFormatID == kAudioFormatLinearPCM else { return }
        var magnitude: Float = 0
        for audio in buffers {
            guard let data = audio.mData, audio.mDataByteSize > 0 else { continue }
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(audio.mDataByteSize))
            if format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 {
                var value: Float = 0
                let samples = bytes.bindMemory(to: Float.self)
                if let base = samples.baseAddress, samples.count > 0 {
                    vDSP_maxmgv(base, 1, &value, vDSP_Length(samples.count))
                }
                if value.isFinite { magnitude = max(magnitude, value) }
            } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 {
                for sample in bytes.bindMemory(to: Int16.self) {
                    magnitude = max(magnitude, abs(Float(sample)) / 32768)
                }
            } else if format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 32 {
                for sample in bytes.bindMemory(to: Int32.self) {
                    magnitude = max(magnitude, abs(Float(sample)) / 2147483648)
                }
            } else { return }
        }
        peak = min(magnitude, 1)
        lastArrival = now
    }

    func reading(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> AudioMeterReading {
        guard enabled else { return .disabled }
        guard now - lastArrival < 3 else { return .stopped }
        guard let peak else { return .waiting }
        return .level(now - lastArrival > 0.25 ? 0 : peak)
    }
}
