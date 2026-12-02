import SwiftUI

struct InterfaceReplacementSection: View {
    let model: DiagnosticsModel
    let packPath: String

    var body: some View {
        Section("经典界面音效") {
            if model.isReplacing {
                Button(model.isStarting ? "取消启用" : "停用替换") {
                    model.stop()
                }
                .disabled(!model.isMonitoring || model.isStoppingReplacement)
            } else {
                Button("启用自动替换") {
                    model.startReplacement(pack: URL(filePath: packPath, directoryHint: .isDirectory))
                }
                .disabled(packPath.isEmpty || model.isBusy)
            }

            if model.isStoppingReplacement {
                Text("正在停用，播放缓冲中的声音。")
                    .foregroundStyle(.secondary)
            } else if model.isReconnecting {
                Text("正在等待兼容的系统音效输出。系统原声照常播放。")
                    .foregroundStyle(.secondary)
            } else if model.isStarting && model.isReplacing {
                Text("正在连接系统音效输出。")
                    .foregroundStyle(.secondary)
            }
            if let status = model.statistics?.replacement {
                Text(status.ruleNames.joined(separator: "、"))
                    .foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let last = status.lastRule.load(ordering: .relaxed)
                    let count = status.replacements.load(ordering: .relaxed)
                    let value = status.ruleNames.indices.contains(last)
                        ? "\(count) 次 · \(status.ruleNames[last])"
                        : "等待系统音效"
                    LabeledContent("已替换", value: value).monospacedDigit()
                }
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.secondary)
            }
        }
    }
}
