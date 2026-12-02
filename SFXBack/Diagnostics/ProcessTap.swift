import CoreAudio
import Dispatch
import Foundation

final class ProcessTap {
    let meter = PeakMeter()
    private(set) var format = AudioStreamBasicDescription()

    private(set) var replacement: InterfaceSoundRouter.Status?
    private(set) var outputDevice: AudioObjectID?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var started = false

    init(process: AudioProcess, replacementPack: URL?) throws {
        do {
            try start(process: process, replacementPack: replacementPack)
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
    }

    private func start(process: AudioProcess, replacementPack: URL?) throws {
        guard try AudioProcess.processID(for: process.id) == process.pid else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "进程已变化，请刷新列表后重试。"
            ])
        }

        let output = try replacementPack.map { _ in try SystemSoundOutput() }
        outputDevice = output?.id
        let description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        description.name = output == nil ? "SFX Back Diagnostics" : "SFX Back Interface Sounds"
        description.isPrivate = true
        description.muteBehavior = output == nil ? .unmuted : .mutedWhenTapped
        try checkAudioStatus(AudioHardwareCreateProcessTap(description, &tapID), operation: "创建进程 tap")

        var address = property(kAudioTapPropertyFormat)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try checkAudioStatus(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format),
            operation: "读取 tap 音频格式"
        )
        guard SystemSoundOutput.isFloatPCM(format) else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "此原型支持读取本机字节序的 32 位浮点 PCM。"
            ])
        }
        let router = try replacementPack.map { pack in
            guard format.mChannelsPerFrame == 2, (8_000 ... 192_000).contains(format.mSampleRate) else {
                throw CocoaError(.featureUnsupported)
            }
            return InterfaceSoundRouter(rules: try InterfaceSoundRules(pack: pack, sampleRate: format.mSampleRate))
        }
        replacement = router?.status

        var configuration: [String: Any] = [
            kAudioAggregateDeviceNameKey: description.name,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        if let output {
            configuration[kAudioAggregateDeviceMainSubDeviceKey] = output.uid
            configuration[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output.uid]]
        } else {
            configuration[kAudioAggregateDeviceTapAutoStartKey] = true
        }
        try checkAudioStatus(
            AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &deviceID),
            operation: "创建私有聚合设备"
        )

        if output != nil {
            try SystemSoundOutput.validateAggregate(deviceID, rate: format.mSampleRate)
        }
        let pipeline = try router.map {
            InterfaceAudioPipeline(
                router: $0, sampleRate: format.mSampleRate,
                bufferFrames: try SystemSoundOutput.bufferFrameCount(of: deviceID)
            )
        }
        pipeline?.start()
        let meter = self.meter
        try checkAudioStatus(
            AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, nil) { _, input, inputTime, output, _ in
                if let pipeline {
                    let stamp = inputTime.pointee
                    let sampleTime = stamp.mFlags.contains(.sampleTimeValid) ? stamp.mSampleTime : nil
                    pipeline.render(input: input, output: output, sampleTime: sampleTime)
                } else {
                    meter.measure(input)
                }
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
    let replacement: InterfaceSoundRouter.Status?
    let outputDevice: AudioObjectID?
}

actor ProcessTapWorker {
    // Core Audio can wait for a system authorization or a process to emit audio.
    private let queue = DispatchSerialQueue(label: "com.shawnrain.sfxback.process-tap")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var tap: ProcessTap?

    func start(process: AudioProcess, replacementPack: URL?) throws -> TapStatistics {
        let tap = try ProcessTap(process: process, replacementPack: replacementPack)
        self.tap = tap
        return TapStatistics(
            meter: tap.meter,
            sampleRate: tap.format.mSampleRate,
            channelCount: tap.format.mChannelsPerFrame,
            replacement: tap.replacement, outputDevice: tap.outputDevice
        )
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}
