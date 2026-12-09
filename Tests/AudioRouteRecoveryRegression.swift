import AppKit
import Foundation

@main
struct AudioRouteRecoveryRegression {
    private static let pack = URL(filePath: "/sfxback-regression-fixture", directoryHint: .isDirectory)

    @MainActor
    static func main() async throws {
        try await testReconnectAndRecoverOnOverload()
        try await testOverloadRetryBudget()
        try await testCancelDuringFaultCooldown()
        try await testManualStopDuringFaultDrain()
        try await testOutputReadinessRetry()
        try await testRecoveryStopsOnStartupError()
        try await testCancelWhileWaiting()
        try await testDrainTimeout()
        try await testManualStopWaitsForHandoff()
        try await testManualStopDoesNotReconnect()
        try await testDaemonExitAndRestart()
        try await testIdleStallReconnects()
        try await testWakeRebuilds()
        try await testScreenWakeKeepsHealthyTap()
        try await testWakeWhileWaitingForDaemon()
        try await testWakeCancellationRemovesListener()
        try await testColdEnableWaitsForDaemon()
    }

    @MainActor
    private static func testColdEnableWaitsForDaemon() async throws {
        for cancel in [false, true] {
            let hardware = FakeHardware()
            hardware.daemonPresent = false
            let requests: [FakeTap.Request] = cancel ? [] : [.init(pid: 10, device: 100, rate: 48_000)]
            let worker = FakeTap(requests)
            let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
            model.startReplacement(pack: pack)
            try await eventually { await worker.preloadCount() == 1 }
            precondition(model.isReplacing && model.isReconnecting)
            if cancel {
                model.stop()
                try await eventually { !model.isBusy }
                let actions = await worker.actions()
                precondition(actions.isEmpty && hardware.changeSignal == nil)
            } else {
                hardware.daemonPresent = true
                hardware.changeSignal?.yield(())
                try await eventually { model.statistics?.replacement != nil }
                let actions = await worker.actions()
                precondition(actions == [.start(10, pack)])
                model.stop()
                try await eventually { !model.isBusy }
            }
        }
        print("Cold enable preloads and waits for the daemon, or cancels without opening a tap.")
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
    private static func testReconnectAndRecoverOnOverload() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 20, device: 200, rate: 44_100),
            .init(pid: 20, device: 200, rate: 48_000),
            .init(pid: 30, device: 200, rate: 48_000),
            .init(pid: 30, device: 200, rate: 48_000, map: StereoOutputMap(channelCount: 6, preferred: (5, 2))),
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

        // A DSP fault on an unchanged route drains before releasing, then retries.
        guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        try await eventually { model.isMonitoring && model.errorMessage?.contains("缓冲中") == true }
        let draining = await worker.actions()
        precondition(draining == pairRebind)
        status.nativeHandoffReady.store(true, ordering: .releasing)
        try await eventually { model.isReconnecting }
        try await eventually { model.statistics?.replacement != nil && model.statistics?.replacement !== status }
        let recovered = await worker.actions()
        precondition(recovered == pairRebind + [.stop, .start(30, pack)])
        precondition(model.isReplacing && model.errorMessage == nil)
        model.stop()
        try await eventually { !model.isBusy }
        print("Route changes and a DSP fault reconnect in order, after draining native audio.")
    }

    @MainActor
    private static func testOverloadRetryBudget() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap(Array(repeating: .init(pid: 10, device: 100, rate: 48_000), count: 6))
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        for attempt in 0 ... 5 {
            try await eventually(timeout: .seconds(7)) { model.statistics?.replacement != nil }
            guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
            status.missedPlaybackDeadline.store(true, ordering: .releasing)
            status.nativeHandoffReady.store(true, ordering: .releasing)
            if attempt < 5 {
                try await eventually { model.isReconnecting }
                precondition(model.isReplacing)
            } else {
                try await eventually { !model.isBusy }
            }
        }
        let actions = await worker.actions()
        precondition(actions == Array(repeating: [FakeTap.Action.start(10, pack), .stop], count: 6).flatMap { $0 })
        precondition(model.errorMessage?.contains("连续超时") == true)
        print("Repeated DSP faults consume the bounded retry budget and leave native audio available.")
    }

    @MainActor
    private static func testCancelDuringFaultCooldown() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.replacement != nil }
        let status = model.statistics!.replacement!
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        status.nativeHandoffReady.store(true, ordering: .releasing)
        try await eventually { model.isReconnecting }
        model.stop()
        try await eventually { !model.isBusy }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop])
        print("Canceling fault cooldown prevents a new tap from starting.")
    }

    @MainActor
    private static func testManualStopDuringFaultDrain() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.replacement != nil }
        let status = model.statistics!.replacement!
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        try await eventually { model.errorMessage?.contains("缓冲中") == true }
        model.stop()
        status.nativeHandoffReady.store(true, ordering: .releasing)
        try await eventually { !model.isBusy }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop])
        precondition(model.errorMessage == nil)
        print("Manual stop during fault drain never reopens the tap.")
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
        let worker = FakeTap(Array(repeating: .init(pid: 10, device: 100, rate: 48_000), count: 2))
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }
        guard let status = model.statistics?.replacement else { preconditionFailure("Missing status") }
        status.missedPlaybackDeadline.store(true, ordering: .releasing)
        try await eventually { model.isMonitoring && model.errorMessage?.contains("缓冲中") == true }

        // Keep reporting live callbacks but no quiet handoff.
        try await eventually {
            _ = status.renderedFrames.wrappingAdd(512, ordering: .relaxed)
            return model.isReconnecting
        }
        try await eventually { model.statistics?.replacement != nil && model.statistics?.replacement !== status }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop, .start(10, pack)])
        precondition(!status.nativeHandoffReady.load(ordering: .acquiring))
        model.stop()
        try await eventually { !model.isBusy }
        print("A continuously occupied fallback releases at the deadline and recovers.")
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
    private static func testDaemonExitAndRestart() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 20, device: 100, rate: 48_000)
        ])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }

        // The on-demand sound daemon is reclaimed by the system while idle; the tap
        // is already dead, so it must be released instead of being watched forever.
        hardware.daemonPresent = false
        try await eventually {
            let actions = await worker.actions()
            return model.isReconnecting && actions == [.start(10, pack), .stop]
        }

        // A new daemon instance appears on the next sound; rebuild against it.
        hardware.process = .init(id: 20, pid: 20, name: "systemsoundserverd")
        hardware.daemonPresent = true
        try await eventually {
            model.statistics?.outputDevice == 100 && model.statistics?.sampleRate == 48_000
        }
        let rebuilt = await worker.actions()
        precondition(rebuilt == [.start(10, pack), .stop, .start(20, pack)])
        precondition(hardware.fullListQueries == 1 && hardware.livenessQueries > 0,
                     "Only initial refresh should enumerate all audio processes")
        model.stop()
        try await eventually { !model.isBusy }
        print("A reclaimed sound daemon releases the tap; a restarted daemon rebuilds it.")
    }

    @MainActor
    private static func testIdleStallReconnects() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 10, device: 100, rate: 48_000)
        ])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }

        // Leave renderedFrames untouched: after ~1.8s of silence the aggregate is
        // treated as stalled and the tap is rebuilt against the same route.
        try await eventually {
            let actions = await worker.actions()
            return actions.count == 3 && model.isMonitoring
        }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop, .start(10, pack)])
        model.stop()
        try await eventually { !model.isBusy }
        print("A stalled audio line is rebuilt instead of stopping replacement.")
    }

    @MainActor
    private static func testWakeRebuilds() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([
            .init(pid: 10, device: 100, rate: 48_000),
            .init(pid: 10, device: 100, rate: 48_000)
        ])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.outputDevice == 100 }

        // Simulate the system waking from sleep while monitoring; the line can look
        // intact while the tap is stale, so a wake must proactively rebuild it.
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didWakeNotification, object: nil
        )
        try await eventually {
            let actions = await worker.actions()
            return actions.count == 3 && model.isMonitoring
        }
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop, .start(10, pack)])
        model.stop()
        try await eventually { !model.isBusy }
        print("Waking from sleep rebuilds a potentially stale tap.")
    }

    @MainActor
    private static func testScreenWakeKeepsHealthyTap() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.replacement != nil }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(!model.isReconnecting && model.statistics != nil)
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack)])
        let preloads = await worker.preloadCount()
        precondition(preloads == 0)
        model.stop()
        try await eventually { !model.isBusy }
        print("Display wake preserves an existing healthy tap.")
    }

    @MainActor
    private static func testWakeWhileWaitingForDaemon() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000), .init(pid: 20, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.replacement != nil }
        hardware.daemonPresent = false
        try await eventually { model.isReconnecting && hardware.changeSignal != nil }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await eventually { await worker.preloadCount() == 1 }
        // No tap is opened until a compatible device and actual audio process exist.
        let released = await worker.actions()
        precondition(released == [.start(10, pack), .stop])
        hardware.process = .init(id: 20, pid: 20, name: "systemsoundserverd")
        hardware.daemonPresent = true
        hardware.changeSignal?.yield(())
        try await eventually { model.statistics?.replacement != nil }
        let actions = await worker.actions()
        precondition(actions == released + [.start(20, pack)])
        precondition(hardware.changeSignal == nil)
        let preloads = await worker.preloadCount()
        precondition(preloads == 1)
        model.stop()
        try await eventually { !model.isBusy }
        print("Wake during daemon recovery requests one preload and rebinds on a route signal.")
    }

    @MainActor
    private static func testWakeCancellationRemovesListener() async throws {
        let hardware = FakeHardware()
        let worker = FakeTap([.init(pid: 10, device: 100, rate: 48_000)])
        let model = DiagnosticsModel(worker: worker, hardware: hardware.probe)
        model.startReplacement(pack: pack)
        try await eventually { model.statistics?.replacement != nil }
        hardware.daemonPresent = false
        try await eventually { model.isReconnecting && hardware.changeSignal != nil }
        model.stop()
        try await eventually { !model.isBusy }
        precondition(hardware.changeSignal == nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        let preloads = await worker.preloadCount()
        precondition(preloads == 0)
        let actions = await worker.actions()
        precondition(actions == [.start(10, pack), .stop])
        print("Cancellation unregisters route notifications and subsequent wake does not preload.")
    }

    @MainActor
    private static func eventually(timeout: Duration = .seconds(4), _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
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
        /// Toggled off to model the on-demand sound daemon being reclaimed while idle.
        var daemonPresent = true
        var changeSignal: AsyncStream<Void>.Continuation?
        var fullListQueries = 0
        var livenessQueries = 0

        var probe: DiagnosticsModel.HardwareProbe {
            .init(
                processes: { [self] in
                    fullListQueries += 1
                    return daemonPresent ? [process] : []
                },
                systemProcess: { [self] in daemonPresent ? process : nil },
                isProcessCurrent: { [self] expected in
                    livenessQueries += 1
                    return daemonPresent && process.id == expected.id && process.pid == expected.pid
                },
                output: { [self] compatibleOnly in
                    if compatibleOnly && !isCompatible { throw CocoaError(.featureUnsupported) }
                    return output
                },
                observeChanges: { [self] signal in
                    precondition(changeSignal == nil, "Duplicate listeners")
                    changeSignal = signal
                    return { [self] in changeSignal = nil }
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
        private var preloads = 0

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

        func prepareSystemSounds() { preloads += 1 }
        func preloadCount() -> Int { preloads }
        func actions() -> [Action] { history }
    }
}
