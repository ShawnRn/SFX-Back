import CoreAudio
import Foundation

// Read-only feasibility probe. No device creation, route changes, I/O, or capture.
@main
struct SystemSoundRouteProbe {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func main() throws {
        let media = try uint32(system, kAudioHardwarePropertyDefaultOutputDevice)
        let effects = try uint32(system, kAudioHardwarePropertyDefaultSystemOutputDevice)
        print("Media output:         \(media)")
        print("System sound output:  \(effects)")
        print("Current routes:       \(media == effects ? "shared" : "separate")")
        var address = property(kAudioHardwarePropertyDefaultSystemOutputDevice)
        var settable = DarwinBoolean(false)
        try checkAudioStatus(AudioObjectIsPropertySettable(system, &address, &settable),
                             operation: "查询系统音效路由属性")
        print("System output property settable: \(settable.boolValue)")
        print("\nDevice list (output capability):")
        for id in try devices() {
            let name = (try? deviceName(id)) ?? "Unknown"
            let mediaEligible = eligibility(id, kAudioDevicePropertyDeviceCanBeDefaultDevice)
            let systemEligible = eligibility(id, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice)
            print("  [\(id)] \(name) | media=\(mediaEligible) effects=\(systemEligible)")
        }
        print("\nRead-only inventory; actual independent routing, event coverage and privacy behavior are not tested.")
    }

    static func devices() throws -> [AudioObjectID] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        try checkAudioStatus(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size),
                             operation: "读取设备列表大小")
        guard size > 0 else { return [] }
        var ids = Array(repeating: AudioObjectID(kAudioObjectUnknown),
                        count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        try checkAudioStatus(ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }, operation: "读取设备列表")
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }

    static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> UInt32 {
        var address = property(selector)
        address.mScope = scope
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try checkAudioStatus(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value),
                             operation: "读取音频属性")
        return value
    }

    static func eligibility(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        guard let value = try? uint32(id, selector, scope: kAudioObjectPropertyScopeOutput) else { return "unavailable" }
        return value == 0 ? "no" : "yes"
    }

    static func deviceName(_ id: AudioObjectID) throws -> String {
        var address = property(kAudioObjectPropertyName)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        try checkAudioStatus(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value),
                             operation: "读取设备名称")
        return value?.takeRetainedValue() as String? ?? "Unknown"
    }
}
