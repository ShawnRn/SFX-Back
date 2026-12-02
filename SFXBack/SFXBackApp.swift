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
            Form {
                InterfaceReplacementSection(model: diagnostics, packPath: soundPackPath)
                FileMoveSection(model: fileMoves, diagnostics: diagnostics, packPath: soundPackPath)
                SoundPreviewSection(alertReplacement: alertReplacement)
                DiagnosticsSection(model: diagnostics)
            }
            .formStyle(.grouped)
            .frame(minWidth: 520, minHeight: 390)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                alertReplacement.refresh()
            }
            .onDisappear {
                if !diagnostics.isReplacing {
                    diagnostics.stop()
                }
            }
        }
        .defaultSize(width: 560, height: 520)

        MenuBarExtra("SFX Back", systemImage: diagnostics.isMonitoring ? "waveform.circle.fill" : "waveform") {
            Button("打开音效工具") {
                openWindow(id: "diagnostics")
                NSApp.activate()
            }
            if alertReplacement.activeName != nil {
                Button("恢复原提示音") {
                    alertReplacement.disable()
                }
            }
            if diagnostics.isMonitoring {
                Button(diagnostics.isReplacing ? "停用界面音效替换" : "停止监听") {
                    diagnostics.stop()
                }
            } else if !soundPackPath.isEmpty {
                Button("启用经典界面音效") {
                    diagnostics.startReplacement(pack: URL(filePath: soundPackPath, directoryHint: .isDirectory))
                }
                .disabled(diagnostics.isBusy)
            }
            if fileMoves.isEnabled {
                Button("停止文件移动补播") { fileMoves.stop() }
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
