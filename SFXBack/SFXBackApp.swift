import AppKit
import SwiftUI

@main
struct SFXBackApp: App {
    @State private var diagnostics = DiagnosticsModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("SFX Back", id: "diagnostics") {
            Form {
                SoundPreviewSection()
                DiagnosticsSection(model: diagnostics)
            }
            .formStyle(.grouped)
            .frame(minWidth: 520, minHeight: 390)
            .onDisappear {
                diagnostics.stop()
            }
        }
        .defaultSize(width: 560, height: 440)

        MenuBarExtra("SFX Back", systemImage: diagnostics.isMonitoring ? "waveform.circle.fill" : "waveform") {
            Button("打开音效工具") {
                openWindow(id: "diagnostics")
                NSApp.activate()
            }
            if diagnostics.isMonitoring {
                Button("停止监听") {
                    diagnostics.stop()
                }
            }
            Divider()
            Button("退出 SFX Back") {
                diagnostics.stop()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}
