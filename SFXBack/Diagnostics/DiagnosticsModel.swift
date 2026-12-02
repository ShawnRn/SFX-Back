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
        let processID: (AudioProcess.ID) throws -> Int32
        let output: (_ compatibleOnly: Bool) throws -> OutputRoute

        @MainActor static let live = Self(
            processes: AudioProcess.list, processID: AudioProcess.processID,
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
            }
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

    private let logger = Logger(subsystem: "com.shawnrain.sfxback", category: "InterfaceSounds")
    private let worker: any ProcessTapSession
    private let hardware: HardwareProbe
    private var state = State.idle
    private var reportingReplacementError = false
    private var manualStopDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var supervision: Task<Void, Never>?
    private(set) var isReplacing = false
    private(set) var processes: [AudioProcess] = []
    private(set) var errorMessage: String?
    var selectedProcessID: AudioProcess.ID?
    var replacementErrorMessage: String? { reportingReplacementError ? errorMessage : nil }
    var diagnosticErrorMessage: String? { reportingReplacementError ? nil : errorMessage }

    init(worker: any ProcessTapSession = ProcessTapWorker(), hardware: HardwareProbe = .live) {
        self.worker = worker
        self.hardware = hardware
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
        guard let process = processes.first(where: { $0.name == "systemsoundserverd" }) else {
            errorMessage = "系统音效进程尚未出现。请先触发一次系统提示音。"
            return
        }
        selectedProcessID = process.id
        start(process: process, replacementPack: pack)
    }

    private func start(process: AudioProcess, replacementPack: URL?) {
        guard !isBusy else { return }
        reportingReplacementError = replacementPack != nil
        isReplacing = replacementPack != nil
        state = .starting
        manualStopDeadline = nil
        errorMessage = nil
        startupTask = Task {
            defer { startupTask = nil }
            do {
                let statistics = try await worker.start(process: process, replacementPack: replacementPack)
                if case .canceling = state {
                    await worker.stop()
                    state = .idle
                    isReplacing = false
                } else {
                    startMonitoring(statistics, process: process, pack: replacementPack)
                }
            } catch {
                if case .starting = state {
                    errorMessage = error.localizedDescription
                }
                state = .idle
                isReplacing = false
            }
        }
    }

    private func startMonitoring(_ statistics: TapStatistics, process: AudioProcess, pack: URL?) {
        state = .monitoring(statistics)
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
                if current?.id != output.id
                    || current?.map != output.map
                    || current.map({ abs($0.rate - output.rate) < 0.5 }) != true
                    || (try? hardware.processID(process.id)) != process.pid {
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
                        errorMessage = "音效处理超过回放时间，已恢复系统原声。"
                        finishStopping()
                        return
                    }
                    continue
                }
                if status.incompatibleBuffers.load(ordering: .relaxed) || idleTicks >= 6 {
                    errorMessage = "系统音效线路已变化或回放中断，已恢复系统原声。"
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

    private func reconnect(pack: URL) {
        supervision = nil
        state = .reconnecting
        logger.notice("System audio route changed; releasing the previous tap before reconnecting")
        startupTask = Task {
            defer { startupTask = nil }
            await worker.stop()
            do {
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
                if case .reconnecting = state {
                    errorMessage = error.localizedDescription
                }
                state = .idle
                isReplacing = false
            }
        }
    }

    private func waitForOutput() async throws -> RecoveryCandidate {
        var previous: RecoveryCandidate?
        while true {
            try Task.checkCancellation()
            if let route = try? hardware.output(true),
               (8_000 ... 192_000).contains(route.rate),
               let process = (try? hardware.processes())?.first(where: { $0.name == "systemsoundserverd" }) {
                let candidate = RecoveryCandidate(output: route, process: process)
                if candidate == previous { return candidate }
                previous = candidate
            } else {
                previous = nil
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func stop() {
        switch state {
        case .starting, .reconnecting:
            state = .canceling
            startupTask?.cancel()
        case let .monitoring(statistics):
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
        state = .stopping
        Task {
            await worker.stop()
            state = .idle
            isReplacing = false
        }
    }
}
