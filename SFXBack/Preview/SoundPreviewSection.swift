import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct SoundPreviewSection: View {
    let pack: SoundPack?
    let packName: String?
    let alertReplacement: AlertReplacement
    let packError: String?
    let choosePack: () -> Void
    let canRestoreBuiltIn: Bool
    let restoreBuiltIn: () -> Void
    @Binding var selectedPackSound: URL?
    @Binding var singleSound: URL?

    @State private var showingImporter = false
    @State private var player: AVAudioPlayer?
    @State private var message: String?

    private var selection: URL? {
        singleSound ?? selectedPackSound
    }

    var body: some View {
        Group {
            Section("试听") {
                LabeledContent("音效包") {
                    if let packName {
                        Text(packName).foregroundStyle(.secondary)
                    }
                    if canRestoreBuiltIn {
                        Button("使用内置包", action: restoreBuiltIn)
                    }
                    Button("导入…", action: choosePack)
                        .accessibilityLabel("导入音效包")
                }
                if let packError {
                    Label(packError, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                if let pack {
                    Picker("包内音效", selection: $selectedPackSound) {
                        Text("选择音效").tag(nil as URL?)
                        ForEach(pack.sounds) { sound in
                            Text(sound.displayName).tag(Optional(sound.url))
                        }
                    }
                }
                if let singleSound {
                    LabeledContent("当前文件", value: singleSound.lastPathComponent)
                }
                HStack {
                    Button("打开音频文件…") { showingImporter = true }
                    Spacer()
                    Button("停止") { player?.stop() }
                        .disabled(selection == nil)
                    Button("试听", systemImage: "play.fill") { play() }
                        .disabled(selection == nil)
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            }

            Section {
                LabeledContent("当前提示音", value: alertReplacement.activeName ?? "由 macOS 设置")
                HStack {
                    if alertReplacement.activeName != nil {
                        Button("试听当前提示音") { NSSound.beep() }
                        Button("恢复原提示音") { alertReplacement.disable() }
                    }
                    Spacer()
                    Button("设为系统提示音") {
                        if let selection { enableAlert(selection) }
                    }
                    .disabled(selection.map { !SoundPack.canInstallAsAlert($0) } ?? true)
                }
                if let error = alertReplacement.errorMessage {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
            } header: {
                Text("系统提示音")
            } footer: {
                Text("可将上方选中的 AIFF 音效用作 macOS 的默认提示音。")
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.audio]) { result in
            do {
                singleSound = try result.get()
                selectedPackSound = nil
                message = nil
            } catch {
                message = "打开失败。\(error.localizedDescription)"
            }
        }
        .onChange(of: selectedPackSound) {
            if selectedPackSound != nil {
                singleSound = nil
            }
            player?.stop()
            player = nil
            message = nil
        }
        .onChange(of: singleSound) {
            player?.stop()
            player = nil
        }
        .onDisappear {
            player?.stop()
        }
    }

    private func play() {
        guard let selection else { return }
        player?.stop()
        do {
            let nextPlayer = try withSelectedFileAccess(selection) {
                try AVAudioPlayer(data: Data(contentsOf: selection, options: .mappedIfSafe))
            }
            guard nextPlayer.play() else {
                message = "无法播放所选音效。"
                return
            }
            player = nextPlayer
            message = nil
        } catch {
            message = "无法打开所选音效。\(error.localizedDescription)"
        }
    }

    private func enableAlert(_ selection: URL) {
        do {
            try withSelectedFileAccess(selection) {
                _ = try AVAudioPlayer(contentsOf: selection)
                try alertReplacement.enable(source: selection)
            }
            message = nil
        } catch {
            message = "启用失败。\(error.localizedDescription)"
        }
    }

    private func withSelectedFileAccess<T>(_ selection: URL, operation: () throws -> T) rethrows -> T {
        let accessURL = selectedPackSound == nil ? selection : (pack?.folder ?? selection)
        let accessing = accessURL.startAccessingSecurityScopedResource()
        defer { if accessing { accessURL.stopAccessingSecurityScopedResource() } }
        return try operation()
    }
}
