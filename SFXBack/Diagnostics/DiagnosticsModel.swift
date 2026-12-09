import AppKit
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class DiagnosticsModel {
    struct OutputRoute: Equatable {
        let id: AudioProcess.ID
        let rate: Double
        var map: StereoOutputMap? = nil
    }

    struct HardwareProbe {
        let processes: () throws -> [AudioProcess]
        let systemProcess: () throws -> AudioProcess?
        let isProcessCurrent: (AudioProcess) throws -> Bool
        let output: (_ compatibleOnly: Bool) throws -> OutputRoute
        var observeChanges: @MainActor (AsyncStream<Void>.Continuation) -> (() -> Void) = { _ in {} }

        @MainActor static let live = Self(
            processes: AudioProcess.list,
            systemProcess: AudioProcess.systemSoundProcess,
            isProcessCurrent: AudioProcess.isCurrent,
            output: { compatibleOnly in
                if compatibleOnly {
                    let output = try SystemSoundOutput()
                    return OutputRoute(
                        id: output.id, rate: try SystemSoundOutput.sampleRate(of: output.id), map: output.channelMap
                    )
                }
                let id = try SystemSoundOutput.currentID()
                return OutputRoute(
                    id: id, rate: try SystemSoundOutput.sampleRate(of: id),
                    map: try? SystemSoundOutput.stereoMap(of: id)
                )
            },
            observeChanges: AudioProcess.observeRouteChanges
        )
    }

    private struct RecoveryCandidate: Equatable {
        let output: OutputRoute
        let process: AudioProcess

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.output == rhs.output && lhs.process.id == rhs.process.id && lhs.process.pid == rhs.process.pid
        }
    }

    private enum State {
        case idle, starting, reconnecting, canceling, monitoring(TapStatistics), stopping
    }

    /// Consecutive fault-triggered rebuilds allowed before giving up. A session that
    /// stays healthy resets the budget, so isolated faults keep recovering.
    private static let maximumFaultReconnects = 5
    private static let healthySessionReset: Duration = .seconds(60)

    private let logger = Logger(subsystem: "com.shawnrain.sfxback", category: "InterfaceSounds")
    private let worker: any ProcessTapSession
    private let hardware: HardwareProbe
    private var state = State.idle
    private var reportingReplacementError = false
    private var manualStopDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var activePack: URL?
    @ObservationIgnored private var consecutiveFaultReconnects = 0
    @ObservationIgnored private var monitoringStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var supervision: Task<Void, Never>?
    @ObservationIgnored private var recoverySignal: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var wakePreloadRequested = false
    @ObservationIgnored private var lastWakeRequest: ContinuousClock.Instant?
    private(set) var isReplacing = false
    private(set) var processes: [AudioProcess] = []
    private(set) var errorMessage: String?
    var selectedProcessID: AudioProcess.ID?
    var replacementErrorMessage: String? { reportingReplacementError ? errorMessage : nil }
    var diagnosticErrorMessage: String? { reportingReplacementError ? nil : errorMessage }

    init(worker: any ProcessTapSession = ProcessTapWorker(), hardware: HardwareProbe = .live) {
        self.worker = worker
        self.hardware = hardware
        // Sleep can leave the aggregate running with a dead tap; rebuild after wake.
        // The model lives for the app session and the block captures self weakly,
        // so the observer needs no explicit removal.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWake(systemWake: true)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWake(systemWake: false)
            }
        }
    }

    var isBusy: Bool {
        if case .idle = state { return false }
        return true
    }

    var isMonitoring: Bool {
        switch state {
        case .starting, .reconnecting, .monitoring: true
        case .idle, .canceling, .stopping: false
        }
    }

    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    var isReconnecting: Bool {
        if case .reconnecting = state { return true }
        return false
    }

    var isStoppingReplacement: Bool { manualStopDeadline != nil }

    var statistics: TapStatistics? {
        if case let .monitoring(statistics) = state { return statistics }
        return nil
    }

    func refresh() {
        guard !isBusy else { return }
        reportingReplacementError = false
        do {
            let previous = processes.first { $0.id == selectedProcessID }
            processes = try hardware.processes()
            selectedProcessID = processes.first { $0.id == previous?.id && $0.pid == previous?.pid }?.id
                ?? processes.first { $0.name == "systemsoundserverd" }?.id
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func start() {
        guard !isBusy else { return }
        if processes.isEmpty {
            refresh()
        }
        guard let process = processes.first(where: { $0.id == selectedProcessID }) else { return }
        start(process: process, replacementPack: nil)
    }

    func startReplacement(pack: URL) {
        guard !isBusy else { return }
        refresh()
        reportingReplacementError = true
        guard errorMessage == nil else { return }
        guard let process = processes.first(where: { $0.name == "systemsoundserverd" }) else {
            // Fresh sessions may not have played any system sounds yet. Keep
            // the explicit enable request and use the cancellable recovery path.
            prepareStart(replacementPack: pack)
            requestWakePreload()
            reconnect(pack: pack, releasingCurrentTap: false)
            return
        }
        selectedProcessID = process.id
        start(process: process, replacementPack: pack)
    }

    private func prepareStart(replacementPack: URL?) {
        reportingReplacementError = replacementPack != nil
        isReplacing = replacementPack != nil
        activePack = replacementPack
        wakePreloadRequested = false
        lastWakeRequest = nil
        consecutiveFaultReconnects = 0
        monitoringStartedAt = nil
        manualStopDeadline = nil
        errorMessage = nil
    }

    private func start(process: AudioProcess, replacementPack: URL?) {
        guard !isBusy else { return }
        prepareStart(replacementPack: replacementPack)
        state = .starting
        startupTask = Task {
            defer { startupTask = nil }
            do {
                await worker.discardCachedRules()
                try Task.checkCancellation()
                let statistics = try await worker.start(process: process, replacementPack: replacementPack)
                if case .canceling = state {
                    await worker.stop()
                    await worker.discardCachedRules()
                    state = .idle
                    isReplacing = false
                    activePack = nil
                } else {
                    startMonitoring(statistics, process: process, pack: replacementPack)
                }
            } catch {
                await worker.discardCachedRules()
                if case .starting = state {
                    errorMessage = error.localizedDescription
                }
                state = .idle
                isReplacing = false
                activePack = nil
            }
        }
    }

    private func startMonitoring(_ statistics: TapStatistics, process: AudioProcess, pack: URL?) {
        state = .monitoring(statistics)
        monitoringStartedAt = ContinuousClock.now
        if let status = statistics.replacement, let output = statistics.outputDevice, let pack {
            watchReplacement(
                status: status, output: OutputRoute(id: output, rate: statistics.sampleRate, map: statistics.outputMap),
                process: process, pack: pack
            )
        }
    }

    private func watchReplacement(
        status: InterfaceSoundRouter.Status, output: OutputRoute, process: AudioProcess, pack: URL
    ) {
        supervision = Task {
            var lastFrames: UInt64 = 0
            var idleTicks = 0
            var loggedCount: UInt64 = 0
            var loggedDiscontinuities: UInt64 = 0
            var releaseDeadline: ContinuousClock.Instant?
            while !Task.isCancelled {
                let isDraining = releaseDeadline != nil || manualStopDeadline != nil
                do { try await Task.sleep(for: isDraining ? .milliseconds(40) : .milliseconds(300)) }
                catch { return }
                guard !Task.isCancelled else { return }
                let frames = status.renderedFrames.load(ordering: .relaxed)
                idleTicks = frames == lastFrames ? idleTicks + 1 : 0
                lastFrames = frames
                // Reset the fault budget only after a healthy, advancing session.
                if idleTicks != 0 || status.missedPlaybackDeadline.load(ordering: .acquiring)
                    || status.incompatibleBuffers.load(ordering: .relaxed) {
                    monitoringStartedAt = nil
                } else {
                    let now = ContinuousClock.now
                    if let started = monitoringStartedAt {
                        if now >= started.advanced(by: Self.healthySessionReset) {
                            consecutiveFaultReconnects = 0
                        }
                    } else {
                        monitoringStartedAt = now
                    }
                }
                let discontinuities = status.inputDiscontinuities.load(ordering: .relaxed)
                if discontinuities != loggedDiscontinuities {
                    logger.notice("System audio sample clock discontinuities: \(discontinuities)")
                    loggedDiscontinuities = discontinuities
                }
                let count = status.replacements.load(ordering: .relaxed)
                if count != loggedCount {
                    let last = status.lastRule.load(ordering: .relaxed)
                    if status.ruleNames.indices.contains(last) {
                        let breakdown = zip(status.ruleNames, status.ruleCounts).map { name, counter in
                            "\(name)=\(counter.value.load(ordering: .relaxed))"
                        }.joined(separator: ", ")
                        logger.info("Replaced \(status.ruleNames[last], privacy: .public) (session count \(count), \(breakdown, privacy: .public))")
                    }
                    loggedCount = count
                }
                let current = try? hardware.output(false)
                // The sound daemon is launched on demand and reclaimed by JETSAM when idle.
                // A stale AudioObjectID keeps reporting its old PID, so liveness must come
                // from the current process list: absence means the tap is already dead.
                let processIsCurrent = (try? hardware.isProcessCurrent(process)) == true
                if current?.id != output.id
                    || current?.map != output.map
                    || current.map({ abs($0.rate - output.rate) < 0.5 }) != true
                    || !processIsCurrent {
                    if manualStopDeadline != nil {
                        finishStopping()
                    } else {
                        reconnect(pack: pack)
                    }
                    return
                }
                if status.missedPlaybackDeadline.load(ordering: .acquiring) {
                    let now = ContinuousClock.now
                    if releaseDeadline == nil {
                        let missing = status.framesMissingAtDeadline.load(ordering: .relaxed)
                        logger.error("Interface DSP missed a playback deadline (\(missing) frames); routing original audio")
                        releaseDeadline = now.advanced(by: .milliseconds(600))
                        errorMessage = "处理超时，正在播放缓冲中的系统原声。"
                    }
                    let faultDeadline = releaseDeadline ?? now
                    let deadline = min(faultDeadline, manualStopDeadline ?? faultDeadline)
                    if status.nativeHandoffReady.load(ordering: .acquiring)
                        || status.incompatibleBuffers.load(ordering: .relaxed)
                        || now >= deadline {
                        if manualStopDeadline == nil {
                            if rebuildAfterFault(pack: pack) { return }
                            errorMessage = "音效处理连续超时，已恢复系统原声。请在系统负载降低后重新启用。"
                        } else {
                            errorMessage = nil
                        }
                        finishStopping()
                        return
                    }
                    continue
                }
                if status.incompatibleBuffers.load(ordering: .relaxed) {
                    errorMessage = "系统音效线路已变化或回放中断，已恢复系统原声。"
                    finishStopping()
                    return
                }
                // The aggregate stopped delivering callbacks. Rebuild instead of giving
                // up, unless a manual stop is draining or the retry budget is spent.
                if idleTicks >= 6 {
                    if manualStopDeadline == nil {
                        if rebuildAfterFault(pack: pack) {
                            return
                        }
                        errorMessage = "音频线路反复中断，已停止自动替换，请手动重新启用。"
                    }
                    finishStopping()
                    return
                }
                if let manualStopDeadline,
                   status.nativeHandoffReady.load(ordering: .acquiring) || ContinuousClock.now >= manualStopDeadline {
                    finishStopping()
                    return
                }
            }
        }
    }

    /// Reconnects after a recoverable fault unless the retry budget is exhausted.
    /// Returns true when a rebuild was started.
    private func rebuildAfterFault(pack: URL) -> Bool {
        guard consecutiveFaultReconnects < Self.maximumFaultReconnects else { return false }
        consecutiveFaultReconnects += 1
        let attempt = consecutiveFaultReconnects
        let delay = Duration.milliseconds(min(500 * (1 << (attempt - 1)), 5_000))
        logger.notice("Audio processing fault; releasing the tap before retry (attempt \(attempt))")
        errorMessage = "已恢复系统原声，稍后自动重试。"
        reconnect(pack: pack, cooldown: delay)
        return true
    }

    private func handleWake(systemWake: Bool) {
        guard let pack = activePack else { return }
        if case .monitoring = state {
            // A wake must not reopen a tap the user is already stopping.
            if manualStopDeadline != nil {
                finishStopping()
                return
            }
            // Screen-only wake should not interrupt a healthy tap. If the
            // system service disappeared while the display was asleep, recover.
            if !systemWake, (try? hardware.systemProcess()) != nil {
                return
            }
            requestWakePreload()
            reconnect(pack: pack)
        } else if case .reconnecting = state {
            // The service may already have been reclaimed while the screen slept.
            requestWakePreload()
            recoverySignal?.yield(())
        }
    }

    private func requestWakePreload() {
        let now = ContinuousClock.now
        // Screen and system wake notifications can arrive together.
        guard lastWakeRequest.map({ $0.duration(to: now) >= .seconds(2) }) ?? true else { return }
        lastWakeRequest = now
        wakePreloadRequested = true
    }

    private func reconnect(pack: URL, cooldown: Duration = .zero, releasingCurrentTap: Bool = true) {
        supervision?.cancel()
        supervision = nil
        state = .reconnecting
        if releasingCurrentTap {
            logger.notice("Releasing the previous tap; waiting for a compatible audio path")
        } else {
            logger.notice("Waiting for the initial system audio path")
        }
        startupTask = Task {
            defer { startupTask = nil }
            if releasingCurrentTap {
                await worker.stop()
            } else {
                await worker.discardCachedRules()
            }
            do {
                try Task.checkCancellation()
                if cooldown > .zero {
                    try await Task.sleep(for: cooldown)
                }
                var retryDelay = Duration.milliseconds(500)
                while true {
                    let candidate = try await waitForOutput()
                    try Task.checkCancellation()
                    do {
                        let statistics = try await worker.start(process: candidate.process, replacementPack: pack)
                        if Task.isCancelled {
                            await worker.stop()
                            throw CancellationError()
                        }
                        selectedProcessID = candidate.process.id
                        errorMessage = nil
                        startMonitoring(statistics, process: candidate.process, pack: pack)
                        return
                    } catch is SystemSoundOutputNotReady {
                        // The worker releases the unmuted tap before returning this error.
                        try await Task.sleep(for: retryDelay)
                        retryDelay = min(retryDelay * 2, .seconds(5))
                    }
                }
            } catch {
                await worker.discardCachedRules()
                if case .reconnecting = state {
                    errorMessage = error.localizedDescription
                }
                state = .idle
                isReplacing = false
                activePack = nil
            }
        }
    }

    private func waitForOutput() async throws -> RecoveryCandidate {
        let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        recoverySignal = signal
        let removeListeners = hardware.observeChanges(signal)
        // Property notifications provide the fast path. Keep a low-frequency
        // fallback for devices/processes that don't deliver a notification.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
        timer.setEventHandler { signal.yield(()) }
        timer.activate()
        defer {
            timer.cancel()
            removeListeners()
            signal.finish()
            recoverySignal = nil
        }
        signal.yield(())
        for await _ in events {
            try Task.checkCancellation()
            if wakePreloadRequested {
                wakePreloadRequested = false
                if (try? hardware.systemProcess()) == nil {
                    await worker.prepareSystemSounds()
                    try Task.checkCancellation()
                }
            }
            if let candidate = recoveryCandidate() {
                // Still require two consistent readings. Do not wait an entire
                // polling interval once the system reports a usable route.
                try await Task.sleep(for: .milliseconds(50))
                if recoveryCandidate() == candidate { return candidate }
            }
        }
        throw CancellationError()
    }

    private func recoveryCandidate() -> RecoveryCandidate? {
        // Avoid querying stream/format properties while the daemon is absent.
        guard let process = try? hardware.systemProcess(),
              let route = try? hardware.output(true),
              (8_000 ... 192_000).contains(route.rate) else { return nil }
        return RecoveryCandidate(output: route, process: process)
    }

    func stop() {
        switch state {
        case .starting, .reconnecting:
            errorMessage = nil
            state = .canceling
            startupTask?.cancel()
        case let .monitoring(statistics):
            errorMessage = nil
            guard let status = statistics.replacement else {
                finishStopping()
                return
            }
            if status.nativeHandoffReady.load(ordering: .acquiring) {
                finishStopping()
            } else if manualStopDeadline == nil {
                manualStopDeadline = ContinuousClock.now.advanced(by: .milliseconds(600))
            }
        case .idle, .canceling, .stopping:
            break
        }
    }

    private func finishStopping() {
        supervision?.cancel()
        supervision = nil
        manualStopDeadline = nil
        activePack = nil
        consecutiveFaultReconnects = 0
        state = .stopping
        Task {
            await worker.stop()
            await worker.discardCachedRules()
            state = .idle
            isReplacing = false
        }
    }
}
