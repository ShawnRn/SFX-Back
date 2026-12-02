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
            testPipeline(rules: rules, sampleRate: rate)
        }
    }

    private static func testPipeline(rules: InterfaceSoundRules, sampleRate: Double) {
        let blockSize = 512
        for stallWorker in [false, true] {
            let pipeline = InterfaceAudioPipeline(
                router: InterfaceSoundRouter(rules: rules), sampleRate: sampleRate, bufferFrames: blockSize
            )
            // Silence and a non-matching test tone, across the ring wrap.
            let frames = (0 ..< 160 * blockSize).map { index in
                Float(sin(Double(index) * 0.076)) * 0.018
            }
            var input = Array(repeating: Float(0), count: 2 * blockSize)
            var output = input
            for block in 0 ..< 160 {
                for index in 0 ..< blockSize {
                    let sample = frames[block * blockSize + index]
                    input[2 * index] = sample
                    input[2 * index + 1] = -sample
                }
                input.withUnsafeMutableBytes { source in
                    output.withUnsafeMutableBytes { destination in
                        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(source.count), mData: source.baseAddress
                        ))
                        var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(destination.count), mData: destination.baseAddress
                        ))
                        pipeline.render(input: &input, output: &output)
                    }
                }
                if !stallWorker || block < 45 {
                    pipeline.processAvailable()
                }
                for index in 0 ..< blockSize {
                    let frame = block * blockSize + index - pipeline.latencyFrames
                    let expected = frame < 0 ? Float(0) : frames[frame]
                    precondition(output[2 * index] == expected && output[2 * index + 1] == -expected)
                }
                // The production supervisor releases the tap on this transition.
                if stallWorker && pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed) {
                    precondition(block >= 45)
                    break
                }
            }
            precondition(pipeline.status.missedPlaybackDeadline.load(ordering: .relaxed) == stallWorker)
            print(Int(sampleRate), stallWorker ? "worker stall kept the raw timeline" : "ring wrap preserved every frame")
        }
    }

}
