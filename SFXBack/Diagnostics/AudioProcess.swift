import CoreAudio
import Darwin
import Dispatch

struct AudioProcess: Identifiable, Sendable {
    let id: AudioObjectID
    let pid: pid_t
    let name: String

    var label: String {
        "\(name) (\(pid))"
    }

    private static func objectIDs() throws -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        try checkAudioStatus(
            AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size),
            operation: "读取音频进程数量"
        )
        guard size >= MemoryLayout<AudioObjectID>.stride else { return [] }

        var objects = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        try checkAudioStatus(objects.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }, operation: "读取音频进程列表")

        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }

    /// Confirm membership before reading the one known process PID. A stale
    /// AudioObjectID alone can still return the old PID after daemon reclamation.
    static func isCurrent(_ process: Self) throws -> Bool {
        guard try objectIDs().contains(process.id) else { return false }
        return try processID(for: process.id) == process.pid
    }

    static func systemSoundProcess() throws -> Self? {
        for id in try objectIDs() {
            guard let pid = try? processID(for: id), pid > 0 else { continue }
            if processName(for: pid) == "systemsoundserverd" {
                return Self(id: id, pid: pid, name: "systemsoundserverd")
            }
        }
        return nil
    }

    static func list() throws -> [Self] {
        return try objectIDs().compactMap { id in
            // A process may exit while the list is being read.
            guard let pid = try? processID(for: id), pid > 0 else { return nil }
            return Self(id: id, pid: pid, name: processName(for: pid))
        }.sorted {
            $0.name == $1.name ? $0.pid < $1.pid : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func processName(for pid: pid_t) -> String {
        var name = [UInt8](repeating: 0, count: 256)
        let nameLength = name.withUnsafeMutableBytes {
            proc_name(pid, $0.baseAddress, UInt32($0.count))
        }
        if nameLength > 0 {
            return String(decoding: name.prefix(Int(nameLength)).prefix { $0 != 0 }, as: UTF8.self)
        }

        // The executable path can still be visible for system-owned processes.
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let pathLength = path.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard pathLength > 0 else { return "未知进程" }
        let executable = String(decoding: path.prefix(Int(pathLength)).prefix { $0 != 0 }, as: UTF8.self)
        return executable.split(separator: "/").last.map(String.init) ?? "未知进程"
    }

    /// Wake a waiting recovery on system route/process changes. Failed listener
    /// registration is harmless: the caller also polls at a low frequency.
    @MainActor
    static func observeRouteChanges(_ continuation: AsyncStream<Void>.Continuation) -> () -> Void {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let queue = DispatchQueue.main
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            continuation.yield(())
        }
        var registered: [AudioObjectPropertyAddress] = []
        for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDefaultSystemOutputDevice,
                         kAudioHardwarePropertyDevices] {
            var address = property(selector)
            if AudioObjectAddPropertyListenerBlock(system, &address, queue, block) == noErr {
                registered.append(address)
            }
        }
        return {
            for var address in registered {
                AudioObjectRemovePropertyListenerBlock(system, &address, queue, block)
            }
        }
    }

    static func processID(for id: AudioObjectID) throws -> pid_t {
        var address = property(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &pid),
            operation: "读取进程 PID"
        )
        return pid
    }
}
