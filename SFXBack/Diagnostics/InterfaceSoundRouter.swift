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
        let originalStart: Int
        let replacementStart: Int
        let left: ChannelFit
        let right: ChannelFit
        var cutoff: Int? = nil
    }

    private struct Candidate {
        let rule: Int
        let start: Int
    }

    private struct ChannelFit {
        let center: Float
        let neighbor: Float
        let offset: Int

        var gain: Float { center + neighbor }
    }

    private struct FitSums {
        var centerEnergy = 0.0
        var neighborEnergy = 0.0
        var cross = 0.0
        var centerDot = 0.0
        var neighborDot = 0.0

        mutating func add(_ input: Float, center: Float, neighbor: Float) {
            let x = Double(center)
            let y = Double(neighbor)
            let z = Double(input)
            centerEnergy += x * x
            neighborEnergy += y * y
            cross += x * y
            centerDot += x * z
            neighborDot += y * z
        }

        func fit(offset: Int) -> (fit: ChannelFit, explained: Double) {
            let base = centerEnergy > 0.0000001 ? min(max(centerDot / centerEnergy, 0), 4) : 0
            let determinant = centerEnergy * neighborEnergy - cross * cross
            let centered = ChannelFit(center: Float(base), neighbor: 0, offset: 0)
            let baseExplained = base * (2 * centerDot - base * centerEnergy)
            guard determinant > 0.0000000001 else { return (centered, baseExplained) }

            let center = (neighborEnergy * centerDot - cross * neighborDot) / determinant
            let neighbor = (centerEnergy * neighborDot - cross * centerDot) / determinant
            guard center >= neighbor, neighbor > 0, center + neighbor <= 4 else {
                return (centered, baseExplained)
            }
            let explained = 2 * (center * centerDot + neighbor * neighborDot)
                - center * center * centerEnergy - 2 * center * neighbor * cross
                - neighbor * neighbor * neighborEnergy
            return (ChannelFit(center: Float(center), neighbor: Float(neighbor), offset: offset), explained)
        }
    }

    private let rules: InterfaceSoundRules
    let status: Status
    private var history: [Frame]
    private var probe: [Float]
    private var dotProducts: [Float]
    private var cursor = 0
    // Keep callback storage bounded without dropping the fifth overlapping effect.
    private static let maximumMatches = 16
    private static let interruptionWindow = 96
    private var matches: [Match] = []
    private var bypassFrames = 0
    private var framesUntilInterruptionCheck = 0

    init(rules: InterfaceSoundRules) {
        self.rules = rules
        status = Status(ruleNames: rules.rules.map(\.name))
        let length = rules.rules[0].fingerprint.count
        history = Array(repeating: Frame(), count: rules.lookAhead + 2 * rules.radius + length + 1)
        probe = Array(repeating: 0, count: length + 2 * rules.radius)
        dotProducts = Array(repeating: 0, count: 2 * rules.radius + 1)
        matches.reserveCapacity(Self.maximumMatches)
    }

    func process(_ input: Frame) -> Frame {
        history[cursor % history.count] = input
        let position = cursor - rules.lookAhead
        cursor += 1
        guard position >= 0 else { return Frame() }

        if framesUntilInterruptionCheck == 0 {
            detectQuietInterruptions(at: position)
            framesUntilInterruptionCheck = Self.interruptionWindow
        }
        framesUntilInterruptionCheck -= 1

        var result = history[position % history.count]
        var index = matches.count
        while index > 0 {
            index -= 1
            let active = matches[index]
            let rule = rules.rules[active.rule]
            let originalEnd = (active.cutoff ?? active.originalStart + rule.original.count) + rules.radius + 1
            let replacementEnd = active.cutoff.map { $0 + Self.interruptionWindow }
                ?? active.replacementStart + rule.replacement.count
            if position >= max(originalEnd, replacementEnd) {
                matches.remove(at: index)
            } else {
                removeOriginal(active, at: position, from: &result)
            }
        }

        if bypassFrames > 0 {
            bypassFrames -= 1
        } else if result.peak >= 0.00035, matches.count < Self.maximumMatches {
            // A failed probe can be reconsidered before the full look-ahead window expires.
            bypassFrames = max(1, rules.lookAhead / 8)
            if let candidate = identify(at: position, useResidual: true) {
                append(candidate, at: position, useResidual: true)
                removeOriginal(matches[matches.count - 1], at: position, from: &result)
            } else if !matches.isEmpty, let candidate = identify(at: position, useResidual: false) {
                // The native player may have replaced the previous sound instead of mixing.
                append(candidate, at: position, useResidual: false)
                detectInterruptedVoices(beforeLastAt: position)
                result = residual(at: position)
            }
        }

        for active in matches {
            let samples = rules.rules[active.rule].replacement
            let frame = position - active.replacementStart
            guard samples.indices.contains(frame) else { continue }
            let fade = active.cutoff.map { cutoff in
                max(0, 1 - Float(position - cutoff) / Float(Self.interruptionWindow))
            } ?? 1
            result.left += fade * active.left.gain * samples[frame].left
            result.right += fade * active.right.gain * samples[frame].right
        }
        return result
    }

    private func detectQuietInterruptions(at position: Int) {
        // Without a confirmed replacement sound, only actual silence proves there
        // is no source to subtract. A louder overlapping sound can mask correlation.
        guard !matches.isEmpty else { return }
        let silent = (0 ..< Self.interruptionWindow).allSatisfy {
            history[(position + $0) % history.count].peak < 0.00012
        }
        guard silent else { return }

        for slot in matches.indices {
            let active = matches[slot]
            guard active.cutoff == nil, position > active.originalStart + Self.interruptionWindow else { continue }
            let hasPredictedAudio = (0 ..< Self.interruptionWindow).contains {
                predictedOriginal(active, at: position + $0).peak > 0.002
            }
            if hasPredictedAudio { matches[slot].cutoff = position }
        }
    }

    private func detectInterruptedVoices(beforeLastAt position: Int) {
        let latest = matches[matches.count - 1]
        let rule = rules.rules[latest.rule]
        let sampleStart = latest.originalStart + rule.fingerprintStart
        for slot in 0 ..< matches.count - 1 {
            let previous = matches[slot]
            guard previous.cutoff == nil else { continue }
            var energy: Float = 0
            var dot: Float = 0
            for frame in sampleStart ..< sampleStart + rule.fingerprint.count {
                let expected = predictedOriginal(previous, at: frame)
                if frame < 0 { continue }
                var observed = history[frame % history.count]
                for other in matches.indices where other != slot {
                    removeOriginal(matches[other], at: frame, from: &observed)
                }
                energy += expected.left * expected.left + expected.right * expected.right
                dot += expected.left * observed.left + expected.right * observed.right
            }
            if energy > 0.0002, dot < energy * 0.18 {
                matches[slot].cutoff = max(position, latest.originalStart)
            }
        }
    }

    private func removeOriginal(_ active: Match, at position: Int, from result: inout Frame) {
        if let cutoff = active.cutoff, position >= cutoff { return }
        let expected = predictedOriginal(active, at: position)
        result.left -= expected.left
        result.right -= expected.right
    }

    private func predictedOriginal(_ active: Match, at position: Int) -> Frame {
        let samples = rules.rules[active.rule].original
        let index = position - active.originalStart
        var result = Frame()
        if samples.indices.contains(index) {
            result.left = active.left.center * samples[index].left
            result.right = active.right.center * samples[index].right
        }
        let leftNeighbor = index + active.left.offset
        if active.left.neighbor > 0, samples.indices.contains(leftNeighbor) {
            result.left += active.left.neighbor * samples[leftNeighbor].left
        }
        let rightNeighbor = index + active.right.offset
        if active.right.neighbor > 0, samples.indices.contains(rightNeighbor) {
            result.right += active.right.neighbor * samples[rightNeighbor].right
        }
        return result
    }

    private func residual(at position: Int) -> Frame {
        guard position >= 0 else { return Frame() }
        var result = history[position % history.count]
        for active in matches {
            removeOriginal(active, at: position, from: &result)
        }
        return result
    }

    /// Estimate the original separately on each channel. A two-sample fit removes
    /// residuals from sub-sample alignment while leaving unrelated audio in the mix.
    private func fittedMatch(_ candidate: Candidate, at position: Int, useResidual: Bool) -> Match {
        let rule = rules.rules[candidate.rule]
        var leftPrevious = FitSums()
        var leftNext = FitSums()
        var rightPrevious = FitSums()
        var rightNext = FitSums()
        for index in rule.fingerprintStart ..< rule.fingerprintStart + rule.fingerprint.count {
            let input = sample(at: candidate.start + index, useResidual: useResidual)
            let center = rule.original[index]
            let previous = index > 0 ? rule.original[index - 1] : Frame()
            let next = rule.original[index + 1]
            leftPrevious.add(input.left, center: center.left, neighbor: previous.left)
            leftNext.add(input.left, center: center.left, neighbor: next.left)
            rightPrevious.add(input.right, center: center.right, neighbor: previous.right)
            rightNext.add(input.right, center: center.right, neighbor: next.right)
        }

        let lp = leftPrevious.fit(offset: -1)
        let ln = leftNext.fit(offset: 1)
        let rp = rightPrevious.fit(offset: -1)
        let rn = rightNext.fit(offset: 1)
        return Match(
            rule: candidate.rule,
            originalStart: candidate.start,
            replacementStart: max(position, candidate.start),
            left: lp.explained > ln.explained ? lp.fit : ln.fit,
            right: rp.explained > rn.explained ? rp.fit : rn.fit
        )
    }

    private func sample(at position: Int, useResidual: Bool) -> Frame {
        guard position >= 0 else { return Frame() }
        return useResidual ? residual(at: position) : history[position % history.count]
    }

    private func append(_ candidate: Candidate, at position: Int, useResidual: Bool) {
        let match = fittedMatch(candidate, at: position, useResidual: useResidual)
        matches.append(match)
        status.lastRule.store(match.rule, ordering: .relaxed)
        _ = status.replacements.wrappingAdd(1, ordering: .relaxed)
    }

    private func identify(at position: Int, useResidual: Bool) -> Candidate? {
        let radius = rules.radius
        var previous = sample(at: position - radius - 1, useResidual: useResidual).mono
        var current = sample(at: position - radius, useResidual: useResidual).mono
        for index in probe.indices {
            let next = sample(at: position - radius + index + 1, useResidual: useResidual).mono
            probe[index] = InterfaceSoundRules.filtered(previous, current, next)
            previous = current
            current = next
        }

        var bestScore: Float = 0.94
        var best: Candidate?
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
                            let start = position - radius + shift - rule.fingerprintStart
                            let isDuplicate = matches.contains { active in
                                guard active.rule == index else { return false }
                                return abs(active.originalStart - start) <= radius / 3
                            }
                            guard !isDuplicate else { continue }
                            bestScore = score
                            best = Candidate(rule: index, start: start)
                        }
                    }
                }
            }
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
