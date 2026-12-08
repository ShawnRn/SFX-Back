import CoreAudio
import Foundation

@main
struct InterfaceAudioRegression {
    typealias Frame = InterfaceSoundRules.StereoFrame
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fatalError("Pass the local Catalina sound pack directory.")
        }
        let pack = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        try testPackManifest(from: pack)
        for rate in [44_100.0, 48_000.0] {
            let rules = try InterfaceSoundRules(pack: pack, sampleRate: rate)
            guard let mount = rules.rules.first(where: { $0.name == "卷挂载" }),
                  let trash = rules.rules.first(where: { $0.name == "拖到废纸篓" }) else {
                fatalError("The regression requires both system samples and their Catalina counterparts.")
            }
            let prefix = Int(rate * 0.095)
            let interval = Int(rate * 0.093)

            for interrupted in [false, true] {
                var input = Array(repeating: Frame(), count: prefix + 8 * interval + Int(rate * 1.5))
                for event in 0..<8 {
                    let wave = (event % 2 == 0 ? mount : trash).original
                    let start = prefix + event * interval
                    let count = interrupted && event != 7 ? min(interval, wave.count) : wave.count
                    for frame in 0..<count {
                        input[start + frame].left += wave[frame].left * 0.72
                        input[start + frame].right += wave[frame].right * 0.66
                    }
                }
                let router = InterfaceSoundRouter(rules: rules)
                for frame in input { _ = router.process(frame) }
                let count = router.status.replacements.load(ordering: .relaxed)
                print(Int(rate), interrupted ? "interrupted" : "overlapping", count, "of 8")
                precondition(count == 8)
                if !interrupted { testClockDrift(input, rules: rules, sampleRate: rate) }
            }

            for interval in [45, 50, 55] {
                testFinderBurst(rules: rules, sample: mount, sampleRate: rate, interval: interval, interrupted: true)
                testFinderBurst(rules: rules, sample: mount, sampleRate: rate, interval: interval, interrupted: false)
            }
            let cutoff = Int(rate * 0.230)
            let router = InterfaceSoundRouter(rules: rules)
            var maxTail: Float = 0
            for frame in 0..<Int(rate * 1.4) {
                let input = frame < cutoff ? mount.original[frame] : Frame()
                let output = router.process(input)
                if frame > rules.lookAhead + cutoff + Int(rate * 0.015) {
                    maxTail = max(maxTail, output.peak)
                }
            }
            print(Int(rate), "interrupt residual", maxTail)
            precondition(maxTail < 0.00001)

            let unknown = try InterfaceSoundRules.frames(at: pack.appending(path: "Alerts/Funk.aiff"), sampleRate: rate)
            let passThrough = InterfaceSoundRouter(rules: rules)
            let input = unknown + Array(repeating: Frame(), count: rules.lookAhead)
            let output = input.map(passThrough.process).dropFirst(rules.lookAhead)
            precondition(passThrough.status.replacements.load(ordering: .relaxed) == 0)
            for (actual, original) in zip(output, unknown) {
                precondition(actual.left == original.left && actual.right == original.right)
            }
            testScreenshotTail(rules: rules, sampleRate: rate)
            testScreenshotLookalike(rules: rules, sampleRate: rate)
            testRecognizedOnset(rules: rules, sampleRate: rate)
            try testSiriSamples(rules: rules, sampleRate: rate)
            testPipeline(rules: rules, sampleRate: rate)
            testTimedWorker(rules: rules, sampleRate: rate)
            testPartialDeadlineFallback(rules: rules, sampleRate: rate)
            testFallbackDrain(rules: rules, sampleRate: rate)
            testMultichannelOutput(rules: rules, sampleRate: rate, stallWorker: false)
            testMultichannelOutput(rules: rules, sampleRate: rate, stallWorker: true)
        }
    }

    private static func testPackManifest(from legacy: URL) throws {
        let fm = FileManager.default
        let pack = fm.temporaryDirectory.appending(path: "sfxback-manifest-\(UUID())", directoryHint: .isDirectory)
        try fm.createDirectory(at: pack, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: pack) }
        try fm.copyItem(at: legacy.appending(path: "SystemSounds"), to: pack.appending(path: "SystemSounds"))
        let custom = pack.appending(path: "User Samples", directoryHint: .isDirectory)
        try fm.createDirectory(at: custom, withIntermediateDirectories: true)
        let replacement = "User Samples/Classic Funk.aiff"
        let reference = "User Samples/Modern Media Keys.aif"
        let systemRoot = InterfaceSoundRules.systemFolder
        try fm.copyItem(at: legacy.appending(path: "Alerts/Funk.aiff"), to: pack.appending(path: replacement))
        try fm.copyItem(at: systemRoot.appending(path: "system/Media Keys.aif"), to: pack.appending(path: reference))
        let manifest = pack.appending(path: "sfxback.json")
        let move = ["name": "自选 Finder 音效", "systemSample": "system/Volume Mount.aif", "replacement": replacement]
        let eject = ["name": "自选推出音效", "systemSample": "system/Volume Unmount.aif", "replacement": replacement]
        let media = ["name": "自选媒体键音效", "referenceSample": reference, "replacement": replacement]

        func write(version: Int = 1, _ entries: [[String: String]]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["version": version, "replacements": entries])
            try data.write(to: manifest, options: .atomic)
        }

        func requireRejection(_ fragment: String) throws {
            do {
                _ = try InterfaceSoundRules(pack: pack, sampleRate: 48_000)
                preconditionFailure("Accepted an invalid manifest")
            } catch {
                precondition(error.localizedDescription.contains(fragment), error.localizedDescription)
            }
        }

        let defaults = try InterfaceSoundRules(pack: pack, sampleRate: 48_000)
        try write([move, eject, media])
        let rules = try InterfaceSoundRules(pack: pack, sampleRate: 48_000)
        precondition(rules.rules.count == defaults.rules.count + 2)
        precondition(rules.rules.contains { $0.name == "截屏" })
        precondition(!rules.rules.contains { $0.name == "卷挂载" })
        let expectedAudio = try InterfaceSoundRules.frames(at: pack.appending(path: replacement), sampleRate: 48_000)
        let fixtures = [
            ("自选 Finder 音效", systemRoot.appending(path: "system/Volume Mount.aif"), true),
            ("自选推出音效", systemRoot.appending(path: "system/Volume Unmount.aif"), false),
            ("自选媒体键音效", pack.appending(path: reference), false)
        ]
        let silence = Array(repeating: Frame(), count: 12_000)
        let router = InterfaceSoundRouter(rules: rules)
        for (index, fixture) in fixtures.enumerated() {
            let (name, url, isFinderCue) = fixture
            let input = try InterfaceSoundRules.frames(at: url, sampleRate: 48_000)
            let output = (silence + input + silence).map(router.process)
            precondition(router.status.replacements.load(ordering: .relaxed) == UInt64(index + 1), name)
            let match = router.status.lastRule.load(ordering: .relaxed)
            precondition(rules.rules.indices.contains(match), name)
            let rule = rules.rules[match]
            precondition(rule.name == name && rule.replacement == expectedAudio, name)
            precondition(rule.isFinderOperationCue == isFinderCue, name)

            let start = silence.count + input.count - rule.original.count + rules.lookAhead
            let found = output[start ..< start + expectedAudio.count]
            let expectedEnergy = expectedAudio.reduce(0.0) { $0 + Double($1.left) * Double($1.left) }
            let foundEnergy = found.reduce(0.0) { $0 + Double($1.left) * Double($1.left) }
            let dot = zip(found, expectedAudio).reduce(0.0) { $0 + Double($1.0.left) * Double($1.1.left) }
            precondition(expectedEnergy > 0 && foundEnergy > 0 && dot / sqrt(expectedEnergy * foundEnergy) > 0.999,
                         "Played a different file for \(name)")
        }

        let longReplacement = "User Samples/Classic Volume Mount.aif"
        try fm.copyItem(
            at: legacy.appending(path: "SystemSounds/system/Volume Mount.aif"),
            to: pack.appending(path: longReplacement)
        )
        try write([["name": "长替代音", "referenceSample": reference, "replacement": longReplacement]])
        let longRules = try InterfaceSoundRules(pack: pack, sampleRate: 48_000)
        let shortSource = try InterfaceSoundRules.frames(at: pack.appending(path: reference), sampleRate: 48_000)
        let longAudio = try InterfaceSoundRules.frames(at: pack.appending(path: longReplacement), sampleRate: 48_000)
        testReplacementDrain(rules: longRules, source: shortSource, replacementLength: longAudio.count)

        try write(version: 2, [move])
        try requireRejection("版本")
        try write([move, move])
        try requireRejection("重复配置")
        try write([["name": "文件不存在", "referenceSample": "missing.aif", "replacement": replacement]])
        try requireRejection("找不到")
        try write([["name": "路径越界", "systemSample": "../Media Keys.aif", "replacement": replacement]])
        try requireRejection("无效的相对路径")
        let escape = custom.appending(path: "Outside.aiff")
        try fm.createSymbolicLink(at: escape, withDestinationURL: legacy.appending(path: "Alerts/Funk.aiff"))
        try write([["name": "链接越界", "referenceSample": reference, "replacement": "User Samples/Outside.aiff"]])
        try requireRejection("找不到")
        let duplicate = custom.appending(path: "Duplicate.aif")
        try fm.copyItem(at: systemRoot.appending(path: "system/Volume Mount.aif"), to: duplicate)
        try write([["name": "复制的参考样本", "referenceSample": "User Samples/Duplicate.aif", "replacement": replacement]])
        try requireRejection("相同的参考波形")
        print("Manifest added two live rules, overrode the Finder cue and rejected ambiguous or invalid input.")
    }

    private static func testReplacementDrain(rules: InterfaceSoundRules, source: [Frame], replacementLength: Int) {
        let rate = 48_000.0
        let blockSize = 512
        let lead = 4_800
        let inputEnd = lead + source.count
        precondition(replacementLength > source.count + blockSize)
        let pipeline = InterfaceAudioPipeline(
            router: InterfaceSoundRouter(rules: rules), sampleRate: rate, bufferFrames: blockSize, outputMap: .stereo
        )
        var input = Array(repeating: Float(0), count: 2 * blockSize)
        var output = input
        render(pipeline, input: &input, output: &output, channels: 2)
        precondition(pipeline.isOutputReady)
        pipeline.activate()

        var sawReplacementPastInputEnd = false
        let blocks = (lead + replacementLength + pipeline.latencyFrames + 4 * blockSize) / blockSize
        for block in 0 ..< blocks {
            for offset in 0 ..< blockSize {
                let index = block * blockSize + offset - lead
                let frame = source.indices.contains(index) ? source[index] : Frame()
                input[2 * offset] = frame.left
                input[2 * offset + 1] = frame.right
            }
            render(pipeline, input: &input, output: &output, channels: 2)
            pipeline.processAvailable()
            let first = block * blockSize - pipeline.latencyFrames
            if first >= inputEnd && output.contains(where: { abs($0) > 0.00012 }) {
                precondition(!pipeline.status.nativeHandoffReady.load(ordering: .acquiring),
                             "The original had ended, but the replacement was still playing")
                sawReplacementPastInputEnd = true
            }
        }
        precondition(sawReplacementPastInputEnd)
        precondition(pipeline.status.replacements.load(ordering: .relaxed) == 1)
        precondition(pipeline.status.nativeHandoffReady.load(ordering: .acquiring))
        print("Manual handoff waited for a replacement longer than the original.")
    }

    private static func testClockDrift(_ input: [Frame], rules: InterfaceSoundRules, sampleRate: Double) {
        func sinc(_ value: Double) -> Double {
            abs(value) < 1e-8 ? 1 : sin(.pi * value) / (.pi * value)
        }
        for ppm in [-70.0, -40.0, -20.0, 20.0, 40.0, 70.0] {
            let router = InterfaceSoundRouter(rules: rules)
            for frame in input.indices {
                let sourcePosition = Double(frame) * (1 - ppm / 1_000_000)
                let center = Int(sourcePosition)
                var sample = Frame()
                for offset in -6 ... 6 {
                    let source = center + offset
                    guard input.indices.contains(source) else { continue }
                    let phase = sourcePosition - Double(source)
                    let weight = Float(sinc(phase) * sinc(phase / 7))
                    sample.left += input[source].left * weight
                    sample.right += input[source].right * weight
                }
                _ = router.process(sample)
            }
            let matches = router.status.replacements.load(ordering: .relaxed)
            print(Int(sampleRate), Int(ppm), "ppm drift", matches, "of 8")
            precondition(matches == 8)
        }
    }

    private static func testFinderBurst(
        rules: InterfaceSoundRules, sample: InterfaceSoundRules.Rule, sampleRate: Double, interval: Int, interrupted: Bool
    ) {
        let prefix = Int(sampleRate * 0.095)
        let jitter = [0, -5, 0, 3, 1, -4, 4, -3, 0, -2, 5, 0]
        let starts = jitter.enumerated().map { event, delay in
            prefix + Int(Double(event * interval + delay) * sampleRate / 1000)
        }
        let fadeFrames = 96
        let timelineLength = starts[starts.count - 1] + max(sample.original.count, sample.replacement.count) + fadeFrames
        var input = Array(repeating: Frame(), count: timelineLength + rules.lookAhead)
        var expected = Array(repeating: Frame(), count: timelineLength)
        for (event, start) in starts.enumerated() {
            let next = interrupted && event + 1 < starts.count ? starts[event + 1] : timelineLength
            let level: Float = event.isMultiple(of: 2) ? 0.72 : 0.66
            for offset in 0 ..< min(next - start, sample.original.count) {
                input[start + offset].left += sample.original[offset].left * level
                input[start + offset].right += sample.original[offset].right * level
            }
            for offset in 0 ..< min(next - start + fadeFrames, sample.replacement.count) {
                let index = start + offset
                let elapsed = max(0, index - next)
                let fade = 1 - Float(elapsed) / Float(fadeFrames)
                expected[index].left += sample.replacement[offset].left * (level * fade)
                expected[index].right += sample.replacement[offset].right * (level * fade)
            }
        }

        let router = InterfaceSoundRouter(rules: rules)
        let rendered = input.map(router.process).dropFirst(rules.lookAhead)
        precondition(router.status.replacements.load(ordering: .relaxed) == starts.count)
        var squaredError: Double = 0
        var inputEnergy: Double = 0
        for (index, frames) in zip(rendered, expected).enumerated() {
            let left = Double(frames.0.left) - Double(frames.1.left)
            let right = Double(frames.0.right) - Double(frames.1.right)
            squaredError += left * left + right * right
            inputEnergy += Double(input[index].left) * Double(input[index].left)
                + Double(input[index].right) * Double(input[index].right)
        }
        let relativeError = sqrt(squaredError / inputEnergy)
        precondition(relativeError < (interrupted ? 0.00001 : 0.008))
        print(Int(sampleRate), interval, "ms", interrupted ? "interrupted Finder" : "overlapping Finder",
              "relative waveform error", relativeError)
    }

    private static func testScreenshotTail(rules: InterfaceSoundRules, sampleRate: Double) {
        guard let screenshot = rules.rules.first(where: { $0.name == "截屏" }) else {
            fatalError("The regression requires the new and classic screenshot sounds.")
        }
        let start = Int(sampleRate * 0.10)
        let unknownStart = Int(sampleRate * 0.615)
        let unknownLength = Int(sampleRate * 0.048)
        var input = Array(repeating: Frame(), count: start + screenshot.original.count + Int(sampleRate * 0.1))
        var unknown = input

        for index in screenshot.original.indices {
            let t = Double(index) / sampleRate
            let change = Float(min(max((t - 0.46) / 0.09, 0), 1))
            let sample = screenshot.original[index]
            input[start + index] = Frame(
                left: sample.left * (0.62 + 0.37 * change),
                right: sample.right * (0.81 - 0.34 * change)
            )
        }
        for index in 0 ..< unknownLength {
            let tone = Float(sin(Double(index) * 2 * .pi * 730 / sampleRate)) * 0.006
            let frame = start + unknownStart + index
            unknown[frame] = Frame(left: tone, right: tone * -0.85)
            input[frame].left += unknown[frame].left
            input[frame].right += unknown[frame].right
        }

        let router = InterfaceSoundRouter(rules: rules)
        let output = input.map(router.process)
        let tailStart = start + Int(sampleRate * 0.545)
        let tailEnd = start + screenshot.original.count
        var squaredError: Float = 0
        var referenceEnergy: Float = 0
        for frame in tailStart ..< tailEnd {
            let actual = output[frame + rules.lookAhead]
            let expected = unknown[frame]
            let left = actual.left - expected.left
            let right = actual.right - expected.right
            squaredError += left * left + right * right
            referenceEnergy += expected.left * expected.left + expected.right * expected.right
        }
        let residualRMS = sqrt(squaredError / Float(2 * (tailEnd - tailStart)))
        precondition(router.status.replacements.load(ordering: .relaxed) == 1)
        precondition(referenceEnergy > 0 && residualRMS < 0.000005)
        print(Int(sampleRate), "screenshot tail residual RMS", residualRMS)
    }

    private static func testScreenshotLookalike(rules: InterfaceSoundRules, sampleRate: Double) {
        guard let screenshot = rules.rules.first(where: { $0.name == "截屏" }) else {
            fatalError("The regression requires the screenshot sounds.")
        }
        let start = Int(sampleRate * 0.08)
        let length = min(screenshot.original.count, rules.lookAhead)
        var input = Array(repeating: Frame(), count: start + length + 2 * rules.lookAhead)
        for frame in 0 ..< length {
            // Keep the same monaural fingerprint while giving the stereo
            // signal a different shape. The short onset search is insufficient.
            let mono = screenshot.original[frame].mono * 0.65
            let side = Float(sin(Double(frame) * 2 * .pi * 640 / sampleRate)) * 0.12
            input[start + frame] = Frame(left: mono + side, right: mono - side)
        }
        let router = InterfaceSoundRouter(rules: rules)
        let output = input.map(router.process).dropFirst(rules.lookAhead)
        precondition(router.status.replacements.load(ordering: .relaxed) == 0)
        for (actual, original) in zip(output, input) {
            precondition(actual.left == original.left && actual.right == original.right)
        }
        print(Int(sampleRate), "screenshot lookalike passed through instead of retriggering")
    }

    private static func testRecognizedOnset(rules: InterfaceSoundRules, sampleRate: Double) {
        let start = Int(sampleRate * 0.11)
        for (ruleIndex, rule) in rules.rules.enumerated() {
            let router = InterfaceSoundRouter(rules: rules)
            var detectedAt: Int?
            for index in 0 ..< start + rule.original.count + rules.lookAhead {
                let audio = rule.original.indices.contains(index - start) ? rule.original[index - start] : Frame()
                _ = router.process(Frame(left: audio.left * 0.74, right: audio.right * 0.74))
                if detectedAt == nil, router.status.replacements.load(ordering: .relaxed) != 0 {
                    detectedAt = index - rules.lookAhead
                }
            }
            precondition(router.status.replacements.load(ordering: .relaxed) == 1)
            precondition(router.status.lastRule.load(ordering: .relaxed) == ruleIndex)
            let escapedFrames = max(0, (detectedAt ?? Int.max) - start)
            precondition(rule.original.prefix(escapedFrames).allSatisfy { $0.peak < 0.00002 },
                         "Played the onset before recognizing \(rule.name)")
        }
        print(Int(sampleRate), "every known sample recognized before its onset reached playback")
    }

    private static func testSiriSamples(rules: InterfaceSoundRules, sampleRate: Double) throws {
        let samples = [
            ("jbl_begin.caf", "Siri 开始"),
            ("jbl_begin_short.caf", "Siri 开始（短音）"),
            ("jbl_cancel.caf", "Siri 取消"),
            ("jbl_confirm.caf", "Siri 确认")
        ]
        let router = InterfaceSoundRouter(rules: rules)
        let quiet = Array(repeating: Frame(), count: Int(sampleRate * 0.14))
        for (index, (file, name)) in samples.enumerated() {
            let url = InterfaceSoundRules.systemFolder.appending(path: "siri/\(file)")
            let input = try InterfaceSoundRules.frames(at: url, sampleRate: sampleRate)
            var detectedAt: Int?
            let output = (quiet + input + quiet).enumerated().map { frameIndex, frame in
                let result = router.process(frame)
                if detectedAt == nil, router.status.replacements.load(ordering: .relaxed) > UInt64(index) {
                    detectedAt = frameIndex - rules.lookAhead - quiet.count
                }
                return result
            }
            precondition(router.status.replacements.load(ordering: .relaxed) == UInt64(index + 1), name)
            let ruleIndex = router.status.lastRule.load(ordering: .relaxed)
            precondition(rules.rules.indices.contains(ruleIndex) && rules.rules[ruleIndex].name == name, name)
            let escaped = max(detectedAt ?? 0, 0)
            precondition(input.prefix(escaped).allSatisfy { $0.peak < 0.00035 }, name)

            // Start after the classic sample plus the longest native lead-in.
            let tailStart = rules.rules[ruleIndex].replacement.count + Int(sampleRate * 0.10)
            let tailEnd = input.count
            precondition(tailStart < tailEnd, name)
            let first = quiet.count + rules.lookAhead + tailStart
            let last = quiet.count + rules.lookAhead + tailEnd
            let error = output[first ..< last].reduce(Float(0)) { energy, frame in
                energy + frame.left * frame.left + frame.right * frame.right
            }
            let tailRMS = sqrt(error / Float(2 * (last - first)))
            precondition(tailRMS < 0.0001, "Native Siri tail remained for \(name)")
            print(Int(sampleRate), name, "post-replacement tail RMS", tailRMS)
        }
        print(Int(sampleRate), "all four complete Siri samples matched exactly once")
    }

    private static func testPipeline(rules: InterfaceSoundRules, sampleRate: Double) {
        let blockSize = 512
        let frames = (0 ..< 160 * blockSize).map { index in
            Float(sin(Double(index) * 0.076)) * 0.018
        }
        for outputChannels in [1, 2] {
            for stallWorker in [false, true] {
                let pipeline = InterfaceAudioPipeline(
                    router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate,
                    bufferFrames: blockSize, outputMap: StereoOutputMap(channelCount: outputChannels)!
                )
                var input = Array(repeating: Float(0.1), count: 2 * blockSize)
                var output = Array(repeating: Float(0), count: outputChannels * blockSize)
                precondition(!pipeline.isOutputReady)
                var shortOutput = Array(repeating: Float(0), count: outputChannels * (blockSize - 1))
                render(pipeline, input: &input, output: &shortOutput, channels: outputChannels)
                precondition(!pipeline.isOutputReady, "A partial startup buffer is not proof of playback")
                precondition(!pipeline.status.incompatibleBuffers.load(ordering: .relaxed))
                render(pipeline, input: &input, output: &output, channels: outputChannels)
                precondition(pipeline.isOutputReady)
                precondition(output.allSatisfy { $0 == 0 }, "An unmuted tap must not replay its input")
                precondition(pipeline.status.renderedFrames.load(ordering: .relaxed) == 0)
                pipeline.activate()

                for block in 0 ..< 160 {
                    for index in 0 ..< blockSize {
                        let sample = frames[block * blockSize + index]
                        input[2 * index] = sample
                        input[2 * index + 1] = -sample * 0.5
                    }
                    render(pipeline, input: &input, output: &output, channels: outputChannels)
                    if !stallWorker || block < 45 {
                        pipeline.processAvailable()
                    }
                    for index in 0 ..< blockSize {
                        let frame = block * blockSize + index - pipeline.latencyFrames
                        let expected = frame < 0 ? Float(0) : frames[frame]
                        if outputChannels == 1 {
                            precondition(output[index] == expected * 0.25, "Incorrect mono downmix")
                        } else {
                            precondition(output[2 * index] == expected && output[2 * index + 1] == -expected * 0.5)
                        }
                    }
                    // The production supervisor releases the tap on this transition.
                    if stallWorker && pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed) {
                        precondition(block >= 45)
                        break
                    }
                }
                precondition(pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed) == stallWorker)
                print(Int(sampleRate), outputChannels, "output channels;",
                      stallWorker ? "worker stall kept the raw timeline" : "ring wrap preserved every frame")
            }
        }
    }

    private static func testTimedWorker(rules: InterfaceSoundRules, sampleRate: Double) {
        guard let screenshot = rules.rules.first(where: { $0.name == "截屏" }) else {
            fatalError("The timer regression needs the screenshot sample.")
        }
        for blockSize in [128, 512] {
            let prefix = Int(sampleRate * 0.3)
            var source = Array(repeating: Frame(), count: prefix) + screenshot.original
                + Array(repeating: Frame(), count: Int(sampleRate * 0.6))
            let extra = (blockSize - source.count % blockSize) % blockSize
            source += Array(repeating: Frame(), count: extra)
            let expected = source.map(InterfaceSoundRouter(rules: rules).process)
            let pipeline = InterfaceAudioPipeline(
                router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate,
                bufferFrames: blockSize, outputMap: .stereo
            )
            let interval = InterfaceAudioPipeline.pollIntervalMicroseconds(sampleRate: sampleRate, bufferFrames: blockSize)
            precondition((1_000 ... 4_000).contains(interval))
            var input = Array(repeating: Float(0), count: 2 * blockSize)
            var output = input
            render(pipeline, input: &input, output: &output, channels: 2)
            precondition(pipeline.isOutputReady)
            pipeline.start()
            pipeline.activate()
            for begin in stride(from: 0, to: source.count, by: blockSize) {
                for index in 0 ..< blockSize {
                    let frame = source[begin + index]
                    input[2 * index] = frame.left
                    input[2 * index + 1] = frame.right
                }
                render(pipeline, input: &input, output: &output, channels: 2)
                precondition(!pipeline.status.missedPlaybackDeadline.load(ordering: .acquiring),
                             "Timed worker missed a deadline with \(blockSize) frames")
                for index in 0 ..< blockSize {
                    let position = begin + index - pipeline.latencyFrames
                    let frame = position < 0 ? Frame() : expected[position + rules.lookAhead]
                    precondition(output[2 * index] == frame.left && output[2 * index + 1] == frame.right,
                                 "Timed worker altered the playback timeline")
                }
                Thread.sleep(forTimeInterval: Double(blockSize) / sampleRate)
            }
            precondition(pipeline.status.replacements.load(ordering: .relaxed) == 1)
            print(Int(sampleRate), blockSize, "frame timed worker; \(interval) us polling preserved exact playback after silence")
        }
    }

    private static func testPartialDeadlineFallback(rules: InterfaceSoundRules, sampleRate: Double) {
        guard let mount = rules.rules.first(where: { $0.name == "卷挂载" }) else {
            fatalError("The deadline regression requires the Finder system sample.")
        }
        let blockSize = 512
        let start = Int(sampleRate * 0.095)
        let source = Array(repeating: Frame(), count: start) + mount.original
        let baseline = source.map(InterfaceSoundRouter(rules: rules).process)
        let freezeAtBlock = Int(sampleRate * 0.25) / blockSize
        let firstUnprocessed = freezeAtBlock * blockSize - rules.lookAhead
        let pipeline = InterfaceAudioPipeline(
            router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate,
            bufferFrames: blockSize, outputMap: .stereo
        )
        var input = Array(repeating: Float(0), count: 2 * blockSize)
        var output = input
        render(pipeline, input: &input, output: &output, channels: 2)
        precondition(pipeline.isOutputReady)
        pipeline.activate()

        var observedProcessedAudio = false
        var observedRawFallback = false
        let ramp = Int(sampleRate * 0.002)
        for block in 0 ..< freezeAtBlock + 12 {
            for offset in 0 ..< blockSize {
                let frame = source[block * blockSize + offset]
                input[2 * offset] = frame.left
                input[2 * offset + 1] = frame.right
            }
            render(pipeline, input: &input, output: &output, channels: 2)
            if block < freezeAtBlock { pipeline.processAvailable() }

            let first = block * blockSize - pipeline.latencyFrames
            guard first >= 0 else { continue }
            let fellBack = pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed)
            let isPartial = first < firstUnprocessed && firstUnprocessed < first + blockSize
            if isPartial {
                precondition(fellBack)
                precondition(pipeline.status.framesMissingAtDeadline.load(ordering: .relaxed) ==
                             first + blockSize - firstUnprocessed)
                for timeline in first ..< firstUnprocessed {
                    let expected = baseline[timeline + rules.lookAhead]
                    let offset = (timeline - first) * 2
                    if expected != source[timeline] {
                        observedProcessedAudio = true
                    }
                    precondition(output[offset] == expected.left && output[offset + 1] == expected.right,
                                 "Discarded processed frames before the first missing frame")
                }
            }
            guard fellBack else { continue }
            let originalAtBoundary = source[firstUnprocessed - 1]
            let processedAtBoundary = baseline[firstUnprocessed - 1 + rules.lookAhead]
            for timeline in max(first, firstUnprocessed) ..< first + blockSize {
                let elapsed = timeline - firstUnprocessed
                let fade = max(0, 1 - Float(elapsed) / Float(ramp))
                let frame = source[timeline]
                let left = frame.left + (processedAtBoundary.left - originalAtBoundary.left) * fade
                let right = frame.right + (processedAtBoundary.right - originalAtBoundary.right) * fade
                let offset = (timeline - first) * 2
                precondition(abs(output[offset] - left) < 0.0000001 &&
                             abs(output[offset + 1] - right) < 0.0000001,
                             "Fallback did not keep the original sample timeline")
                if elapsed >= ramp { observedRawFallback = true }
            }
        }
        precondition(observedProcessedAudio && observedRawFallback)
        print(Int(sampleRate), "partial deadline kept processed frames and ramped to time-aligned original audio")
    }

    private static func testFallbackDrain(rules: InterfaceSoundRules, sampleRate: Double) {
        guard let mount = rules.rules.first(where: { $0.name == "卷挂载" }) else {
            fatalError("The handoff regression requires the Finder system sample.")
        }
        let blockSize = 512
        let quietStart = Int(sampleRate * 0.095)
        let cutoff = Int(sampleRate * 0.24)
        let source = Array(repeating: Frame(), count: quietStart) + mount.original.prefix(cutoff - quietStart)
        let lastAudible = source.lastIndex { $0.peak > 0.00012 }!
        let freezeAtBlock = Int(sampleRate * 0.25) / blockSize
        let pipeline = InterfaceAudioPipeline(
            router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate,
            bufferFrames: blockSize, outputMap: .stereo
        )
        var input = Array(repeating: Float(0), count: 2 * blockSize)
        var output = input
        render(pipeline, input: &input, output: &output, channels: 2)
        pipeline.activate()

        var heldWhileDraining = false
        for block in 0 ..< freezeAtBlock + 20 {
            for offset in 0 ..< blockSize {
                let index = block * blockSize + offset
                let frame = index < source.count ? source[index] : Frame()
                input[2 * offset] = frame.left
                input[2 * offset + 1] = frame.right
            }
            render(pipeline, input: &input, output: &output, channels: 2)
            if block < freezeAtBlock { pipeline.processAvailable() }
            if pipeline.status.missedPlaybackDeadline.load(ordering: .acquiring),
               block * blockSize - pipeline.latencyFrames <= lastAudible {
                precondition(!pipeline.status.nativeHandoffReady.load(ordering: .acquiring))
                heldWhileDraining = true
            }
        }
        precondition(heldWhileDraining)
        precondition(pipeline.status.nativeHandoffReady.load(ordering: .acquiring))

        // A new alert can arrive after a quiet block but before the supervisor
        // observes it. Revoke the handoff until that original reaches playback.
        input = Array(repeating: 0.1, count: 2 * blockSize)
        render(pipeline, input: &input, output: &output, channels: 2)
        precondition(!pipeline.status.nativeHandoffReady.load(ordering: .acquiring))
        print(Int(sampleRate), "handoff waited for buffered originals; new input revoked readiness")
    }

    private static func testMultichannelOutput(
        rules: InterfaceSoundRules, sampleRate: Double, stallWorker: Bool
    ) {
        precondition(StereoOutputMap(channelCount: 6) == nil)
        precondition(StereoOutputMap(channelCount: 6, preferred: (0, 3)) == nil)
        precondition(StereoOutputMap(channelCount: 6, preferred: (3, 3)) == nil)
        precondition(StereoOutputMap(channelCount: 6, preferred: (3, 7)) == nil)

        let blockSize = 512
        let map = StereoOutputMap(channelCount: 6, preferred: (5, 2))!
        let pipeline = InterfaceAudioPipeline(
            router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate,
            bufferFrames: blockSize, outputMap: map, outputBufferLayout: [2, 4]
        )
        var input = Array(repeating: Float(0), count: 2 * blockSize)
        var incorrect = Array(repeating: Float(0), count: 6 * blockSize)
        // The total channel count matches, but not the configured buffer order.
        render(pipeline, input: &input, output: &incorrect, channels: 6)
        precondition(!pipeline.isOutputReady)

        let outputBuffers = AudioBufferList.allocate(maximumBuffers: 2)
        defer { outputBuffers.unsafeMutablePointer.deallocate() }
        outputBuffers.unsafeMutablePointer.pointee.mNumberBuffers = 2
        var first = Array(repeating: Float(0), count: 2 * blockSize)
        var second = Array(repeating: Float(0), count: 4 * blockSize)
        let samples = (0 ..< 40 * blockSize).map { index in Float(sin(Double(index) * 0.076)) * 0.018 }

        for block in 0 ..< 40 {
            for index in 0 ..< blockSize {
                let frame = samples[block * blockSize + index]
                input[2 * index] = frame
                input[2 * index + 1] = -frame * 0.5
                first[2 * index] = 0
                first[2 * index + 1] = 0
                for channel in 0 ..< 4 {
                    second[4 * index + channel] = 0
                }
            }
            input.withUnsafeMutableBytes { source in
                first.withUnsafeMutableBytes { destination1 in
                    second.withUnsafeMutableBytes { destination2 in
                        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(source.count), mData: source.baseAddress
                        ))
                        outputBuffers[0] = AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(destination1.count), mData: destination1.baseAddress
                        )
                        outputBuffers[1] = AudioBuffer(
                            mNumberChannels: 4, mDataByteSize: UInt32(destination2.count), mData: destination2.baseAddress
                        )
                        pipeline.render(input: &input, output: outputBuffers.unsafeMutablePointer)
                    }
                }
            }
            if block == 0 {
                precondition(pipeline.isOutputReady)
                precondition(first.allSatisfy { $0 == 0 } && second.allSatisfy { $0 == 0 })
                pipeline.activate()
                continue
            }
            if !stallWorker || block < 20 {
                pipeline.processAvailable()
            }
            for index in 0 ..< blockSize {
                let frame = block * blockSize + index - pipeline.latencyFrames
                let expected = frame < blockSize ? Float(0) : samples[frame]
                precondition(first[2 * index] == 0 && first[2 * index + 1] == -expected * 0.5)
                precondition(second[4 * index] == 0 && second[4 * index + 1] == 0)
                precondition(second[4 * index + 2] == expected && second[4 * index + 3] == 0)
            }
        }
        precondition(pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed) == stallWorker)
        print(Int(sampleRate), stallWorker ? "multi-stream raw fallback" : "multi-stream output",
              "only wrote preferred channels 5 and 2")
    }

    private static func render(
        _ pipeline: InterfaceAudioPipeline, input: inout [Float], output: inout [Float], channels: Int
    ) {
        input.withUnsafeMutableBytes { source in
            output.withUnsafeMutableBytes { destination in
                var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(source.count), mData: source.baseAddress
                ))
                var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(destination.count), mData: destination.baseAddress
                ))
                pipeline.render(input: &input, output: &output)
            }
        }
    }

}
