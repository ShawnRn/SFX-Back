import AudioToolbox
import CoreAudio
import Dispatch
import Foundation
import OSLog

struct SystemSoundOutputNotReady: LocalizedError {
    var errorDescription: String? { "系统音效输出尚未就绪，已保留原声。" }
}

/// Owned by the tap worker; contains immutable decoded reference/replacement
/// data only. Each new pipeline builds independent matching and timing state.
struct InterfaceSoundRulesCache {
    private var entry: (pack: URL, rate: Double, rules: InterfaceSoundRules)?

    mutating func rules(for pack: URL, sampleRate: Double) throws -> InterfaceSoundRules {
        if let entry, entry.pack == pack, entry.rate == sampleRate { return entry.rules }
        let rules = try InterfaceSoundRules(pack: pack, sampleRate: sampleRate)
        entry = (pack, sampleRate, rules)
        return rules
    }

    mutating func clear() { entry = nil }
}

final class ProcessTap {
    let meter = PeakMeter()
    private(set) var format = AudioStreamBasicDescription()

    private(set) var replacement: InterfaceSoundRouter.Status?
    private(set) var outputDevice: AudioObjectID?
    private(set) var outputMap: StereoOutputMap?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var started = false
    private var pendingReplacement: (description: CATapDescription, pipeline: InterfaceAudioPipeline)?

    init(process: AudioProcess, replacementPack: URL?, rulesCache: inout InterfaceSoundRulesCache) throws {
        do {
            try start(process: process, replacementPack: replacementPack, rulesCache: &rulesCache)
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
    }

    private func start(process: AudioProcess, replacementPack: URL?, rulesCache: inout InterfaceSoundRulesCache) throws {
        guard try AudioProcess.processID(for: process.id) == process.pid else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "进程已变化，请刷新列表后重试。"
            ])
        }

        let output = try replacementPack.map { _ in try SystemSoundOutput() }
        outputDevice = output?.id
        outputMap = output?.channelMap
        let description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        description.name = output == nil ? "SFX Back Diagnostics" : "SFX Back Interface Sounds"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try checkAudioStatus(AudioHardwareCreateProcessTap(description, &tapID), operation: "创建进程 tap")
        if output != nil {
            var descriptionAddress = property(kAudioTapPropertyDescription)
            var settable = DarwinBoolean(false)
            try checkAudioStatus(
                AudioObjectIsPropertySettable(tapID, &descriptionAddress, &settable),
                operation: "检查系统音效接管能力"
            )
            guard settable.boolValue else {
                throw CocoaError(.featureUnsupported, userInfo: [
                    NSLocalizedDescriptionKey: "系统无法在音效输出就绪后切换接管，已保留原声。"
                ])
            }
        }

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
            return InterfaceSoundRouter(rules: try rulesCache.rules(for: pack, sampleRate: format.mSampleRate))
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

        let pipeline: InterfaceAudioPipeline?
        if let output, let router {
            let buffers = try SystemSoundOutput.validateAggregate(deviceID, rate: format.mSampleRate, map: output.channelMap)
            let route = InterfaceAudioPipeline(
                router: router, sampleRate: format.mSampleRate,
                bufferFrames: try SystemSoundOutput.bufferFrameCount(of: deviceID),
                outputMap: output.channelMap, outputBufferLayout: buffers
            )
            pendingReplacement = (description, route)
            pipeline = route
        } else {
            pipeline = nil
        }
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

    func activateReplacement() async throws {
        try Task.checkCancellation()
        guard let (description, pipeline) = pendingReplacement else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !pipeline.isOutputReady && !pipeline.status.incompatibleBuffers.load(ordering: .relaxed) {
            guard clock.now < deadline else {
                throw SystemSoundOutputNotReady()
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        guard !pipeline.status.incompatibleBuffers.load(ordering: .relaxed) else {
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedDescriptionKey: "系统音效输出格式已变化，已保留原声。"
            ])
        }

        try Task.checkCancellation()
        var address = property(kAudioTapPropertyDescription)
        description.muteBehavior = .mutedWhenTapped
        var value = Unmanaged.passUnretained(description)
        pipeline.start()
        try checkAudioStatus(
            AudioObjectSetPropertyData(tapID, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: value)), &value),
            operation: "启用系统音效接管"
        )
        pipeline.activate()
        pendingReplacement = nil
    }

    func stop() {
        pendingReplacement = nil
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
    var outputMap: StereoOutputMap? = nil
}

protocol ProcessTapSession: Actor {
    func start(process: AudioProcess, replacementPack: URL?) async throws -> TapStatistics
    func stop()
    func discardCachedRules()
    func prepareSystemSounds()
}

extension ProcessTapSession {
    func discardCachedRules() {}
    func prepareSystemSounds() {}
}

actor ProcessTapWorker: ProcessTapSession {
    // Core Audio can wait for a system authorization or a process to emit audio.
    private let queue = DispatchSerialQueue(label: "com.shawnrain.sfxback.process-tap")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var tap: ProcessTap?
    private var rulesCache = InterfaceSoundRulesCache()

    func discardCachedRules() { rulesCache.clear() }

    /// Register a native short sound once on wake, without playing it. This
    /// requests ordinary System Sound resources, but service launch is not guaranteed.
    func prepareSystemSounds() {
        let url = InterfaceSoundRules.systemFolder.appending(path: "system/Screen Capture.aif")
        var sound: SystemSoundID = 0
        let status = AudioServicesCreateSystemSoundID(url as CFURL, &sound)
        if status == noErr { AudioServicesDisposeSystemSoundID(sound) }
        Logger(subsystem: "com.shawnrain.sfxback", category: "InterfaceSounds")
            .notice("Wake sound registration (no playback) returned \(status)")
    }

    func start(process: AudioProcess, replacementPack: URL?) async throws -> TapStatistics {
        try Task.checkCancellation()
        let tap = try ProcessTap(process: process, replacementPack: replacementPack, rulesCache: &rulesCache)
        do {
            try await tap.activateReplacement()
        } catch {
            tap.stop()
            throw error
        }
        self.tap = tap
        return TapStatistics(
            meter: tap.meter,
            sampleRate: tap.format.mSampleRate,
            channelCount: tap.format.mChannelsPerFrame,
            replacement: tap.replacement, outputDevice: tap.outputDevice, outputMap: tap.outputMap
        )
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}
