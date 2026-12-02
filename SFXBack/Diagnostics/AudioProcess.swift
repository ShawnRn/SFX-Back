import CoreAudio
import Darwin

struct AudioProcess: Identifiable, Sendable {
    let id: AudioObjectID
    let pid: pid_t
    let name: String

    var label: String {
        "\(name) (\(pid))"
    }

    static func list() throws -> [Self] {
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

        return objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride).compactMap { id in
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
