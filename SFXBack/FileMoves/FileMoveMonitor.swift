import CoreServices
import Darwin
import Foundation

/// Watches one directory tree. File IDs in FSEvents are inode numbers, scoped here to the root device.
@MainActor
final class FileMoveMonitor {
    private struct Rename {
        var departure: String?
        var arrival: String?
        var observed: ContinuousClock.Instant
    }

    private let rootPath: String
    private let device: dev_t
    private let onMoves: (Int) -> Void
    private let onInvalidation: () -> Void
    private let clock = ContinuousClock()
    private var pending: [UInt64: Rename] = [:]
    private var stream: FSEventStreamRef?
    private var began = false

    init(folder: URL, onMoves: @escaping (Int) -> Void, onInvalidation: @escaping () -> Void) throws {
        guard let canonical = realpath(folder.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(canonical) }
        rootPath = String(cString: canonical)
        var info = stat()
        guard lstat(rootPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        device = info.st_dev
        self.onMoves = onMoves
        self.onInvalidation = onInvalidation

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf
        guard let created = FSEventStreamCreate(nil, { _, info, count, raw, flags, _ in
            guard let info else { return }
            let monitor = Unmanaged<FileMoveMonitor>.fromOpaque(info).takeUnretainedValue()
            let entries = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as NSArray
            // The stream is explicitly delivered on the main dispatch queue.
            MainActor.assumeIsolated {
                monitor.consume(entries, flags: UnsafeBufferPointer(start: flags, count: count))
            }
        }, &context, [rootPath] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.07, FSEventStreamCreateFlags(flags)) else {
            throw Self.startError
        }
        stream = created
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            stop()
            throw Self.startError
        }
        began = true
    }

    isolated deinit {
        stop()
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        if began {
            FSEventStreamStop(stream)
            began = false
        }
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        pending.removeAll()
    }

    private func consume(_ entries: NSArray, flags: UnsafeBufferPointer<FSEventStreamEventFlags>) {
        let unreliable = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)
        if flags.contains(where: { $0 & unreliable != 0 }) {
            pending.removeAll()
            Task { onInvalidation() }
            return
        }

        let now = clock.now
        pending = pending.filter { $0.value.observed.duration(to: now) < .milliseconds(450) }
        var moves = 0
        for index in flags.indices {
            guard flags[index] & UInt32(kFSEventStreamEventFlagItemRenamed) != 0,
                  flags[index] & UInt32(kFSEventStreamEventFlagItemIsHardlink) == 0,
                  let event = entries[index] as? [String: Any],
                  let path = event[kFSEventStreamEventExtendedDataPathKey] as? String,
                  let fileID = (event[kFSEventStreamEventExtendedFileIDKey] as? NSNumber)?.uint64Value,
                  fileID > 0, path.hasPrefix(rootPath + (rootPath.hasSuffix("/") ? "" : "/")) else { continue }

            var info = stat()
            var rename = pending[fileID] ?? Rename(observed: now)
            if lstat(path, &info) == 0 {
                guard info.st_dev == device, info.st_ino == fileID else { continue }
                rename.arrival = path
            } else {
                guard errno == ENOENT || errno == ENOTDIR else { continue }
                let parent = (path as NSString).deletingLastPathComponent
                guard lstat(parent, &info) == 0, info.st_dev == device else { continue }
                rename.departure = path
            }
            if let from = rename.departure, let to = rename.arrival {
                pending.removeValue(forKey: fileID)
                if (from as NSString).deletingLastPathComponent != (to as NSString).deletingLastPathComponent {
                    moves += 1
                }
            } else if pending.count < 2_048 || pending[fileID] != nil {
                pending[fileID] = rename
            }
        }
        if moves > 0 {
            onMoves(moves)
        }
    }

    private static var startError: CocoaError {
        CocoaError(.fileReadNoPermission, userInfo: [
            NSLocalizedDescriptionKey: "无法监听所选文件夹。"
        ])
    }
}
