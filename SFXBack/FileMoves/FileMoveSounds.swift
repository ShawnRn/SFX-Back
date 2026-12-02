import AudioToolbox
import Dispatch
import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class FileMoveSounds {
    private(set) var isEnabled = false
    private(set) var playbackCount = 0
    private(set) var errorMessage: String?

    private let logger = Logger(subsystem: "com.shawnrain.sfxback", category: "FileMoves")
    @ObservationIgnored private var session: UUID?
    @ObservationIgnored private var monitor: FileMoveMonitor?
    @ObservationIgnored private var sound: SystemSoundID?
    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    @ObservationIgnored private var securedURLs: [URL] = []
    @ObservationIgnored private var pendingMoves = 0
    @ObservationIgnored private var lastMoveAt: UInt64 = 0
    @ObservationIgnored private var nativeFinderCue: (() -> UInt64?)?

    func start(folder: URL, audio: URL, nativeFinderCue: @escaping () -> UInt64?) {
        guard !isEnabled else { return }
        let session = UUID()
        self.session = session
        self.nativeFinderCue = nativeFinderCue
        for url in [folder, audio] where url.startAccessingSecurityScopedResource() {
            securedURLs.append(url)
        }
        do {
            var id: SystemSoundID = 0
            try checkAudioStatus(AudioServicesCreateSystemSoundID(audio as CFURL, &id), operation: "载入文件移动提示音")
            sound = id
            monitor = try FileMoveMonitor(folder: folder) { [weak self] count in
                guard let self, self.session == session else { return }
                schedulePlayback(for: count)
            } onInvalidation: { [weak self] in
                guard let self, self.session == session else { return }
                stop()
                errorMessage = "文件夹已移动或事件记录不连续，补播已停用。"
            }
            playbackCount = 0
            errorMessage = nil
            isEnabled = true
        } catch {
            stop()
            errorMessage = error.localizedDescription
        }
    }

    isolated deinit {
        stop()
    }

    func stop() {
        session = nil
        playbackTask?.cancel()
        playbackTask = nil
        pendingMoves = 0
        lastMoveAt = 0
        nativeFinderCue = nil
        monitor?.stop()
        monitor = nil
        if let sound {
            AudioServicesDisposeSystemSoundID(sound)
            self.sound = nil
        }
        for url in securedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        securedURLs.removeAll()
        isEnabled = false
    }

    private func schedulePlayback(for count: Int) {
        lastMoveAt = DispatchTime.now().uptimeNanoseconds
        pendingMoves += count
        guard playbackTask == nil else { return }
        let firstMoveAt = lastMoveAt
        let delay: Duration = nativeFinderCue?() == nil ? .milliseconds(100) : .milliseconds(220)
        playbackTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let sound else { return }
            defer {
                pendingMoves = 0
                playbackTask = nil
            }
            if let cueAt = nativeFinderCue?(), cueAt > 0,
               cueAt + 160_000_000 >= firstMoveAt,
               cueAt <= lastMoveAt + 220_000_000 {
                logger.info("Skipped file move fallback because the Finder system sound was already replaced")
                return
            }
            AudioServicesPlaySystemSound(sound)
            playbackCount += 1
            logger.info("Played the file move sound for \(self.pendingMoves) matched items")
        }
    }
}
