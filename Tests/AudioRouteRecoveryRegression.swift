import Foundation

@main
struct AudioRouteRecoveryRegression {
    private static let pack = URL(filePath: "/sfxback-regression-fixture", directoryHint: .isDirectory)

    @MainActor
    static func main() async throws {
        try await testReconnectAndStopOnOverload()
        try await testOutputReadinessRetry()
        try await testRecoveryStopsOnStartupError()
        try await testCancelWhileWaiting()
        try await testDrainTimeout()
        try await testManualStopWaitsForHandoff()
        try await testManualStopDoesNotReconnect()
    }

    @MainActor
    private static func testOutputReadinessRetry() async throws {
        for cancel in [false, true] {
            let hardware = FakeHardware()
            let worker = FakeTap([
                .init(pid: 10, device: 100, rate: 48_000),
                .init(pid: 10, device: 200, rate: 44_100, startupError: SystemSoundOutputNotReady()),
                .init(pid: 10, device: 200, rate: 44_100, startupError: SystemSoundOutputNotReady()),
                .init(pid: 20, device: 300, rate: 48_000)
            ])
            let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
            model.startReplacement(pack: pack)
            try await eventually { model.statistics?.outputDevice == 100 }

            hardware.output = .init(id: 200, rate: 44_100)
            try await eventually { await worker.actions().count == 4 }
            precondition(model.isReconnecting && model.isReplacing)
            precondition(model.statistics == nil && model.errorMessage == nil)
            hardware.output = .init(id: 300, rate: 48_000)
            hardware.process = .init(id: 20, pid: 20, name: "systemsoundserverd")

            let attempts: [FakeTap.Action] = [.start(10, pack), .stop, .start(10, pack), .start(10, pack)]
            if cancel {
                model.stop()
                try await eventually { !model.isBusy }
                let history = await worker.actions()
                precondition(history == attempts)
            } else {
                try await eventually { model.statistics?.outputDevice == 300 }
                let history = await worker.actions()
                precondition(history == attempts + [.start(20, pack)])
                model.statistics?.replacement?.nativeHandoffReady.store(true, ordering: .releasing)
                model.stop()
                try await eventually { !model.isBusy }
            }
        }
        print("Output readiness timeouts kept replacement enabled, retried the latest route and respected cancellation.")
    }

    @MainActor
    private static func testRecoveryStopsOnStartupError() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 10, device: 200, rate: 48_000, startupError: CocoaError(.featureUnsupported))
        ])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }
        hardware.output = .init(id: 200, rate: 48_000)
        try await eventually { !model.isBusy && model.errorMessage != nil }
        let history = await worker.actions()
        precondition(history == [.start(10, pack), .stop, .start(10, pack)])
        print("An unrelated startup error stopped recovery and left native playback available.")
    }

    @MainActor
    private static func testReconnectAndStopOnOverload() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 20, device: 200, rate: 44_100),
            .init(pid: 20, device: 200, rate: 48_000),
            .init(pid: 30, device: 200, rate: 48_000),
            .init(pid: 30, device: 200, rate: 48_000, map: StereoOutputMap(channelCount: 6, preferred: (5, 2)))
        ])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }

        // A headset with attached input must not launch a competing tap.
        hardware.output = .init(id: 200, rate: 44_100)
        hardware.isCompatible = false
        try await eventually { model.isReconnecting && model.statistics == nil }
        try await eventually { await worker.actions().count == 2 }

        // The device can become usable after the system audio process restarts.
        hardware.process = .init(id: 20, pid: 20, name: "systemsoundserverd")
        hardware.isCompatible = true
        try await eventually { model.statistics?.outputDevice == 200 }
        let firstRebind = await worker.actions()
        precondition(firstRebind == [.start(10, pack), .stop, .start(20, pack)])

        hardware.output = .init(id: 200, rate: 48_000)
        try await eventually { model.statistics?.sampleRate == 48_000 }
        let rateRebind = await worker.actions()
        precondition(rateRebind == firstRebind + [.stop, .start(20, pack)])

        hardware.process = .init(id: 30, pid: 30, name: "systemsoundserverd")
        try await eventually { await worker.actions().count == rateRebind.count + 2 && model.statistics != nil }
        let processRebind = await worker.actions()
        precondition(processRebind == rateRebind + [.stop, .start(30, pack)])

        let newPair = StereoOutputMap(channelCount: 6, preferred: (5, 2))
        hardware.output.map = newPair
        try await eventually { model.statistics?.outputMap == newPair && model.statistics != nil }
        let pairRebind = await worker.actions()
        precondition(pairRebind == processRebind + [.stop, .start(30, pack)])

        // A DSP fault on an unchanged route must release native audio and stop.
        guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        try await eventually { model.isMonitoring && model.errorMessage?.contains("缓冲中") == true }
        let draining = await worker.actions()
        precondition(draining == pairRebind)
        status.nativeHandoffReady.store(true, ordering: .releasing)
        try await eventually { !model.isBusy && model.errorMessage != nil }
        let stopped = await worker.actions()
        precondition(stopped == pairRebind + [.stop])
        print("Device, sample rate, process and stereo selection reconnect in order; DSP faults stop replacement.")
    }

    @MainActor
    private static func testCancelWhileWaiting() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }
        hardware.output = .init(id: 300, rate: 48_000)
        hardware.isCompatible = false
        try await eventually { model.isReconnecting }
        model.stop()
        try await eventually { !model.isBusy }
        hardware.isCompatible = true
        let stopped = await worker.actions()
        precondition(stopped == [.start(10, pack), .stop])
        precondition(!model.isMonitoring)
        print("Cancel during recovery leaves the tap stopped.")
    }

    @MainActor
    private static func testDrainTimeout() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }
        guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        try await eventually { model.isMonitoring && model.errorMessage?.contains("缓冲中") == true }

        // Keep reporting live callbacks but no quiet handoff.
        try await eventually {
            _ = status.renderedFrames.wrappingAdd(512, ordering: .relaxed)
            return !model.isBusy
        }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop])
        precondition(!status.nativeHandoffReady.load(ordering: .acquiring))
        print("A continuously occupied fallback releases the tap at the deadline.")
    }

    @MainActor
    private static func testManualStopWaitsForHandoff() async throws {
        for reachesQuiet in [true, false] {
            let hardware = FakeHardware()
            let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
            let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
            model.startReplacement(pack: pack)
            try await eventually { model.statistics?.outputDevice == 100 }
            guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
            model.stop()
            precondition(model.isStoppingReplacement && model.isMonitoring)
            let draining = await worker.actions()
            precondition(draining == [.start(10, pack)])

            if reachesQuiet {
                status.nativeHandoffReady.store(true, ordering: .releasing)
            }
            try await eventually {
                _ = status.renderedFrames.wrappingAdd(512, ordering: .relaxed)
                return !model.isBusy
            }
            let stopped = await worker.actions()
            precondition(stopped == [.start(10, pack), .stop])
            precondition(!model.isStoppingReplacement)
        }
        print("Manual stop waited for quiet playback and safely handled its deadline.")
    }

    @MainActor
    private static func testManualStopDoesNotReconnect() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }
        model.stop()
        precondition(model.isStoppingReplacement)
        hardware.output = .init(id: 200, rate: 48_000)
        try await eventually { !model.isBusy }
        let stopped = await worker.actions()
        precondition(stopped == [.start(10, pack), .stop])
        print("The route changed while stopping without reopening another tap.")
    }

    @MainActor
    private static func eventually(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else {
                throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "Expected route transition timed out"])
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private final class FakeHardware {
        var output = DiagnosticsModel.OutputRoute(id: 100, rate: 48_000)
        var process = AudioProcess(id: 10, pid: 10, name: "systemsoundserverd")
        var isCompatible = true

        var probe: DiagnosticsModel.HardwareProbe {
            .init(
                processes: { [self] in [process] },
                processID: { [self] id in
                    guard id == process.id else { throw CocoaError(.fileNoSuchFile) }
                    return process.pid
                },
                output: { [self] compatibleOnly in
                    if compatibleOnly && !isCompatible { throw CocoaError(.featureUnsupported) }
                    return output
                }
            )
        }
    }

    private actor FakeTap: ProcessTapSession {
        struct Request: Sendable {
            let pid: Int32
            let device: AudioProcess.ID
            let rate: Double
            var map: StereoOutputMap? = nil
            var startupError: (any Error)? = nil
        }

        enum Action: Equatable {
            case start(Int32, URL)
            case stop
        }

        private var pending: [Request]
        private var history: [Action] = []
        private var active = false

        init(_ requests: [Request]) {
            pending = requests
        }

        func start(process: AudioProcess, replacementPack: URL?) async throws -> TapStatistics {
            precondition(!active && !pending.isEmpty, "Started a second tap before removing the previous one")
            let request = pending.removeFirst()
            guard request.pid == process.pid, let replacementPack else {
                preconditionFailure("Unexpected process or missing replacement pack")
            }
            history.append(.start(process.pid, replacementPack))
            if let error = request.startupError { throw error }
            active = true
            let status = InterfaceSoundRouter.Status(ruleNames: [])
            status.renderedFrames.store(512, ordering: .relaxed)
            return TapStatistics(
                meter: PeakMeter(), sampleRate: request.rate, channelCount: 2,
                replacement: status, outputDevice: request.device, outputMap: request.map
            )
        }

        func stop() {
            precondition(active, "Attempted to stop an inactive tap")
            history.append(.stop)
            active = false
        }

        func actions() -> [Action] { history }
    }
}
