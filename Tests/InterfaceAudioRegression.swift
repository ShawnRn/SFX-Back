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
        }
    }
}
