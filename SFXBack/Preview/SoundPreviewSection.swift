import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct SoundPreviewSection: View {
    @State private var showingImporter = false
    @State private var player: AVAudioPlayer?
    @State private var fileName: String?
    @State private var errorMessage: String?

    var body: some View {
        Section("本地音效试听") {
            LabeledContent("文件", value: fileName ?? "尚未选择")
            HStack {
                Button("选择音频…") {
                    showingImporter = true
                }
                Button("播放") {
                    player?.currentTime = 0
                    if player?.play() == false {
                        errorMessage = "无法播放所选音频。"
                    } else {
                        errorMessage = nil
                    }
                }
                .disabled(player == nil)
                Button("停止") {
                    player?.stop()
                }
                .disabled(player == nil)
            }
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.audio]) { result in
            do {
                let url = try result.get()
                let accessing = url.startAccessingSecurityScopedResource()
                defer {
                    if accessing {
                        url.stopAccessingSecurityScopedResource()
                    }
                }

                let nextPlayer = try AVAudioPlayer(data: Data(contentsOf: url, options: .mappedIfSafe))
                guard nextPlayer.prepareToPlay() else {
                    errorMessage = "无法解码所选音频。"
                    return
                }
                player?.stop()
                player = nextPlayer
                fileName = url.lastPathComponent
                errorMessage = nil
            } catch {
                errorMessage = "打开音频失败。\(error.localizedDescription)"
            }
        }
        .onDisappear {
            player?.stop()
        }
    }
}
