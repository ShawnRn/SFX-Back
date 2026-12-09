import AVFoundation
import Foundation

@main
struct BundledSoundPackRegression {
    @MainActor
    static func main() throws {
        guard CommandLine.arguments.count == 3,
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            fatalError("Pass the built SFX Back.app and a local external sound pack.")
        }
        let suite = "com.shawnrain.sfxback.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let select = { SoundPackSelection(preferences: defaults, bundle: bundle) }
        let selection = select()
        guard let builtIn = selection.pack else { preconditionFailure("Missing pack in signed app") }
        precondition(selection.isUsingBuiltIn && selection.errorMessage == nil && selection.customPath.isEmpty)
        precondition(defaults.string(forKey: "soundPackPath") == nil)
        precondition(builtIn.sounds.count == 8)
        let alert = builtIn.sounds.first { $0.relativePath.hasPrefix("Alerts/") }!
        precondition(SoundPack.canInstallAsAlert(alert.url))
        _ = try AVAudioPlayer(contentsOf: alert.url)
        for rate in [44_100.0, 48_000.0] {
            let rules = try InterfaceSoundRules(pack: builtIn.folder, sampleRate: rate)
            precondition(rules.rules.count == 8)
            precondition(rules.rules.allSatisfy { rule in rule.replacement.contains { $0.peak > 0.01 } })
        }
        let external = URL(filePath: CommandLine.arguments[2], directoryHint: .isDirectory).standardizedFileURL
        selection.importPack(external)
        precondition(selection.pack?.folder == external && selection.canRestoreBuiltIn && selection.errorMessage == nil)
        precondition(select().pack?.folder == external)
        selection.restoreBuiltIn()
        precondition(selection.isUsingBuiltIn && select().isUsingBuiltIn)
        let absent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        selection.importPack(absent)
        precondition(selection.isUsingBuiltIn && selection.errorMessage != nil)
        defaults.set(absent.path, forKey: "soundPackPath")
        let fallback = select()
        precondition(fallback.isUsingBuiltIn && fallback.errorMessage != nil)
        print("Built app uses 8 original files by default; both sample rates, alert decoding, import, restore, and fallback passed.")
    }
}
