import CoreAudio
import Dispatch
import Synchronization

/// Core Audio and the processing queue each have one producer/consumer role.
/// The release/acquire cursor pairs publish initialized frames; a writer checks
/// the other cursor before reusing ring storage. HAL owns the fallback state.
final class InterfaceAudioPipeline: @unchecked Sendable {
    typealias Frame = InterfaceSoundRules.StereoFrame

    private static let capacity = 1 << 16
    private let router: InterfaceSoundRouter
    private let lookAhead: Int
    private let outputChannels: Int
    private let outputReady = Atomic<Bool>(false)
    private let activated = Atomic<Bool>(false)
    private let raw: UnsafeMutablePointer<Frame>
    private let processed: UnsafeMutablePointer<Frame>
    private let capturedEnd = Atomic<Int>(0)
    private let processedEnd = Atomic<Int>(0)
    private let controlQueue = DispatchQueue(label: "com.shawnrain.sfxback.interface-dsp", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var directFallback = false
    private var nextInputSampleTime: Double?

    let latencyFrames: Int
    let status: InterfaceSoundRouter.Status

    init(router: InterfaceSoundRouter, sampleRate: Double, bufferFrames: Int, outputChannels: Int) {
        self.router = router
        lookAhead = router.lookAhead
        self.outputChannels = outputChannels
        status = router.status
        latencyFrames = router.lookAhead + max(Int(sampleRate * 0.065), bufferFrames * 3)
        raw = .allocate(capacity: Self.capacity)
        raw.initialize(repeating: Frame(), count: Self.capacity)
        processed = .allocate(capacity: Self.capacity)
        processed.initialize(repeating: Frame(), count: Self.capacity)
    }

    var isOutputReady: Bool { outputReady.load(ordering: .acquiring) }

    func activate() { activated.store(true, ordering: .releasing) }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(250))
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
        guard !status.missedPlaybackDeadline.load(ordering: .relaxed),
              !status.incompatibleBuffers.load(ordering: .relaxed) else { return }
        var index = processedEnd.load(ordering: .relaxed)
        let available = capturedEnd.load(ordering: .acquiring)
        while index < available {
            let end = min(index + 128, available)
            while index < end {
                processed[slot(index)] = router.process(raw[slot(index)])
                index += 1
            }
            processedEnd.store(index, ordering: .releasing)
        }
    }

    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>, sampleTime: Double? = nil) {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let output = UnsafeMutableAudioBufferListPointer(output)
        let isActive = activated.load(ordering: .acquiring)
        guard let source = DeviceIO(input, allowMono: false),
              let destination = DeviceIO(output, allowMono: outputChannels == 1),
              source.count > 0, destination.count > 0 else {
            if isActive { status.incompatibleBuffers.store(true, ordering: .relaxed) }
            return
        }
        guard source.count == destination.count, destination.channels == outputChannels else {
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
            status.missedPlaybackDeadline.store(true, ordering: .relaxed)
            copyDirectly(source, to: destination)
            return
        }

        for index in 0 ..< source.count {
            raw[slot(begin + index)] = source.read(index)
        }
        capturedEnd.store(end, ordering: .releasing)

        let firstOutput = begin - latencyFrames
        let lastOutput = end - 1 - latencyFrames
        let published = processedEnd.load(ordering: .acquiring)
        if lastOutput >= 0, lastOutput + lookAhead >= published,
           !status.missedPlaybackDeadline.load(ordering: .relaxed) {
            // The unprocessed ring has the same delayed timeline as the processed
            // ring. It stays available until supervision releases the muted tap.
            status.framesMissingAtDeadline.store(lastOutput + lookAhead + 1 - published, ordering: .relaxed)
            status.missedPlaybackDeadline.store(true, ordering: .relaxed)
        }
        let bypass = status.missedPlaybackDeadline.load(ordering: .relaxed)
        for index in 0 ..< destination.count {
            let position = firstOutput + index
            if position < 0 {
                destination.write(Frame(), at: index)
            } else if bypass {
                destination.write(raw[slot(position)], at: index)
            } else {
                destination.write(processed[slot(position + lookAhead)], at: index)
            }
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
        let left: UnsafeMutablePointer<Float>
        let right: UnsafeMutablePointer<Float>
        let stride: Int
        let count: Int
        let channels: Int

        init?(_ buffers: UnsafeMutableAudioBufferListPointer, allowMono: Bool) {
            if allowMono, buffers.count == 1, buffers[0].mNumberChannels == 1, let data = buffers[0].mData {
                left = data.assumingMemoryBound(to: Float.self)
                right = left
                stride = 1
                count = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.stride
                channels = 1
            } else if buffers.count == 1, buffers[0].mNumberChannels == 2, let data = buffers[0].mData {
                left = data.assumingMemoryBound(to: Float.self)
                right = left + 1
                stride = 2
                count = Int(buffers[0].mDataByteSize) / (2 * MemoryLayout<Float>.stride)
                channels = 2
            } else if buffers.count == 2, buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
                      buffers[0].mDataByteSize == buffers[1].mDataByteSize,
                      let leftData = buffers[0].mData, let rightData = buffers[1].mData {
                left = leftData.assumingMemoryBound(to: Float.self)
                right = rightData.assumingMemoryBound(to: Float.self)
                stride = 1
                count = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.stride
                channels = 2
            } else { return nil }
        }

        func read(_ index: Int) -> Frame {
            Frame(left: left[index * stride], right: right[index * stride])
        }

        func write(_ frame: Frame, at index: Int) {
            if channels == 1 {
                left[index] = frame.left * 0.5 + frame.right * 0.5
            } else {
                left[index * stride] = frame.left
                right[index * stride] = frame.right
            }
        }
    }
}
