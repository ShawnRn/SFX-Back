import Darwin
import Foundation

/// Read-only comparison of the old diagnostic enumeration and targeted liveness probe.
@main
struct AudioProcessLookupBenchmark {
    private static func cpuTime() -> Double {
        var time = timespec()
        precondition(clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time) == 0)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
    }

    private static func measure(_ check: () throws -> Bool) throws -> (wall: Double, cpu: Double) {
        let start = ContinuousClock.now
        let cpuStart = cpuTime()
        guard try check() else { throw CocoaError(.fileReadUnknown) }
        let cpu = (cpuTime() - cpuStart) * 1_000
        let elapsed = start.duration(to: .now).components
        return (Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15, cpu)
    }

    static func main() throws {
        guard let process = try AudioProcess.systemSoundProcess() else {
            print("The system sound service is absent; no liveness benchmark run.")
            return
        }
        var old: [(wall: Double, cpu: Double)] = []
        var new: [(wall: Double, cpu: Double)] = []
        for _ in 0..<20 {
            old.append(try measure {
                try AudioProcess.list().contains { $0.id == process.id && $0.pid == process.pid }
            })
            new.append(try measure { try AudioProcess.isCurrent(process) })
        }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return (sorted[9] + sorted[10]) / 2
        }
        for (label, samples) in [("Full list", old), ("Targeted", new)] {
            print("\(label): median wall \(String(format: "%.3f", median(samples.map(\.wall)))) ms; CPU \(String(format: "%.3f", median(samples.map(\.cpu)))) ms")
        }
    }
}
