import CoreAudio
import Dispatch
import Foundation

final class ProcessTap {
    let meter = PeakMeter()
    private(set) var format = AudioStreamBasicDescription()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var started = false

    init(process: AudioProcess) throws {
        do {
            try start(process: process)
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
    }

    private func start(process: AudioProcess) throws {
        guard try AudioProcess.processID(for: process.id) == process.pid else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "进程已变化，请刷新列表后重试。"
            ])
        }

        let description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        description.name = "SFX Back Diagnostics"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try checkAudioStatus(AudioHardwareCreateProcessTap(description, &tapID), operation: "创建进程 tap")

        var address = property(kAudioTapPropertyFormat)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format),
            operation: "读取 tap 音频格式"
        )
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsPacked != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian,
              format.mBitsPerChannel == 32 else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "此原型支持读取本机字节序的 32 位浮点 PCM。"
            ])
        }

        let configuration: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SFX Back Diagnostics",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        try checkAudioStatus(
            AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &deviceID),
            operation: "创建私有聚合设备"
        )

        let meter = self.meter
        try checkAudioStatus(
            AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, nil) { _, input, _, _, _ in
                meter.measure(input)
            },
            operation: "注册音频回调"
        )
        guard let ioProc else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "Core Audio 未返回音频回调。"
            ])
        }
        try checkAudioStatus(AudioDeviceStart(deviceID, ioProc), operation: "启动监听")
        started = true
    }

    func stop() {
        if let ioProc {
            if started {
                AudioDeviceStop(deviceID, ioProc)
                started = false
            }
            AudioDeviceDestroyIOProcID(deviceID, ioProc)
            self.ioProc = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }
}


struct TapStatistics: Sendable {
    let meter: PeakMeter
    let sampleRate: Double
    let channelCount: UInt32
}

actor ProcessTapWorker {
    // Core Audio can wait for a system authorization or a process to emit audio.
    private let queue = DispatchSerialQueue(label: "com.shawnrain.sfxback.process-tap")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var tap: ProcessTap?

    func start(process: AudioProcess) throws -> TapStatistics {
        let tap = try ProcessTap(process: process)
        self.tap = tap
        return TapStatistics(
            meter: tap.meter,
            sampleRate: tap.format.mSampleRate,
            channelCount: tap.format.mChannelsPerFrame
        )
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}
