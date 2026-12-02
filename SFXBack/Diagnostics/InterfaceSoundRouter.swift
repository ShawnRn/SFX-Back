import Accelerate
import CoreAudio
import Synchronization

/// Owned by a single HAL I/O callback. The UI observes only the atomic counters.
final class InterfaceSoundRouter {
    typealias Frame = InterfaceSoundRules.StereoFrame

    final class Status: Sendable {
        let ruleNames: [String]
        let replacements = Atomic<UInt64>(0)
        let lastRule = Atomic<Int>(-1)
        let renderedFrames = Atomic<UInt64>(0)
        let incompatibleBuffers = Atomic<Bool>(false)

        init(ruleNames: [String]) {
            self.ruleNames = ruleNames
        }
    }

    private struct Match {
        let rule: Int
        var originalFrame: Int
        var replacementFrame = 0
        let gain: Float
    }

    private let rules: InterfaceSoundRules
    let status: Status
    private var history: [Frame]
    private var probe: [Float]
    private var dotProducts: [Float]
    private var cursor = 0
    private var match: Match?
    private var bypassFrames = 0

    init(rules: InterfaceSoundRules) {
        self.rules = rules
        status = Status(ruleNames: rules.rules.map(\.name))
        let length = rules.rules[0].fingerprint.count
        history = Array(repeating: Frame(), count: rules.lookAhead + 2 * rules.radius + length + 1)
        probe = Array(repeating: 0, count: length + 2 * rules.radius)
        dotProducts = Array(repeating: 0, count: 2 * rules.radius + 1)
    }

    func process(_ input: Frame) -> Frame {
        history[cursor % history.count] = input
        let position = cursor - rules.lookAhead
        cursor += 1
        guard position >= 0 else { return Frame() }

        let delayed = history[position % history.count]
        if bypassFrames > 0 {
            bypassFrames -= 1
        } else if match == nil, delayed.peak >= 0.00035 {
            match = identify(at: position)
            bypassFrames = rules.lookAhead
        }
        guard var active = match else { return delayed }

        let rule = rules.rules[active.rule]
        let original = rule.original.indices.contains(active.originalFrame) ? rule.original[active.originalFrame] : Frame()
        let replacement = rule.replacement.indices.contains(active.replacementFrame) ? rule.replacement[active.replacementFrame] : Frame()
        active.originalFrame += 1
        active.replacementFrame += 1
        match = active.originalFrame < rule.original.count || active.replacementFrame < rule.replacement.count ? active : nil
        return Frame(
            left: delayed.left + active.gain * (replacement.left - original.left),
            right: delayed.right + active.gain * (replacement.right - original.right)
        )
    }

    private func mono(at position: Int) -> Float {
        position >= 0 ? history[position % history.count].mono : 0
    }

    private func identify(at position: Int) -> Match? {
        let radius = rules.radius
        for index in probe.indices {
            let offset = position - radius + index
            probe[index] = InterfaceSoundRules.filtered(mono(at: offset - 1), mono(at: offset), mono(at: offset + 1))
        }

        var bestScore: Float = 0.94
        var best: Match?
        for (index, rule) in rules.rules.enumerated() {
            let length = vDSP_Length(rule.fingerprint.count)
            probe.withUnsafeBufferPointer { samples in
                rule.fingerprint.withUnsafeBufferPointer { reference in
                    guard let samples = samples.baseAddress, let reference = reference.baseAddress else { return }
                    vDSP_conv(samples, 1, reference, 1, &dotProducts, 1, vDSP_Length(dotProducts.count), length)
                    var firstEnergy: Float = 0
                    vDSP_svesq(samples, 1, &firstEnergy, length)
                    var energy = Double(firstEnergy)
                    for (shift, dot) in dotProducts.enumerated() {
                        if shift > 0 {
                            let leaving = Double(samples[shift - 1])
                            let entering = Double(samples[shift + Int(length) - 1])
                            energy += entering * entering - leaving * leaving
                        }
                        let score = energy > 0.000001 ? dot / Float(sqrt(energy)) : 0
                        if score > bestScore {
                            bestScore = score
                            best = Match(
                                rule: index, originalFrame: rule.fingerprintStart + radius - shift,
                                gain: min(dot / rule.fingerprintNorm, 4)
                            )
                        }
                    }
                }
            }
        }
        if let best {
            status.lastRule.store(best.rule, ordering: .relaxed)
            _ = status.replacements.wrappingAdd(1, ordering: .relaxed)
        }
        return best
    }

    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let output = UnsafeMutableAudioBufferListPointer(output)
        guard let source = StereoIO(input), let destination = StereoIO(output), source.count == destination.count else {
            status.incompatibleBuffers.store(true, ordering: .relaxed)
            // Keep sound available on standard buffers even if the stream sizes temporarily differ.
            if let source = StereoIO(input), let destination = StereoIO(output) {
                for frame in 0 ..< min(source.count, destination.count) {
                    destination.write(source.read(frame), at: frame)
                }
            }
            return
        }

        for index in 0 ..< source.count {
            destination.write(process(source.read(index)), at: index)
        }
        _ = status.renderedFrames.wrappingAdd(UInt64(source.count), ordering: .relaxed)
    }

    private struct StereoIO {
        let left: UnsafeMutablePointer<Float>
        let right: UnsafeMutablePointer<Float>
        let stride: Int
        let count: Int

        init?(_ buffers: UnsafeMutableAudioBufferListPointer) {
            if buffers.count == 1, buffers[0].mNumberChannels == 2, let data = buffers[0].mData {
                left = data.assumingMemoryBound(to: Float.self)
                right = left + 1
                stride = 2
                count = Int(buffers[0].mDataByteSize) / (2 * MemoryLayout<Float>.stride)
            } else if buffers.count == 2, buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
                      buffers[0].mDataByteSize == buffers[1].mDataByteSize,
                      let leftData = buffers[0].mData, let rightData = buffers[1].mData {
                left = leftData.assumingMemoryBound(to: Float.self)
                right = rightData.assumingMemoryBound(to: Float.self)
                stride = 1
                count = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.stride
            } else { return nil }
        }

        func read(_ index: Int) -> Frame {
            Frame(left: left[index * stride], right: right[index * stride])
        }

        func write(_ frame: Frame, at index: Int) {
            left[index * stride] = frame.left
            right[index * stride] = frame.right
        }
    }
}
