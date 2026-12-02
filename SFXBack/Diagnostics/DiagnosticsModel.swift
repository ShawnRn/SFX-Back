import Foundation
import Observation

@MainActor
@Observable
final class DiagnosticsModel {
    private enum State {
        case idle, starting, canceling, monitoring(TapStatistics), stopping
    }

    private let worker = ProcessTapWorker()
    private var state = State.idle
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
        guard !isBusy, let process = processes.first(where: { $0.id == selectedProcessID }) else { return }
        state = .starting
        errorMessage = nil
        Task {
            do {
                let statistics = try await worker.start(process: process)
                if case .canceling = state {
                    await worker.stop()
                    state = .idle
                } else {
                    state = .monitoring(statistics)
                }
            } catch {
                if case .starting = state {
                    errorMessage = error.localizedDescription
                }
                state = .idle
            }
        }
    }

    func stop() {
        switch state {
        case .starting:
            state = .canceling
        case .monitoring:
            state = .stopping
            Task {
                await worker.stop()
                state = .idle
            }
        case .idle, .canceling, .stopping:
            break
        }
    }
}
