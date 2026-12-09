import Foundation
import Observation

/// An empty saved path means “use the app's default”, never an absolute bundle path.
@MainActor
@Observable
final class SoundPackSelection {
    private static let preferenceKey = "soundPackPath"
    private let preferences: UserDefaults
    private let builtInPack: SoundPack?
    private(set) var pack: SoundPack?
    private(set) var errorMessage: String?

    var isUsingBuiltIn: Bool { pack?.folder != nil && pack?.folder == builtInPack?.folder }
    var canRestoreBuiltIn: Bool { builtInPack != nil && !isUsingBuiltIn }
    var customPath: String { isUsingBuiltIn ? "" : (pack?.folder.path ?? "") }

    init(preferences: UserDefaults = .standard, bundle: Bundle = .main) {
        self.preferences = preferences
        builtInPack = bundle.url(forResource: "RetroSoundPack", withExtension: nil)
            .flatMap { try? SoundPack(folder: $0) }
        pack = builtInPack
        if let path = preferences.string(forKey: Self.preferenceKey), !path.isEmpty {
            do {
                pack = try Self.open(URL(filePath: path, directoryHint: .isDirectory))
            } catch {
                errorMessage = builtInPack == nil
                    ? "无法打开上次使用的音效包，请重新选择。"
                    : "无法打开上次使用的音效包，已使用内置复古音效包。"
            }
        } else if builtInPack == nil {
            errorMessage = "未找到内置音效包，请选择一个音效包。"
        }
    }

    func importPack(_ folder: URL) {
        do {
            let imported = try Self.open(folder)
            pack = imported
            if !isUsingBuiltIn {
                preferences.set(imported.folder.path, forKey: Self.preferenceKey)
            } else {
                preferences.removeObject(forKey: Self.preferenceKey)
            }
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "无法打开音效包。\(error.localizedDescription)")
        }
    }

    func restoreBuiltIn() {
        guard let builtInPack else { return }
        pack = builtInPack
        preferences.removeObject(forKey: Self.preferenceKey)
        errorMessage = nil
    }

    private static func open(_ folder: URL) throws -> SoundPack {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        return try SoundPack(folder: folder)
    }
}

struct SoundPack {
    struct Sound: Identifiable {
        let url: URL
        let relativePath: String

        var id: URL { url }
        var displayName: String {
            if relativePath.hasPrefix("Alerts/") {
                return "\(url.deletingPathExtension().lastPathComponent) · 系统提示音"
            }
            return relativePath
        }
    }

    private static let audioExtensions: Set<String> = ["aif", "aiff", "caf", "flac", "m4a", "m4r", "mp3", "wav"]

    let folder: URL
    let sounds: [Sound]

    init(folder: URL) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let root = folder.standardizedFileURL
        let rootDepth = root.pathComponents.count
        guard let entries = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        var sounds: [Sound] = []
        for case let url as URL in entries {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else {
                entries.skipDescendants()
                continue
            }
            guard values.isRegularFile == true, Self.audioExtensions.contains(url.pathExtension.lowercased()) else {
                continue
            }
            let path = url.standardizedFileURL.pathComponents.dropFirst(rootDepth).joined(separator: "/")
            sounds.append(Sound(url: url, relativePath: path))
        }

        guard !sounds.isEmpty else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "这个文件夹里没有可试听的音效。"
            ])
        }

        self.folder = root
        self.sounds = sounds.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    static func canInstallAsAlert(_ url: URL) -> Bool {
        ["aif", "aiff"].contains(url.pathExtension.lowercased())
    }

    static func installAlert(from source: URL, in directory: URL) throws -> URL {
        let name = source.deletingPathExtension().lastPathComponent
        let destination = directory.appending(path: "SFX Back - \(name).aiff", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // copyItem fails if the destination already exists, including on repeated imports.
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}
