import Darwin
import Foundation

/// Standalone CPU-time benchmark, no audio device or capture session required.
@main
struct InterfaceIdleBenchmark {
    private static func cpuTime() -> Double {
        var time = timespec()
        precondition(clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time) == 0)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fatalError("Pass the local Catalina sound pack directory.")
        }
        let pack = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let rules = try InterfaceSoundRules(pack: pack, sampleRate: 48_000)
        let silence = InterfaceSoundRules.StereoFrame()
        let frameCount = 48_000 * 20
        var samples: [Double] = []
        for _ in 0..<5 {
            let router = InterfaceSoundRouter(rules: rules)
            // Warm the look-ahead/history before timing steady-state silence.
            for _ in 0..<rules.lookAhead { _ = router.process(silence) }
            let start = cpuTime()
            var sum: Float = 0
            for _ in 0..<frameCount { sum += router.process(silence).peak }
            let elapsed = cpuTime() - start
            precondition(sum == 0 && router.status.replacements.load(ordering: .relaxed) == 0)
            samples.append(elapsed * 1000)
        }
        let sorted = samples.sorted()
        print("\(frameCount) silent frames; CPU milliseconds: \(samples.map { String(format: "%.2f", $0) }.joined(separator: ", ")); median: \(String(format: "%.2f", sorted[2]))")
    }
}
