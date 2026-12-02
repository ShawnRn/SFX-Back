import Foundation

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
