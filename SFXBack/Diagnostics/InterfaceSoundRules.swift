import AVFoundation
import Foundation

struct InterfaceSoundRules: Sendable {
    private struct Files {
        let name: String
        let current: String
        let classic: String
    }

    private struct Manifest: Decodable {
        struct Entry: Decodable {
            let name: String
            let systemSample: String?
            let referenceSample: String?
            let replacement: String
        }

        let version: Int
        let replacements: [Entry]
    }

    private struct SourceFiles {
        let name: String
        let reference: URL
        let replacement: URL
        let isCustom: Bool
    }

    struct StereoFrame: Equatable, Sendable {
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
    let minimumConfirmationFrames: Int

    init(pack: URL, sampleRate: Double) throws {
        radius = Int(sampleRate * 0.027)
        lookAhead = Int(sampleRate * 0.060)
        minimumConfirmationFrames = lookAhead * 3 / 5
        let fingerprintLength = Int(sampleRate * 0.022)
        let latestProbe = Int(sampleRate * 0.025)
        let sources = try Self.sourceFiles(in: pack)
        let finderCue = Self.systemFolder.appending(path: "system/Volume Mount.aif", directoryHint: .notDirectory)
            .resolvingSymlinksInPath().standardizedFileURL
        var referenceFrames = 0
        var replacementFrames = 0
        var loaded: [Rule] = []

        for entry in sources {
            let isFinderOperationCue = entry.reference == finderCue
            let decoded = try Self.frames(at: entry.reference, sampleRate: sampleRate)
            // Some system files have a long, near-silent lead-in. Keep that
            // prefix on the original path, and align the replacement to sound.
            let lead = decoded.firstIndex { $0.peak >= 0.00002 } ?? decoded.count
            let original = lead >= latestProbe ? Array(decoded.dropFirst(lead)) : decoded
            let replacement = try Self.frames(at: entry.replacement, sampleRate: sampleRate)
            guard original.allSatisfy({ $0.left.isFinite && $0.right.isFinite }),
                  replacement.allSatisfy({ $0.left.isFinite && $0.right.isFinite }) else {
                throw Self.invalidManifest("「\(entry.name)」包含无效的音频采样。")
            }
            guard original.count > latestProbe + fingerprintLength, !replacement.isEmpty else {
                if entry.isCustom { throw Self.invalidManifest("「\(entry.name)」的音效太短或无法解码。") }
                continue
            }
            let onset = (0 ..< latestProbe + fingerprintLength).map { index in
                let previous = index == 0 ? 0 : original[index - 1].mono
                return Self.filtered(previous, original[index].mono, original[index + 1].mono)
            }
            var start = 0
            var energy = onset.prefix(fingerprintLength).reduce(Float(0)) { $0 + $1 * $1 }
            var strongest = energy
            // Prefer a clearly audible window, including effects with a long fade-in.
            // Finder can interrupt this cue with the next operation. Keep the
            // entire fingerprint within its shorter confirmation window.
            let lastStart = isFinderOperationCue ? minimumConfirmationFrames - fingerprintLength : latestProbe
            for index in 1 ... lastStart {
                let entering = onset[index + fingerprintLength - 1]
                let leaving = onset[index - 1]
                energy += entering * entering - leaving * leaving
                if energy > strongest {
                    strongest = energy
                    start = index
                }
            }
            let norm = sqrt(strongest)
            guard norm > 0.001 else {
                if entry.isCustom { throw Self.invalidManifest("「\(entry.name)」没有可辨认的参考波形。") }
                continue
            }
            if let duplicate = loaded.first(where: { $0.original == original }) {
                // Equivalent built-in variants can share one playback rule.
                if !entry.isCustom, duplicate.replacement == replacement { continue }
                throw Self.invalidManifest("「\(entry.name)」和「\(duplicate.name)」使用相同的参考波形。")
            }
            // The router keeps sixteen fractional phases for each reference.
            // Bound the decoded data before allocating the phase banks.
            referenceFrames += original.count
            replacementFrames += replacement.count
            guard referenceFrames <= 2_000_000, replacementFrames <= 2_000_000 else {
                throw Self.invalidManifest("已配置的界面音效太长，无法在当前采样率下安全预载。")
            }

            let probe = onset[start ..< start + fingerprintLength]
            loaded.append(Rule(
                name: entry.name, original: original, replacement: replacement,
                fingerprint: probe.map { $0 / norm }, fingerprintStart: start,
                isFinderOperationCue: isFinderOperationCue
            ))
        }
        rules = loaded
        guard !rules.isEmpty else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "音效包中没有可匹配的界面音效。"
            ])
        }
    }

    private static func sourceFiles(in pack: URL) throws -> [SourceFiles] {
        let classicFolder = pack.appending(path: "SystemSounds", directoryHint: .isDirectory)
        var defaults = files.compactMap { entry -> SourceFiles? in
            let reference = systemFolder.appending(path: entry.current)
                .resolvingSymlinksInPath().standardizedFileURL
            let replacement = classicFolder.appending(path: entry.classic)
                .resolvingSymlinksInPath().standardizedFileURL
            guard FileManager.default.fileExists(atPath: reference.path),
                  FileManager.default.fileExists(atPath: replacement.path) else { return nil }
            return SourceFiles(name: entry.name, reference: reference, replacement: replacement, isCustom: false)
        }

        let filename = "sfxback.json"
        let manifestURL = pack.appending(path: filename)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return defaults }
        let file = try FileHandle(forReadingFrom: localFile(filename, in: pack))
        defer { try? file.close() }
        let limit = 128 * 1024
        guard let data = try file.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw invalidManifest("sfxback.json 为空或超出 128 KiB。")
        }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            throw invalidManifest("无法读取 sfxback.json，请检查 JSON 结构。")
        }
        guard manifest.version == 1 else {
            throw invalidManifest("不支持 sfxback.json 版本 \(manifest.version)。")
        }

        var customSources = Set<URL>()
        for entry in manifest.replacements {
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw invalidManifest("替换规则缺少名称。") }
            let reference: URL
            switch (entry.systemSample, entry.referenceSample) {
            case let (system?, nil): reference = try localFile(system, in: systemFolder)
            case let (nil, sample?): reference = try localFile(sample, in: pack)
            default: throw invalidManifest("「\(name)」需要指定一个系统样本或本地参考样本。")
            }
            guard customSources.insert(reference).inserted else {
                throw invalidManifest("重复配置了「\(name)」的参考样本。")
            }
            let replacement = try localFile(entry.replacement, in: pack)
            let rule = SourceFiles(name: name, reference: reference, replacement: replacement, isCustom: true)
            if let index = defaults.firstIndex(where: { $0.reference == reference }) {
                defaults[index] = rule
            } else {
                defaults.append(rule)
            }
        }
        return defaults
    }

    private static func localFile(_ path: String, in folder: URL) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, !path.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw invalidManifest("无效的相对路径「\(path)」。")
        }
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let file = root.appending(path: path, directoryHint: .notDirectory)
            .resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.pathComponents
        guard file.pathComponents.count > prefix.count,
              file.pathComponents.starts(with: prefix),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw invalidManifest("找不到音效包内可用的文件「\(path)」。")
        }
        return file
    }

    private static func invalidManifest(_ description: String) -> CocoaError {
        CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: description])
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
