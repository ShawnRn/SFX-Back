import AppKit
import SwiftUI

@main
struct SFXBackApp: App {
    @State private var alertReplacement = AlertReplacement()
    @State private var diagnostics = DiagnosticsModel()
    @State private var fileMoves = FileMoveSounds()
    @AppStorage("soundPackPath") private var soundPackPath = ""
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SFX Back", id: "diagnostics") {
            SoundWorkspace(
                diagnostics: diagnostics, fileMoves: fileMoves, alertReplacement: alertReplacement,
                packPath: $soundPackPath
            )
            .frame(minWidth: 500, minHeight: 365)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                alertReplacement.refresh()
            }
            .onDisappear {
                if !diagnostics.isReplacing {
                    diagnostics.stop()
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 640, height: 465)

        MenuBarExtra("SFX Back", systemImage: diagnostics.isMonitoring ? "waveform.circle.fill" : "waveform") {
            Button("打开 SFX Back") {
                openWindow(id: "diagnostics")
                NSApp.activate()
            }
            if diagnostics.isMonitoring {
                Button(diagnostics.isReplacing ? "停用自动替换" : "停止音频诊断") {
                    diagnostics.stop()
                }
            } else if !soundPackPath.isEmpty {
                Button("启用自动替换") {
                    diagnostics.startReplacement(pack: URL(filePath: soundPackPath, directoryHint: .isDirectory))
                }
                .disabled(diagnostics.isBusy)
            }
            if fileMoves.isEnabled {
                Button("停止文件移动补播") { fileMoves.stop() }
            }
            if alertReplacement.activeName != nil {
                Button("恢复原提示音") { alertReplacement.disable() }
            }
            Divider()
            Button("退出 SFX Back") {
                fileMoves.stop()
                diagnostics.stop()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}
