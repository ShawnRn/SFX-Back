import Accelerate
import CoreAudio
import Synchronization

final class PeakMeter: Sendable {
    private let peakBits = Atomic<UInt32>(0)
    private let callbacks = Atomic<UInt64>(0)
    private let audibleBuffers = Atomic<UInt64>(0)

    func measure(_ input: UnsafePointer<AudioBufferList>) {
        // Core Audio owns these buffers. Measure them before returning.
        var peak: Float = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            guard let data = buffer.mData, count > 0 else { continue }
            var channelPeak: Float = 0
            vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &channelPeak, vDSP_Length(count))
            peak = max(peak, channelPeak)
        }

        if peak.isFinite, peak > 0.0001 {
            peakBits.store(max(peakBits.load(ordering: .relaxed), peak.bitPattern), ordering: .relaxed)
            _ = audibleBuffers.wrappingAdd(1, ordering: .relaxed)
        }
        _ = callbacks.wrappingAdd(1, ordering: .relaxed)
    }

    var peak: Float {
        Float(bitPattern: peakBits.load(ordering: .relaxed))
    }

    var callbackCount: UInt64 {
        callbacks.load(ordering: .relaxed)
    }

    var audibleBufferCount: UInt64 {
        audibleBuffers.load(ordering: .relaxed)
    }
}
