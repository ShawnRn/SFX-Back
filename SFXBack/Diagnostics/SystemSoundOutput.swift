import CoreAudio
import Foundation

struct SystemSoundOutput: Sendable {
    let id: AudioObjectID
    let uid: String
    let channels: Int

    static func currentID() throws -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var address = property(kAudioHardwarePropertyDefaultSystemOutputDevice)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id),
            operation: "读取系统音效输出设备"
        )
        guard id != kAudioObjectUnknown else { throw unsupported() }
        return id
    }

    init() throws {
        id = try Self.currentID()
        var address = property(kAudioDevicePropertyDeviceUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value),
            operation: "读取输出设备 UID"
        )
        guard let value else { throw Self.unsupported() }
        uid = value.takeRetainedValue() as String

        // The physical device must contribute only playback streams to the aggregate.
        channels = try Self.streamChannels(of: id, scope: kAudioObjectPropertyScopeOutput)
        guard try Self.streamChannels(of: id, scope: kAudioObjectPropertyScopeInput) == 0,
              (1 ... 2).contains(channels) else {
            throw Self.unsupported()
        }
    }

    static func sampleRate(of id: AudioObjectID) throws -> Double {
        var address = property(kAudioDevicePropertyNominalSampleRate)
        var rate = Double.zero
        var size = UInt32(MemoryLayout<Double>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate),
            operation: "读取输出设备采样率"
        )
        return rate
    }

    static func bufferFrameCount(of id: AudioObjectID) throws -> Int {
        var address = property(kAudioDevicePropertyBufferFrameSize)
        var count: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &count),
            operation: "读取系统音效设备缓冲大小"
        )
        guard (1 ... 8_192).contains(count) else { throw unsupported() }
        return Int(count)
    }

    static func validateAggregate(_ id: AudioObjectID, rate: Double, outputChannels: Int) throws {
        guard try streamChannels(of: id, scope: kAudioObjectPropertyScopeInput) == 2,
              try streamChannels(of: id, scope: kAudioObjectPropertyScopeOutput) == outputChannels else {
            throw unsupported()
        }
        var address = property(kAudioDevicePropertyStreamFormat)
        address.mScope = kAudioObjectPropertyScopeOutput
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format),
            operation: "读取界面音效输出格式"
        )
        guard isFloatPCM(format), format.mChannelsPerFrame == UInt32(outputChannels), abs(format.mSampleRate - rate) < 0.5 else {
            throw unsupported()
        }
    }

    static func isFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsPacked != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian
            && format.mBitsPerChannel == 32
    }

    private static func streamChannels(of id: AudioObjectID, scope: AudioObjectPropertyScope) throws -> Int {
        var address = property(kAudioDevicePropertyStreamConfiguration)
        address.mScope = scope
        guard AudioObjectHasProperty(id, &address) else { return 0 }
        var size: UInt32 = 0
        try checkAudioStatus(
            AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size),
            operation: "检查音频通道数量"
        )
        guard size > 0 else { return 0 }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, storage),
            operation: "读取音频通道配置"
        )
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func unsupported() -> CocoaError {
        CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedDescriptionKey: "当前设备不符合单声道或立体声输出替换条件。已保留系统原声。"
        ])
    }
}
