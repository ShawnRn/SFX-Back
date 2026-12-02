import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileMoveSection: View {
    private enum Selection {
        case folder, audio
    }

    let model: FileMoveSounds
    let diagnostics: DiagnosticsModel
    let packPath: String

    @AppStorage("fileMoveFolder") private var folderPath = ""
    @AppStorage("fileMoveAudio") private var audioPath = ""

    private var platinumSound: URL? {
        guard !packPath.isEmpty else { return nil }
        let url = URL(filePath: packPath, directoryHint: .isDirectory).deletingLastPathComponent()
            .appending(path: "Mac OS 9 Platinum - Finder/fdrp - Receive Drop.wav", directoryHint: .notDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var body: some View {
        Section {
            HStack {
                Button("选择监听文件夹…") {
                    choose(.folder)
                }
                Button("选择音效…") {
                    choose(.audio)
                }
                if let platinumSound, audioPath != platinumSound.path {
                    Button("选用 Mac OS 9 拖放音") {
                        audioPath = platinumSound.path
                    }
                }
            }
            .disabled(model.isEnabled)

            if !folderPath.isEmpty {
                LabeledContent("监听范围", value: URL(filePath: folderPath).lastPathComponent)
            }
            if !audioPath.isEmpty {
                LabeledContent("移动音效", value: URL(filePath: audioPath).lastPathComponent)
            }

            HStack {
                if model.isEnabled {
                    Button("停止补播") { model.stop() }
                    Text("已播放 \(model.playbackCount) 次").monospacedDigit()
                } else {
                    Button("开始补播") {
                        model.start(
                            folder: URL(filePath: folderPath, directoryHint: .isDirectory),
                            audio: URL(filePath: audioPath, directoryHint: .notDirectory)
                        ) {
                            diagnostics.statistics?.replacement?.lastFinderOperationAt.load(ordering: .relaxed)
                        }
                    }
                    .disabled(folderPath.isEmpty || audioPath.isEmpty)
                }
            }

            if let error = model.errorMessage {
                Text(error).foregroundStyle(.secondary)
            }
        } header: {
            Text("文件移动补播")
        } footer: {
            Text("在所选文件夹的子文件夹之间移动文件时播放。若自动替换已经播放音效，补播会跳过。")
        }
    }

    private func choose(_ selection: Selection) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = selection == .folder
        panel.canChooseFiles = selection == .audio
        panel.allowsMultipleSelection = false
        if selection == .audio {
            panel.allowedContentTypes = [.audio]
        }

        let path = selection == .folder ? folderPath : audioPath
        if !path.isEmpty {
            panel.directoryURL = URL(filePath: path).deletingLastPathComponent()
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                if response == .OK { accept(panel.url, for: selection) }
            }
        } else if panel.runModal() == .OK {
            accept(panel.url, for: selection)
        }
    }

    private func accept(_ url: URL?, for selection: Selection) {
        guard let url else { return }
        switch selection {
        case .folder: folderPath = url.path
        case .audio: audioPath = url.path
        }
    }
}
