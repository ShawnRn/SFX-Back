import AVFoundation
import Foundation

struct InterfaceSoundRules: Sendable {
    private struct Files {
        let name: String
        let current: String
        let classic: String
    }

    struct StereoFrame: Sendable {
        var left: Float = 0
        var right: Float = 0

        var mono: Float { (left + right) * 0.5 }
        var peak: Float { max(abs(left), abs(right)) }
    }

    struct Rule: Sendable {
        let name: String
        let original: [StereoFrame]
        let replacement: [StereoFrame]
        let fingerprint: [Float]
        let fingerprintStart: Int
        let isFinderOperationCue: Bool
    }

    static let systemFolder = URL(
        filePath: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds",
        directoryHint: .isDirectory
    )

    private static let files: [Files] = [
        Files(name: "拖到废纸篓", current: "dock/drag to trash.aif", classic: "dock/drag to trash.aif"),
        Files(name: "清空废纸篓", current: "finder/empty trash.aif", classic: "finder/empty trash.aif"),
        Files(name: "截屏", current: "system/Screen Capture.aif", classic: "system/Shutter.aif"),
        Files(name: "卷挂载", current: "system/Volume Mount.aif", classic: "system/Volume Mount.aif"),
        Files(name: "Siri 开始", current: "siri/jbl_begin.caf", classic: "siri/jbl_begin.caf"),
        Files(name: "Siri 开始（短音）", current: "siri/jbl_begin_short.caf", classic: "siri/jbl_begin.caf"),
        Files(name: "Siri 取消", current: "siri/jbl_cancel.caf", classic: "siri/jbl_cancel.caf"),
        Files(name: "Siri 确认", current: "siri/jbl_confirm.caf", classic: "siri/jbl_confirm.caf")
    ]

    let rules: [Rule]
    let radius: Int
    let lookAhead: Int

    init(pack: URL, sampleRate: Double) throws {
        radius = Int(sampleRate * 0.027)
        lookAhead = Int(sampleRate * 0.060)
        let fingerprintLength = Int(sampleRate * 0.022)
        let latestProbe = Int(sampleRate * 0.025)
        let classicFolder = pack.appending(path: "SystemSounds", directoryHint: .isDirectory)

        rules = try Self.files.compactMap { entry in
            let classicURL = classicFolder.appending(path: entry.classic, directoryHint: .notDirectory)
            let currentURL = Self.systemFolder.appending(path: entry.current, directoryHint: .notDirectory)
            guard FileManager.default.fileExists(atPath: classicURL.path(percentEncoded: false)),
                  FileManager.default.fileExists(atPath: currentURL.path(percentEncoded: false)) else { return nil }
            let decoded = try Self.frames(at: currentURL, sampleRate: sampleRate)
            // Some system files have a long, near-silent lead-in. Keep that
            // prefix on the original path, and align the replacement to sound.
            let lead = decoded.firstIndex { $0.peak >= 0.00002 } ?? decoded.count
            let original = lead >= latestProbe ? Array(decoded.dropFirst(lead)) : decoded
            let replacement = try Self.frames(at: classicURL, sampleRate: sampleRate)
            guard original.count > latestProbe + fingerprintLength, !replacement.isEmpty else { return nil }
            let onset = (0 ..< latestProbe + fingerprintLength).map { index in
                let previous = index == 0 ? 0 : original[index - 1].mono
                return Self.filtered(previous, original[index].mono, original[index + 1].mono)
            }
            var start = 0
            var energy = onset.prefix(fingerprintLength).reduce(Float(0)) { $0 + $1 * $1 }
            var strongest = energy
            // Prefer a clearly audible window, including effects with a long fade-in.
            for index in 1 ... latestProbe {
                let entering = onset[index + fingerprintLength - 1]
                let leaving = onset[index - 1]
                energy += entering * entering - leaving * leaving
                if energy > strongest {
                    strongest = energy
                    start = index
                }
            }
            let norm = sqrt(strongest)
            guard norm > 0.001 else { return nil }
            let probe = onset[start ..< start + fingerprintLength]
            return Rule(
                name: entry.name, original: original, replacement: replacement,
                fingerprint: probe.map { $0 / norm }, fingerprintStart: start,
                isFinderOperationCue: entry.current == "system/Volume Mount.aif"
            )
        }
        guard !rules.isEmpty else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "音效包中没有对应的 Catalina 界面音效。"
            ])
        }
    }

    static func filtered(_ previous: Float, _ current: Float, _ next: Float) -> Float {
        (previous + 2 * current + next) * 0.25
    }

    static func frames(at url: URL, sampleRate: Double) throws -> [StereoFrame] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.length > 0, file.length <= Int64(file.processingFormat.sampleRate * 10),
              (1...2).contains(file.processingFormat.channelCount),
              let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try file.read(into: source)

        let buffer: AVAudioPCMBuffer
        if file.processingFormat.sampleRate == sampleRate {
            buffer = source
        } else {
            guard let format = AVAudioFormat(
                standardFormatWithSampleRate: sampleRate, channels: file.processingFormat.channelCount
            ), let converter = AVAudioConverter(from: source.format, to: format),
                let converted = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(ceil(Double(source.frameLength) * sampleRate / source.format.sampleRate) + 32)
                ) else { throw CocoaError(.fileReadCorruptFile) }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, status in
                status.pointee = supplied ? .endOfStream : .haveData
                if supplied { return nil }
                supplied = true
                return source
            }
            guard status != .error else { throw error ?? CocoaError(.fileReadCorruptFile) as NSError }
            buffer = converted
        }
        guard let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        let right = buffer.format.channelCount == 2 ? channels[1] : channels[0]
        return (0 ..< Int(buffer.frameLength)).map { StereoFrame(left: channels[0][$0], right: right[$0]) }
    }
}
