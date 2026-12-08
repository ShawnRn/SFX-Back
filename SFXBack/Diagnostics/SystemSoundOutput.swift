import CoreAudio
import Foundation

struct SystemSoundOutput: Sendable {
    let id: AudioObjectID
    let uid: String
    let channelMap: StereoOutputMap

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
        guard try Self.streamChannels(of: id, scope: kAudioObjectPropertyScopeInput) == 0 else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "当前输出设备带有录音流，无法加入系统音效替换。已保留系统原声。"
            ])
        }
        channelMap = try Self.stereoMap(of: id)
        if channelMap.channelCount > 2 {
            let layout = try Self.orderedOutputBuffers(of: id, checkingRate: nil)
            guard layout.reduce(0, +) == channelMap.channelCount else { throw Self.unsupported() }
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

    static func stereoMap(of id: AudioObjectID) throws -> StereoOutputMap {
        let channels = try streamChannels(of: id, scope: kAudioObjectPropertyScopeOutput)
        if channels == 1 {
            return StereoOutputMap(channelCount: 1)!
        }

        var address = property(kAudioDevicePropertyPreferredChannelsForStereo)
        address.mScope = kAudioObjectPropertyScopeOutput
        var pair: (UInt32, UInt32) = (0, 0)
        var size = UInt32(MemoryLayout.size(ofValue: pair))
        if AudioObjectHasProperty(id, &address),
           AudioObjectGetPropertyData(id, &address, 0, nil, &size, &pair) == noErr,
           size == MemoryLayout.size(ofValue: pair),
           let map = StereoOutputMap(channelCount: channels, preferred: pair) {
            return map
        }
        guard let map = StereoOutputMap(channelCount: channels) else { throw unsupported() }
        return map
    }

    static func validateAggregate(_ id: AudioObjectID, rate: Double, map: StereoOutputMap) throws -> [Int]? {
        guard try streamChannels(of: id, scope: kAudioObjectPropertyScopeInput) == 2,
              try streamChannels(of: id, scope: kAudioObjectPropertyScopeOutput) == map.channelCount else {
            throw unsupported()
        }

        if map.channelCount > 2 {
            let layout = try orderedOutputBuffers(of: id, checkingRate: rate)
            guard layout.reduce(0, +) == map.channelCount else { throw unsupported() }
            return layout
        }

        var address = property(kAudioDevicePropertyStreamFormat)
        address.mScope = kAudioObjectPropertyScopeOutput
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format),
            operation: "读取界面音效输出格式"
        )
        guard isFloatPCM(format), format.mChannelsPerFrame == UInt32(map.channelCount),
              abs(format.mSampleRate - rate) < 0.5 else {
            throw unsupported()
        }
        return nil
    }

    private static func orderedOutputBuffers(of id: AudioObjectID, checkingRate rate: Double?) throws -> [Int] {
        var address = property(kAudioDevicePropertyStreams)
        address.mScope = kAudioObjectPropertyScopeOutput
        var size: UInt32 = 0
        try checkAudioStatus(
            AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size),
            operation: "读取输出流数量"
        )
        let stride = MemoryLayout<AudioObjectID>.stride
        guard size >= stride, Int(size).isMultiple(of: stride) else { throw unsupported() }
        var streams = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / stride)
        try checkAudioStatus(streams.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
        }, operation: "读取输出流列表")

        var next = 1
        var expected: [Int] = []
        for stream in streams {
            // AudioBufferList order must agree with the device's channel numbers.
            var channelAddress = property(kAudioStreamPropertyStartingChannel)
            var firstChannel: UInt32 = 0
            var channelSize = UInt32(MemoryLayout<UInt32>.size)
            try checkAudioStatus(
                AudioObjectGetPropertyData(stream, &channelAddress, 0, nil, &channelSize, &firstChannel),
                operation: "读取输出流起始声道"
            )
            var formatAddress = property(kAudioStreamPropertyVirtualFormat)
            var format = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try checkAudioStatus(
                AudioObjectGetPropertyData(stream, &formatAddress, 0, nil, &formatSize, &format),
                operation: "读取输出流格式"
            )
            let channels = Int(format.mChannelsPerFrame)
            guard channels > 0, Int(firstChannel) == next else { throw unsupported() }
            let split = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let packing = split ? 1 : channels
            if let rate {
                guard isFloatPCM(format), abs(format.mSampleRate - rate) < 0.5,
                      format.mBytesPerFrame == packing * MemoryLayout<Float>.stride else {
                    throw unsupported()
                }
            }
            if split {
                expected.append(contentsOf: repeatElement(1, count: channels))
            } else {
                expected.append(channels)
            }
            next += channels
        }

        guard try streamBuffers(of: id, scope: kAudioObjectPropertyScopeOutput) == expected else {
            throw unsupported()
        }
        return expected
    }

    static func isFloatPCM(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsPacked != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian
            && format.mBitsPerChannel == 32
    }

    private static func streamChannels(of id: AudioObjectID, scope: AudioObjectPropertyScope) throws -> Int {
        try streamBuffers(of: id, scope: scope).reduce(0, +)
    }

    private static func streamBuffers(of id: AudioObjectID, scope: AudioObjectPropertyScope) throws -> [Int] {
        var address = property(kAudioDevicePropertyStreamConfiguration)
        address.mScope = scope
        guard AudioObjectHasProperty(id, &address) else { return [] }
        var size: UInt32 = 0
        try checkAudioStatus(
            AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size),
            operation: "检查音频通道数量"
        )
        guard size > 0 else { return [] }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try checkAudioStatus(
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, storage),
            operation: "读取音频通道配置"
        )
        let buffers = UnsafeMutableAudioBufferListPointer(storage.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.map { Int($0.mNumberChannels) }
    }

    private static func unsupported() -> CocoaError {
        CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedDescriptionKey: "无法确认当前设备的系统音效输出声道。已保留系统原声。"
        ])
    }
}
