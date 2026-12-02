import Accelerate
import Dispatch
import Synchronization

/// Owned by the audio processing queue. The UI observes only the atomic counters.
final class InterfaceSoundRouter {
    typealias Frame = InterfaceSoundRules.StereoFrame

    final class Status: Sendable {
        final class Counter: Sendable {
            let value = Atomic<UInt64>(0)
        }

        let ruleNames: [String]
        let ruleCounts: [Counter]
        let replacements = Atomic<UInt64>(0)
        let lastRule = Atomic<Int>(-1)
        let lastFinderOperationAt = Atomic<UInt64>(0)
        let renderedFrames = Atomic<UInt64>(0)
        let incompatibleBuffers = Atomic<Bool>(false)
        let missedPlaybackDeadline = Atomic<Bool>(false)
        let nativeHandoffReady = Atomic<Bool>(false)
        let framesMissingAtDeadline = Atomic<Int>(0)
        let inputDiscontinuities = Atomic<UInt64>(0)

        init(ruleNames: [String]) {
            self.ruleNames = ruleNames
            ruleCounts = ruleNames.map { _ in Counter() }
        }
    }

    private struct Match {
        let rule: Int
        let originalStart: Int
        let replacementStart: Int
        let left: ChannelFit
        let right: ChannelFit
        var cutoff: Int? = nil
        var tail: TailGain? = nil
        var phase: PhaseFit? = nil
        var phaseTransition: PhaseTransition? = nil
    }

    private struct PhaseTransition {
        let phase: PhaseFit?
        let gain: TailGain?
        let start: Int
    }

    private struct PhaseFit {
        let steps: Int
        let gain: Frame

        var offset: Int { steps >= 0 ? steps / phaseCount : (steps - phaseCount + 1) / phaseCount }
        var phase: Int { steps - offset * phaseCount }
    }

    private struct TailGain {
        let from: Frame
        let to: Frame
        let start: Int

        func at(_ frame: Int) -> Frame {
            let t = min(max(Float(frame - start) / Float(InterfaceSoundRouter.interruptionWindow), 0), 1)
            return Frame(left: from.left + (to.left - from.left) * t, right: from.right + (to.right - from.right) * t)
        }
    }

    private struct TailProjection {
        var originalEnergy = 0.0
        var capturedEnergy = 0.0
        var dot = 0.0

        mutating func add(original: Float, captured: Float) {
            let a = Double(original)
            let b = Double(captured)
            originalEnergy += a * a
            capturedEnergy += b * b
            dot += a * b
        }

        var similarity: Double {
            let energy = originalEnergy * capturedEnergy
            return energy > 0.000000000001 ? dot / sqrt(energy) : 0
        }

        func gain(previous: Float) -> Float {
            guard originalEnergy > 0.000001, capturedEnergy > 0.000001, dot > 0 else { return previous }
            // Only revise the matched component when the remaining waveform
            // still strongly resembles the same source on this channel.
            let ratio = dot / originalEnergy
            guard similarity >= 0.82, (0.12 ... 3).contains(ratio) else { return previous }
            return Float(ratio)
        }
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

    private static let phaseCount = 16
    private let phases: [[[Frame]]]
    private let rules: InterfaceSoundRules
    var lookAhead: Int { rules.lookAhead }
    let status: Status
    private var history: [Frame]
    private var probe: [Float]
    private var probeNorms: [Float]
    private var dotProducts: [Float]
    private var cursor = 0
    // Keep callback storage bounded without dropping the fifth overlapping effect.
    private static let maximumMatches = 16
    private static let interruptionWindow = 96
    private var matches: [Match] = []
    private var bypassFrames = 0
    private var failedProbes = 0
    private var framesUntilInterruptionCheck = 0
    private var nextTailSlot = 0
    private var nextPhaseSlot = 0
    private var phaseUpdateFrames = 0
    private var fitInput: [Frame]

    init(rules: InterfaceSoundRules) {
        self.rules = rules
        phases = Self.makePhaseBank(rules)
        fitInput = Array(repeating: Frame(), count: rules.rules[0].fingerprint.count)
        status = Status(ruleNames: rules.rules.map(\.name))
        let length = rules.rules[0].fingerprint.count
        history = Array(repeating: Frame(), count: rules.lookAhead + 2 * rules.radius + length + 1)
        probe = Array(repeating: 0, count: length + 2 * rules.radius)
        probeNorms = Array(repeating: 0, count: 2 * rules.radius + 1)
        dotProducts = Array(repeating: 0, count: 2 * rules.radius + 1)
        matches.reserveCapacity(Self.maximumMatches)
    }

    private static func makePhaseBank(_ rules: InterfaceSoundRules) -> [[[Frame]]] {
        func sinc(_ value: Double) -> Double {
            abs(value) < 1e-8 ? 1 : sin(.pi * value) / (.pi * value)
        }
        let radius = 6
        let kernels = (1 ..< phaseCount).map { phase in
            (-radius ... radius).map { tap -> Float in
                let offset = Double(phase) / Double(phaseCount) - Double(tap)
                return Float(sinc(offset) * sinc(offset / Double(radius + 1)))
            }
        }
        return rules.rules.map { rule in
            [rule.original] + kernels.map { coefficients in
                rule.original.indices.map { index in
                    var sample = Frame()
                    for tap in -radius ... radius {
                        let source = index + tap
                        guard rule.original.indices.contains(source) else { continue }
                        sample.left += coefficients[tap + radius] * rule.original[source].left
                        sample.right += coefficients[tap + radius] * rule.original[source].right
                    }
                    return sample
                }
            }
        }
    }

    // Read by the same processing queue that calls process(_:).
    var pendingReplacementEnd: Int {
        matches.reduce(0) { max($0, replacementEnd(for: $1)) }
    }

    private func replacementEnd(for match: Match) -> Int {
        let naturalEnd = match.replacementStart + rules.rules[match.rule].replacement.count
        if let cutoff = match.cutoff {
            return min(naturalEnd, cutoff + Self.interruptionWindow)
        }
        return naturalEnd
    }

    func process(_ input: Frame) -> Frame {
        history[cursor % history.count] = input
        let position = cursor - rules.lookAhead
        cursor += 1
        guard position >= 0 else { return Frame() }

        if framesUntilInterruptionCheck == 0 {
            detectQuietInterruptions(at: position)
            refreshTailGains(at: position)
            framesUntilInterruptionCheck = Self.interruptionWindow
        }
        framesUntilInterruptionCheck -= 1
        if phaseUpdateFrames == 0 {
            refreshPhase(at: position)
            phaseUpdateFrames = max(1, rules.lookAhead / 15)
        }
        phaseUpdateFrames -= 1

        var result = history[position % history.count]
        var index = matches.count
        while index > 0 {
            index -= 1
            let active = matches[index]
            let rule = rules.rules[active.rule]
            let originalEnd = (active.cutoff ?? active.originalStart + rule.original.count) + rules.radius + 1
            if position >= max(originalEnd, replacementEnd(for: active)) {
                matches.remove(at: index)
            } else {
                removeOriginal(active, at: position, from: &result)
            }
        }

        if bypassFrames > 0 {
            bypassFrames -= 1
        } else if matches.count < Self.maximumMatches {
            let lead = rules.lookAhead / 5
            let preview = residual(at: position + lead)
            if preview.peak >= 0.00014 {
                // Confirm a new onset before its first frame reaches playback.
                let searchRadius = min(rules.radius, rules.lookAhead - lead - rules.rules[0].fingerprint.count)
                replaceIfRecognized(at: position, searchAt: position + lead, radius: searchRadius, result: &result)
            } else if result.peak >= 0.00035 {
                replaceIfRecognized(at: position, searchAt: position, radius: rules.radius, result: &result)
            } else {
                failedProbes = 0
                bypassFrames = max(1, rules.lookAhead / 60)
            }
        }

        for active in matches {
            let samples = rules.rules[active.rule].replacement
            let frame = position - active.replacementStart
            guard samples.indices.contains(frame) else { continue }
            let fade: Float = active.cutoff.map { cutoff in
                let elapsed = max(0, position - cutoff)
                return max(0, 1 - Float(elapsed) / Float(Self.interruptionWindow))
            } ?? 1
            result.left += fade * active.left.gain * samples[frame].left
            result.right += fade * active.right.gain * samples[frame].right
        }
        return result
    }

    private func replaceIfRecognized(at position: Int, searchAt: Int, radius: Int, result: inout Frame) {
        let interval = max(1, rules.lookAhead / 8)
        if let match = confirmedMatch(at: position, searchAt: searchAt, radius: radius, useResidual: true) {
            failedProbes = 0
            bypassFrames = interval
            append(match)
            removeOriginal(match, at: position, from: &result)
        } else if !matches.isEmpty,
                  let match = confirmedMatch(at: position, searchAt: searchAt, radius: radius, useResidual: false) {
            // The native player may have replaced the previous sound instead of mixing.
            failedProbes = 0
            bypassFrames = interval
            append(match)
            detectInterruptedVoices(beforeLastAt: position)
            result = residual(at: position)
        } else {
            // A sustained unrelated sound should not keep the worker running both searches.
            failedProbes = min(failedProbes + 1, 3)
            bypassFrames = interval * failedProbes
        }
    }

    private func detectQuietInterruptions(at position: Int) {
        // Without a confirmed replacement sound, only actual silence proves there
        // is no source to subtract. A louder overlapping sound can mask correlation.
        guard !matches.isEmpty else { return }
        let quietWindow = max(Self.interruptionWindow, rules.lookAhead / 7)
        let silent = (0 ..< quietWindow).allSatisfy {
            history[(position + $0) % history.count].peak < 0.00012
        }
        guard silent else { return }

        for slot in matches.indices {
            let active = matches[slot]
            guard active.cutoff == nil, position > active.originalStart + Self.interruptionWindow else { continue }
            let hasPredictedAudio = (0 ..< quietWindow).contains {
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

    private func refreshTailGains(at position: Int) {
        let window = max(Self.interruptionWindow, rules.lookAhead / 6)
        for offset in matches.indices {
            let slot = (nextTailSlot + offset) % matches.count
            let match = matches[slot]
            guard match.cutoff == nil else { continue }
            let rule = rules.rules[match.rule]
            let end = match.originalStart + rule.original.count
            let replacementEnd = match.replacementStart + rule.replacement.count
            guard end > replacementEnd,
                  position >= replacementEnd - 3 * window,
                  position < end else { continue }

            var left = TailProjection()
            var right = TailProjection()
            // Center the analysis on the samples being emitted and use the
            // existing look-ahead to track the decay before it becomes audible.
            let first = max(match.originalStart, position - window / 2)
            let last = min(end, position + window / 2)
            for frame in first ..< last {
                let expected = predictedOriginal(match, at: frame)
                var observed = history[frame % history.count]
                for other in matches.indices where other != slot {
                    removeOriginal(matches[other], at: frame, from: &observed)
                }
                left.add(original: expected.left, captured: observed.left)
                right.add(original: expected.right, captured: observed.right)
            }
            let previous = match.tail?.at(position) ?? Frame(left: 1, right: 1)
            let next = Frame(left: left.gain(previous: previous.left), right: right.gain(previous: previous.right))
            matches[slot].tail = TailGain(from: previous, to: next, start: position)
            // Bound the extra fit to one voice per interval during a burst.
            nextTailSlot = (slot + 1) % matches.count
            return
        }
    }

    private func removeOriginal(_ active: Match, at position: Int, from result: inout Frame) {
        if let cutoff = active.cutoff, position >= cutoff { return }
        var expected = predictedOriginal(active, at: position)
        if let gain = active.tail?.at(position) {
            expected.left *= gain.left
            expected.right *= gain.right
        }
        if let transition = active.phaseTransition, position < transition.start + Self.interruptionWindow {
            var previous = predictedOriginal(active, using: transition.phase, at: position)
            if let gain = transition.gain?.at(position) {
                previous.left *= gain.left
                previous.right *= gain.right
            }
            let t = max(0, Float(position - transition.start) / Float(Self.interruptionWindow))
            expected.left = previous.left + (expected.left - previous.left) * t
            expected.right = previous.right + (expected.right - previous.right) * t
        }
        result.left -= expected.left
        result.right -= expected.right
    }

    private func predictedOriginal(_ active: Match, at position: Int) -> Frame {
        predictedOriginal(active, using: active.phase, at: position)
    }

    private func predictedOriginal(_ active: Match, using phase: PhaseFit?, at position: Int) -> Frame {
        if let fit = phase {
            let samples = phases[active.rule][fit.phase]
            let index = position - active.originalStart + fit.offset
            guard samples.indices.contains(index) else { return Frame() }
            return Frame(left: samples[index].left * fit.gain.left, right: samples[index].right * fit.gain.right)
        }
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
    private func refreshPhase(at position: Int) {
        let window = max(96, rules.lookAhead / 7)
        for offset in matches.indices {
            let slot = (nextPhaseSlot + offset) % matches.count
            let match = matches[slot]
            let age = position - match.originalStart
            let end = rules.rules[match.rule].original.count
            guard match.cutoff == nil, age >= 2 * window, age < end else { continue }
            let start = age - window
            for index in 0 ..< window {
                let timeline = match.originalStart + start + index
                var input = history[timeline % history.count]
                for other in matches.indices where other != slot {
                    removeOriginal(matches[other], at: timeline, from: &input)
                }
                fitInput[index] = input
            }
            if let fit = bestPhase(for: match, start: start, count: window, initial: false) {
                // This fit includes the source level. Re-estimate the tail
                // scale on its own next pass rather than applying it twice.
                matches[slot].phaseTransition = PhaseTransition(phase: match.phase, gain: match.tail, start: position)
                matches[slot].phase = fit
                matches[slot].tail = nil
            }
            nextPhaseSlot = (slot + 1) % matches.count
            return
        }
    }

    private func bestPhase(for match: Match, start: Int, count: Int, initial: Bool) -> PhaseFit? {
        var totalEnergy: Double = 0
        var baselineError: Double = 0
        for index in 0 ..< count {
            let seen = fitInput[index]
            var predicted = Frame()
            removeOriginal(match, at: match.originalStart + start + index, from: &predicted)
            let errorLeft = Double(seen.left + predicted.left)
            let errorRight = Double(seen.right + predicted.right)
            totalEnergy += Double(seen.left) * Double(seen.left) + Double(seen.right) * Double(seen.right)
            baselineError += errorLeft * errorLeft + errorRight * errorRight
        }
        guard totalEnergy > 0.00002, baselineError > totalEnergy * 0.00001 else { return nil }

        let baseLeft = match.left.gain
        let baseRight = match.right.gain
        let baselinePhase = baseLeft > 0.001 ? Float(match.left.offset) * match.left.neighbor / baseLeft : 0
        let center = match.phase?.steps ?? Int((baselinePhase * Float(Self.phaseCount)).rounded())
        let radius = initial ? 6 : 3
        var bestError = min(baselineError * 0.93, totalEnergy * (initial ? 0.045 : 0.025))
        var best: PhaseFit?
        for steps in (center - radius) ... (center + radius) where abs(steps) <= 2 * Self.phaseCount {
            let geometry = PhaseFit(steps: steps, gain: Frame())
            let samples = phases[match.rule][geometry.phase]
            var left = TailProjection()
            var right = TailProjection()
            for index in 0 ..< count {
                let original = start + index + geometry.offset
                let sample = samples.indices.contains(original) ? samples[original] : Frame()
                let observed = fitInput[index]
                left.add(original: sample.left, captured: observed.left)
                right.add(original: sample.right, captured: observed.right)
            }
            guard left.originalEnergy > 0.00000001, right.originalEnergy > 0.00000001 else { continue }
            let gainL = left.dot / left.originalEnergy
            let gainR = right.dot / right.originalEnergy
            let minScale = initial ? 0.55 : 0.70
            let maxScale = initial ? 1.65 : 1.45
            guard (Double(baseLeft) * minScale ... Double(baseLeft) * maxScale).contains(gainL),
                  (Double(baseRight) * minScale ... Double(baseRight) * maxScale).contains(gainR) else { continue }
            let error = totalEnergy - gainL * left.dot - gainR * right.dot
            if error < bestError {
                bestError = error
                best = PhaseFit(steps: steps, gain: Frame(left: Float(gainL), right: Float(gainR)))
            }
        }
        return best
    }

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
        var match = Match(
            rule: candidate.rule,
            originalStart: candidate.start,
            replacementStart: max(position, candidate.start),
            left: lp.explained > ln.explained ? lp.fit : ln.fit,
            right: rp.explained > rn.explained ? rp.fit : rn.fit
        )
        for index in 0 ..< rule.fingerprint.count {
            fitInput[index] = sample(at: candidate.start + rule.fingerprintStart + index, useResidual: useResidual)
        }
        match.phase = bestPhase(for: match, start: rule.fingerprintStart, count: rule.fingerprint.count, initial: true)
        return match
    }

    private func sample(at position: Int, useResidual: Bool) -> Frame {
        guard position >= 0 else { return Frame() }
        return useResidual ? residual(at: position) : history[position % history.count]
    }

    private func confirmedMatch(at position: Int, searchAt: Int, radius: Int, useResidual: Bool) -> Match? {
        guard let candidate = identify(at: searchAt, radius: radius, useResidual: useResidual) else { return nil }
        let candidateRule = rules.rules[candidate.rule]
        let available = cursor - candidate.start
        let confirmationLength = candidateRule.isFinderOperationCue
            ? rules.minimumConfirmationFrames : rules.lookAhead * 5 / 6
        let sampleCount = min(candidateRule.original.count, available, confirmationLength)
        guard sampleCount >= rules.minimumConfirmationFrames else { return nil }

        let match = fittedMatch(candidate, at: position, useResidual: useResidual)
        if !useResidual, rawStillMatchesAnExistingVoice(at: candidate.start, count: sampleCount) {
            return nil
        }

        // The short onset search can confuse the repeated oscillations in a
        // reverb tail with a new effect. Confirm the stereo waveform beyond
        // the strongest search segment before adding another playback voice.
        var projection = TailProjection()
        for offset in 0 ..< sampleCount {
            let frame = candidate.start + offset
            let expected = predictedOriginal(match, at: frame)
            let observed = sample(at: frame, useResidual: useResidual)
            projection.add(original: expected.left, captured: observed.left)
            projection.add(original: expected.right, captured: observed.right)
        }
        guard projection.similarity >= 0.91 else { return nil }
        return match
    }

    private func rawStillMatchesAnExistingVoice(at start: Int, count: Int) -> Bool {
        for active in matches where active.cutoff == nil {
            let end = active.originalStart + rules.rules[active.rule].original.count
            guard max(start, active.originalStart) < min(start + count, end) else { continue }
            var projection = TailProjection()
            for offset in 0 ..< count {
                let frame = start + offset
                let expected = predictedOriginal(active, at: frame)
                let observed = sample(at: frame, useResidual: false)
                projection.add(original: expected.left, captured: observed.left)
                projection.add(original: expected.right, captured: observed.right)
            }
            if projection.similarity >= 0.88 { return true }
        }
        return false
    }

    private func append(_ match: Match) {
        matches.append(match)
        status.lastRule.store(match.rule, ordering: .relaxed)
        if rules.rules[match.rule].isFinderOperationCue {
            status.lastFinderOperationAt.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        }
        _ = status.ruleCounts[match.rule].value.wrappingAdd(1, ordering: .relaxed)
        _ = status.replacements.wrappingAdd(1, ordering: .relaxed)
    }

    private func identify(at position: Int, radius: Int, useResidual: Bool) -> Candidate? {
        let numberOfShifts = 2 * radius + 1
        let fingerprintLength = rules.rules[0].fingerprint.count
        let probeLength = fingerprintLength + 2 * radius
        var previous = sample(at: position - radius - 1, useResidual: useResidual).mono
        var current = sample(at: position - radius, useResidual: useResidual).mono
        for index in 0 ..< probeLength {
            let next = sample(at: position - radius + index + 1, useResidual: useResidual).mono
            probe[index] = InterfaceSoundRules.filtered(previous, current, next)
            previous = current
            current = next
        }

        var bestScore: Float = 0.94
        var best: Candidate?
        probe.withUnsafeBufferPointer { buffer in
            guard let samples = buffer.baseAddress else { return }
            // Every rule uses the same window length and shares these input norms.
            var firstEnergy: Float = 0
            vDSP_svesq(samples, 1, &firstEnergy, vDSP_Length(fingerprintLength))
            var energy = Double(firstEnergy)
            probeNorms[0] = energy > 0.000001 ? Float(sqrt(energy)) : 0
            for shift in 1 ..< numberOfShifts {
                let leaving = Double(samples[shift - 1])
                let entering = Double(samples[shift + fingerprintLength - 1])
                energy += entering * entering - leaving * leaving
                probeNorms[shift] = energy > 0.000001 ? Float(sqrt(energy)) : 0
            }

            for (index, rule) in rules.rules.enumerated() {
                rule.fingerprint.withUnsafeBufferPointer { reference in
                    guard let reference = reference.baseAddress else { return }
                    vDSP_conv(
                        samples, 1, reference, 1, &dotProducts, 1,
                        vDSP_Length(numberOfShifts), vDSP_Length(fingerprintLength)
                    )
                    for shift in 0 ..< numberOfShifts {
                        let norm = probeNorms[shift]
                        let score = norm > 0 ? dotProducts[shift] / norm : 0
                        if score > bestScore {
                            let start = position - radius + shift - rule.fingerprintStart
                            let isDuplicate = matches.contains { active in
                                guard active.rule == index else { return false }
                                return abs(active.originalStart - start) <= radius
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
}
