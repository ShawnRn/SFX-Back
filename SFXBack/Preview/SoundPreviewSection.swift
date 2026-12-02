import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct SoundPreviewSection: View {
    let alertReplacement: AlertReplacement

    private enum ImportMode {
        case audio, folder

        var type: UTType { self == .audio ? .audio : .folder }
    }

    @AppStorage("soundPackPath") private var savedPackPath = ""
    @State private var showingImporter = false
    @State private var importMode = ImportMode.audio
    @State private var pack: SoundPack?
    @State private var selectedPackSound: URL?
    @State private var singleSound: URL?
    @State private var player: AVAudioPlayer?
    @State private var message: String?

    private var selection: URL? {
        selectedPackSound ?? singleSound
    }

    var body: some View {
        Section("本地音效") {
            HStack {
                Button("选择音效包…") {
                    importMode = .folder
                    showingImporter = true
                }
                Button("选择单个音效…") {
                    importMode = .audio
                    showingImporter = true
                }
            }
            if let pack {
                LabeledContent("音效包", value: pack.folder.lastPathComponent)
                Picker("音效", selection: $selectedPackSound) {
                    Text("选择音效").tag(nil as URL?)
                    ForEach(pack.sounds) { sound in
                        Text(sound.relativePath).tag(Optional(sound.url))
                    }
                }
            }
            if let singleSound {
                LabeledContent("文件", value: singleSound.lastPathComponent)
            }

            HStack {
                Button("播放") {
                    play()
                }
                .disabled(selection == nil)
                Button("停止") {
                    player?.stop()
                }
                .disabled(selection == nil)
                if let selection, SoundPack.canInstallAsAlert(selection) {
                    Button("设为系统提示音") {
                        enableAlert(selection)
                    }
                }
            }
            if let activeName = alertReplacement.activeName {
                LabeledContent("已启用系统提示音", value: activeName)
                HStack {
                    Button("测试系统提示音") { NSSound.beep() }
                    Button("恢复原提示音") { alertReplacement.disable() }
                }
            }
            if let error = alertReplacement.errorMessage {
                Text(error).foregroundStyle(.secondary)
            }
            if let message {
                Text(message)
                    .foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [importMode.type]) { result in
            do {
                let url = try result.get()
                switch importMode {
                case .folder:
                    try loadPack(url)
                    savedPackPath = url.path(percentEncoded: false)
                case .audio:
                    selectedPackSound = nil
                    singleSound = url
                }
                message = nil
            } catch {
                message = "打开失败。\(error.localizedDescription)"
            }
        }
        .task {
            guard pack == nil, !savedPackPath.isEmpty else { return }
            do {
                try loadPack(URL(filePath: savedPackPath, directoryHint: .isDirectory))
            } catch {
                message = "无法重新打开上次的音效包，请选择文件夹。"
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

    private func loadPack(_ folder: URL) throws {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        let openedPack = try SoundPack(folder: folder)
        pack = openedPack
        selectedPackSound = openedPack.sounds.first?.url
        singleSound = nil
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
