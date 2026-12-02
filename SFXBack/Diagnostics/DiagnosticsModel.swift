import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class DiagnosticsModel {
    private enum State {
        case idle, starting, canceling, monitoring(TapStatistics), stopping
    }

    private let logger = Logger(subsystem: "com.shawnrain.sfxback", category: "InterfaceSounds")
    private let worker = ProcessTapWorker()
    private var state = State.idle
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var supervision: Task<Void, Never>?
    private(set) var isReplacing = false
    private(set) var processes: [AudioProcess] = []
    private(set) var errorMessage: String?
    var selectedProcessID: AudioProcess.ID?

    var isBusy: Bool {
        if case .idle = state { return false }
        return true
    }

    var isMonitoring: Bool {
        switch state {
        case .starting, .monitoring: true
        case .idle, .canceling, .stopping: false
        }
    }

    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    var statistics: TapStatistics? {
        if case let .monitoring(statistics) = state { return statistics }
        return nil
    }

    func refresh() {
        guard !isBusy else { return }
        do {
            let previous = processes.first { $0.id == selectedProcessID }
            processes = try AudioProcess.list()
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
        guard let process = processes.first(where: { $0.name == "systemsoundserverd" }) else {
            errorMessage = "系统音效进程尚未出现。请先触发一次系统提示音。"
            return
        }
        selectedProcessID = process.id
        start(process: process, replacementPack: pack)
    }

    private func start(process: AudioProcess, replacementPack: URL?) {
        guard !isBusy else { return }
        isReplacing = replacementPack != nil
        state = .starting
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
                    state = .monitoring(statistics)
                    if let status = statistics.replacement, let output = statistics.outputDevice {
                        watchReplacement(status: status, output: output, rate: statistics.sampleRate, process: process)
                    }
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

    private func watchReplacement(status: InterfaceSoundRouter.Status, output: AudioProcess.ID, rate: Double, process: AudioProcess) {
        supervision = Task {
            var lastFrames: UInt64 = 0
            var idleTicks = 0
            var loggedCount: UInt64 = 0
            var loggedDiscontinuities: UInt64 = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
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
                if status.missedPlaybackDeadline.load(ordering: .relaxed) {
                    let missing = status.framesMissingAtDeadline.load(ordering: .relaxed)
                    logger.error("Interface DSP missed a playback deadline (\(missing) frames); routing original audio")
                    errorMessage = "音效处理超过回放时间，已恢复系统原声。"
                    stop()
                    return
                }
                if status.incompatibleBuffers.load(ordering: .relaxed)
                    || (try? SystemSoundOutput.currentID()) != output
                    || (try? SystemSoundOutput.sampleRate(of: output)).map({ abs($0 - rate) < 0.5 }) != true
                    || (try? AudioProcess.processID(for: process.id)) != process.pid
                    || idleTicks >= 6 {
                    errorMessage = "系统音效线路已变化或回放中断，已恢复系统原声。"
                    stop()
                    return
                }
            }
        }
    }

    func stop() {
        switch state {
        case .starting:
            state = .canceling
            startupTask?.cancel()
        case .monitoring:
            supervision?.cancel()
            supervision = nil
            state = .stopping
            Task {
                await worker.stop()
                state = .idle
                isReplacing = false
            }
        case .idle, .canceling, .stopping:
            break
        }
    }
}
