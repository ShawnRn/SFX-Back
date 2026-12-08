import CoreAudio
import Dispatch
import Synchronization

struct StereoOutputMap: Equatable, Sendable {
    let channelCount: Int
    let left: Int
    let right: Int

    init?(channelCount: Int, preferred: (UInt32, UInt32)? = nil) {
        guard channelCount > 0 else { return nil }
        if channelCount == 1 {
            left = 0
            right = 0
        } else if let preferred {
            let l = Int(preferred.0) - 1
            let r = Int(preferred.1) - 1
            guard (0 ..< channelCount).contains(l), (0 ..< channelCount).contains(r), l != r else { return nil }
            left = l
            right = r
        } else {
            guard channelCount == 2 else { return nil }
            left = 0
            right = 1
        }
        self.channelCount = channelCount
    }

    static let stereo = StereoOutputMap(channelCount: 2)!
}

/// Core Audio and the processing queue each have one producer/consumer role.
/// The release/acquire cursor pairs publish initialized frames; a writer checks
/// the other cursor before reusing ring storage. HAL owns the fallback state.
final class InterfaceAudioPipeline: @unchecked Sendable {
    typealias Frame = InterfaceSoundRules.StereoFrame

    private struct Fallback {
        let firstFrame: Int
        let boundaryOffset: Frame
    }

    private static let capacity = 1 << 16
    private let router: InterfaceSoundRouter
    private let lookAhead: Int
    private let outputMap: StereoOutputMap
    private let outputBufferLayout: [Int]?
    private let transitionFrames: Int
    private let workerIntervalMicroseconds: Int
    private let outputReady = Atomic<Bool>(false)
    private let activated = Atomic<Bool>(false)
    private let raw: UnsafeMutablePointer<Frame>
    private let processed: UnsafeMutablePointer<Frame>
    private let capturedEnd = Atomic<Int>(0)
    private let processedEnd = Atomic<Int>(0)
    private let pendingProcessedAudioEnd = Atomic<Int>(0)
    private let controlQueue = DispatchQueue(label: "com.shawnrain.sfxback.interface-dsp", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var fallback: Fallback?
    private var directFallback = false
    private var lastAudibleInput = -1
    private var lastAudibleProcessed = -1
    private var nextInputSampleTime: Double?

    let latencyFrames: Int
    let status: InterfaceSoundRouter.Status

    init(
        router: InterfaceSoundRouter, sampleRate: Double, bufferFrames: Int,
        outputMap: StereoOutputMap, outputBufferLayout: [Int]? = nil
    ) {
        self.router = router
        lookAhead = router.lookAhead
        self.outputMap = outputMap
        self.outputBufferLayout = outputBufferLayout
        transitionFrames = max(1, Int(sampleRate * 0.002))
        // Target two polls per HAL buffer, bounded to 1–4 ms.
        // The 65 ms processing reserve and output timeline are unchanged.
        workerIntervalMicroseconds = Self.pollIntervalMicroseconds(sampleRate: sampleRate, bufferFrames: bufferFrames)
        status = router.status
        latencyFrames = router.lookAhead + max(Int(sampleRate * 0.065), bufferFrames * 3)
        raw = .allocate(capacity: Self.capacity)
        raw.initialize(repeating: Frame(), count: Self.capacity)
        processed = .allocate(capacity: Self.capacity)
        processed.initialize(repeating: Frame(), count: Self.capacity)
    }

    var isOutputReady: Bool { outputReady.load(ordering: .acquiring) }

    func activate() { activated.store(true, ordering: .releasing) }

    static func pollIntervalMicroseconds(sampleRate: Double, bufferFrames: Int) -> Int {
        max(1_000, min(4_000, Int(Double(bufferFrames) * 500_000 / sampleRate)))
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now(), repeating: .microseconds(workerIntervalMicroseconds),
                       leeway: .microseconds(min(500, workerIntervalMicroseconds / 4)))
        timer.setEventHandler { [weak self] in self?.processAvailable() }
        self.timer = timer
        timer.activate()
    }

    deinit {
        timer?.cancel()
        raw.deinitialize(count: Self.capacity)
        raw.deallocate()
        processed.deinitialize(count: Self.capacity)
        processed.deallocate()
    }

    // Only the processing queue calls this while HAL is active.
    func processAvailable() {
        guard !status.missedPlaybackDeadline.load(ordering: .acquiring),
              !status.incompatibleBuffers.load(ordering: .relaxed) else { return }
        var index = processedEnd.load(ordering: .relaxed)
        let available = capturedEnd.load(ordering: .acquiring)
        while index < available {
            let end = min(index + 128, available)
            while index < end {
                let frame = router.process(raw[slot(index)])
                processed[slot(index)] = frame
                if frame.peak > 0.00012 {
                    lastAudibleProcessed = index - lookAhead
                }
                index += 1
            }
            pendingProcessedAudioEnd.store(max(lastAudibleProcessed + 1, router.pendingReplacementEnd), ordering: .relaxed)
            processedEnd.store(index, ordering: .releasing)
        }
    }

    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>, sampleTime: Double? = nil) {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let output = UnsafeMutableAudioBufferListPointer(output)
        let isActive = activated.load(ordering: .acquiring)
        guard let source = DeviceIO(input, map: .stereo, layout: nil),
              let destination = DeviceIO(output, map: outputMap, layout: outputBufferLayout),
              source.count > 0, destination.count > 0 else {
            if isActive { status.incompatibleBuffers.store(true, ordering: .relaxed) }
            return
        }
        guard source.count == destination.count else {
            if isActive {
                status.incompatibleBuffers.store(true, ordering: .relaxed)
                copyDirectly(source, to: destination)
            }
            return
        }
        guard isActive else {
            // The tap is unmuted during startup. Prove playback can accept the
            // same layout without sending a second copy of the original sound.
            if !outputReady.load(ordering: .relaxed) {
                outputReady.store(true, ordering: .releasing)
            }
            return
        }

        if let sampleTime {
            if let expected = nextInputSampleTime, abs(sampleTime - expected) > 0.5 {
                _ = status.inputDiscontinuities.wrappingAdd(1, ordering: .relaxed)
            }
            nextInputSampleTime = sampleTime + Double(source.count)
        } else {
            nextInputSampleTime = nil
        }

        let begin = capturedEnd.load(ordering: .relaxed)
        let end = begin + source.count
        let completed = processedEnd.load(ordering: .acquiring)
        if directFallback || end - min(completed, max(0, begin - latencyFrames)) >= Self.capacity {
            directFallback = true
            copyDirectly(source, to: destination)
            // With no safe ring space remaining, this buffer already follows
            // the native timeline. The supervisor can release the tap now.
            status.nativeHandoffReady.store(true, ordering: .releasing)
            status.missedPlaybackDeadline.store(true, ordering: .releasing)
            return
        }

        for index in 0 ..< source.count {
            let frame = source.read(index)
            raw[slot(begin + index)] = frame
            if frame.peak > 0.00012 {
                lastAudibleInput = begin + index
            }
        }
        capturedEnd.store(end, ordering: .releasing)

        let firstOutput = begin - latencyFrames
        let lastOutput = end - 1 - latencyFrames
        let published = processedEnd.load(ordering: .acquiring)
        let readyThrough = published - lookAhead - 1
        var missingFrames = 0
        if fallback == nil, lastOutput >= 0, lastOutput > readyThrough {
            // Keep every frame the worker has already committed. Fall back to
            // the original on the same timeline starting with the first gap.
            let firstMissing = max(0, firstOutput, readyThrough + 1)
            let boundaryOffset: Frame
            if firstMissing > 0 {
                let previous = firstMissing - 1
                let done = processed[slot(previous + lookAhead)]
                let original = raw[slot(previous)]
                boundaryOffset = Frame(left: done.left - original.left, right: done.right - original.right)
            } else {
                boundaryOffset = Frame()
            }
            fallback = Fallback(firstFrame: firstMissing, boundaryOffset: boundaryOffset)
            missingFrames = lastOutput - firstMissing + 1
        }

        let fallback = self.fallback
        for index in 0 ..< destination.count {
            let position = firstOutput + index
            if position < 0 {
                destination.write(Frame(), at: index)
            } else if let fallback, position >= fallback.firstFrame {
                var original = raw[slot(position)]
                let elapsed = position - fallback.firstFrame
                if elapsed < transitionFrames {
                    // Decay the difference between the two streams without
                    // repeating or dropping samples at the handoff.
                    let fraction = 1 - Float(elapsed) / Float(transitionFrames)
                    original.left += fallback.boundaryOffset.left * fraction
                    original.right += fallback.boundaryOffset.right * fraction
                }
                destination.write(original, at: index)
            } else {
                destination.write(processed[slot(position + lookAhead)], at: index)
            }
        }
        if let fallback {
            // Wait for an entire quiet block after the crossover, with no
            // audible originals waiting in the ring for a future callback.
            let drained = firstOutput > lastAudibleInput
                && firstOutput >= fallback.firstFrame + transitionFrames
            status.nativeHandoffReady.store(drained, ordering: .releasing)
        } else {
            // A short native cue can be followed by a longer replacement.
            // Neither delayed originals nor a scheduled replacement may be
            // discarded by a manual handoff at a momentary quiet spot.
            let drained = firstOutput > lastAudibleInput
                && firstOutput >= pendingProcessedAudioEnd.load(ordering: .relaxed)
            status.nativeHandoffReady.store(drained, ordering: .releasing)
        }
        if missingFrames > 0 {
            status.framesMissingAtDeadline.store(missingFrames, ordering: .relaxed)
            status.missedPlaybackDeadline.store(true, ordering: .releasing)
        }
        _ = status.renderedFrames.wrappingAdd(UInt64(destination.count), ordering: .relaxed)
    }

    private func copyDirectly(_ source: DeviceIO, to destination: DeviceIO) {
        for index in 0 ..< min(source.count, destination.count) {
            destination.write(source.read(index), at: index)
        }
    }

    private func slot(_ index: Int) -> Int {
        index & (Self.capacity - 1)
    }

    private struct DeviceIO {
        private struct Channel {
            let pointer: UnsafeMutablePointer<Float>
            let stride: Int
            let count: Int

            func read(_ index: Int) -> Float { pointer[index * stride] }
            func write(_ sample: Float, _ index: Int) { pointer[index * stride] = sample }
        }

        private let left: Channel
        private let right: Channel
        private let mono: Bool
        var count: Int { left.count }

        init?(_ buffers: UnsafeMutableAudioBufferListPointer, map: StereoOutputMap, layout: [Int]?) {
            if let layout, buffers.count != layout.count { return nil }
            var first = 0
            var left: Channel?
            var right: Channel?
            for index in buffers.indices {
                let buffer = buffers[index]
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0, layout.map({ $0[index] == channels }) ?? true else { return nil }
                let end = first + channels
                let hasLeft = (first ..< end).contains(map.left)
                let hasRight = (first ..< end).contains(map.right)
                if hasLeft || hasRight {
                    guard let data = buffer.mData else { return nil }
                    let frameBytes = channels * MemoryLayout<Float>.stride
                    let bytes = Int(buffer.mDataByteSize)
                    guard bytes.isMultiple(of: frameBytes) else { return nil }
                    let samples = data.assumingMemoryBound(to: Float.self)
                    let count = bytes / frameBytes
                    if hasLeft {
                        left = Channel(pointer: samples + (map.left - first), stride: channels, count: count)
                    }
                    if hasRight {
                        right = Channel(pointer: samples + (map.right - first), stride: channels, count: count)
                    }
                }
                first = end
            }
            guard first == map.channelCount, let left, let right, left.count == right.count else { return nil }
            self.left = left
            self.right = right
            mono = map.channelCount == 1
        }

        func read(_ index: Int) -> Frame {
            Frame(left: left.read(index), right: right.read(index))
        }

        func write(_ frame: Frame, at index: Int) {
            if mono {
                left.write(frame.left * 0.5 + frame.right * 0.5, index)
            } else {
                left.write(frame.left, index)
                right.write(frame.right, index)
            }
        }
    }
}
