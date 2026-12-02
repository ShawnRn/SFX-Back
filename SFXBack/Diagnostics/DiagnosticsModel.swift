import Foundation
import Observation

@MainActor
@Observable
final class DiagnosticsModel {
    private(set) var processes: [AudioProcess] = []
    private(set) var errorMessage: String?
    var selectedProcessID: AudioProcess.ID?
    private(set) var tap: ProcessTap?

    var isMonitoring: Bool {
        tap != nil
    }

    func refresh() {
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
        guard tap == nil, let process = processes.first(where: { $0.id == selectedProcessID }) else { return }
        do {
            tap = try ProcessTap(process: process)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}
