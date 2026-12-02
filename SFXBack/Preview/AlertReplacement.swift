import CoreFoundation
import Foundation
import Observation

@MainActor
@Observable
final class AlertReplacement {
    private struct Selection: Codable {
        let previous: String?
        let applied: String
        let pending: String?

        func owns(_ value: String?) -> Bool {
            guard let value else { return false }
            return value == applied || value == pending
        }
    }

    private let key = "com.apple.sound.beep.sound" as CFString
    private let soundsDirectory: URL
    private let journalURL: URL
    private(set) var activeName: String?
    private(set) var errorMessage: String?

    init(
        soundsDirectory: URL = URL.libraryDirectory.appending(path: "Sounds", directoryHint: .isDirectory),
        journalURL: URL = URL.applicationSupportDirectory
            .appending(path: "SFX Back/AlertSelection.json", directoryHint: .notDirectory)
    ) {
        self.soundsDirectory = soundsDirectory
        self.journalURL = journalURL
        refresh()
    }

    func refresh() {
        do {
            let record = try readJournal()
            let current = try readPreference()
            activeName = record?.owns(current) == true ? alertName(current) : nil
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func enable(source: URL) throws {
        let previousPreference = try readPreference()
        let previousJournal = try readJournal()
        let installed = try installedAlert(from: source)
        let target = installed.path(percentEncoded: false)
        guard previousPreference != target else {
            if previousJournal?.owns(target) == true {
                refresh()
                return
            }
            throw CocoaError(.fileWriteFileExists, userInfo: [
                NSLocalizedDescriptionKey: "系统已在使用此音效。"
            ])
        }

        // Persist the rollback before writing the system-wide preference.
        let next: Selection
        if let previousJournal, let previousPreference, previousJournal.owns(previousPreference) {
            next = Selection(previous: previousJournal.previous, applied: previousPreference, pending: target)
        } else {
            next = Selection(previous: previousPreference, applied: target, pending: nil)
        }
        try writeJournal(next)
        do {
            try setPreference(target, expecting: previousPreference)
            activeName = alertName(target)
            errorMessage = nil
        } catch {
            refresh()
            throw error
        }
    }

    func disable() {
        do {
            guard let record = try readJournal() else { return }
            let current = try readPreference()
            if record.owns(current) {
                try setPreference(record.previous, expecting: current)
            }
            try FileManager.default.removeItem(at: journalURL)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func installedAlert(from source: URL) throws -> URL {
        let fileManager = FileManager.default
        let expected = try Data(contentsOf: source, options: .mappedIfSafe)
        let name = source.deletingPathExtension().lastPathComponent
        let destination = soundsDirectory.appending(path: "SFX Back - \(name).aiff", directoryHint: .notDirectory)
        do {
            return try SoundPack.installAlert(from: source, in: soundsDirectory)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            let values = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let existing = fileManager.contents(atPath: destination.path(percentEncoded: false)),
                  existing == expected else {
                throw error
            }
            return destination
        }
    }

    private func readJournal() throws -> Selection? {
        do {
            return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: journalURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func writeJournal(_ record: Selection) throws {
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: journalURL, options: .atomic)
    }

    private func readPreference() throws -> String? {
        guard synchronize() else { throw readWriteError() }
        guard let value = CFPreferencesCopyValue(
            key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) else { return nil }
        guard let path = value as? String else { throw readWriteError() }
        return path
    }

    private func setPreference(_ value: String?, expecting current: String?) throws {
        guard try readPreference() == current else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "系统提示音刚刚发生变化，请重试。"
            ])
        }
        CFPreferencesSetValue(
            key, value.map { $0 as CFString }, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        )
        guard synchronize(), try readPreference() == value else { throw readWriteError() }
    }

    private func synchronize() -> Bool {
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private func alertName(_ path: String?) -> String? {
        path.map { URL(filePath: $0).deletingPathExtension().lastPathComponent }
    }

    private func readWriteError() -> CocoaError {
        CocoaError(.fileWriteUnknown, userInfo: [
            NSLocalizedDescriptionKey: "无法读取或更新 macOS 的默认提示音。"
        ])
    }
}
