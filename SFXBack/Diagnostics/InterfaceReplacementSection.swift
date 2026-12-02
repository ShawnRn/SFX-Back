import SwiftUI

struct InterfaceReplacementSection: View {
    let model: DiagnosticsModel
    let packURL: URL?
    let choosePack: () -> Void

    var body: some View {
        let status = presentation
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: status.symbol)
                    .font(.title2)
                    .foregroundStyle(status.symbol == "checkmark.circle.fill" ? Color.green : Color.secondary)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(status.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(status.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                action.controlSize(.large)
            }

            if let status = model.statistics?.replacement {
                Divider()
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let last = status.lastRule.load(ordering: .relaxed)
                    let count = status.replacements.load(ordering: .relaxed)
                    LabeledContent("本次已替换") {
                        Text("\(count) 次").monospacedDigit()
                        if status.ruleNames.indices.contains(last) {
                            Text(status.ruleNames[last]).foregroundStyle(.secondary)
                        }
                    }
                }
                DisclosureGroup("支持的场景") {
                    Text(status.ruleNames.joined(separator: "、"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
            }
            if let error = model.replacementErrorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var presentation: (title: LocalizedStringKey, detail: LocalizedStringKey, symbol: String) {
        if model.isStoppingReplacement {
            return ("正在停用", "缓冲中的声音播放完后恢复原声。", "pause.circle")
        }
        if model.isReconnecting {
            return ("等待音频设备", "系统原声照常播放，线路就绪后会自动恢复替换。", "arrow.clockwise")
        }
        if model.isStarting && model.isReplacing {
            return ("正在启用", "如果 macOS 询问，请允许系统音频录制。", "hourglass")
        }
        if model.statistics?.replacement != nil {
            return ("自动替换已启用", "关闭此窗口后，替换仍会在菜单栏运行。", "checkmark.circle.fill")
        }
        if model.isBusy {
            return model.isReplacing
                ? ("正在停用", "即将恢复播放系统原声。", "pause.circle")
                : ("自动替换已关闭", "音频诊断结束后即可启用。", "pause.circle")
        }
        if packURL == nil {
            return ("选择音效包开始", "请选择包含经典音效的文件夹。", "folder.badge.plus")
        }
        return ("自动替换已关闭", "启用后，支持的系统声音会自动换成经典版本。", "pause.circle")
    }

    @ViewBuilder
    private var action: some View {
        if model.isReplacing {
            Button(model.isStarting ? "取消启用" : "停用替换") { model.stop() }
                .buttonStyle(.bordered)
                .disabled(!model.isMonitoring || model.isStoppingReplacement)
        } else if let packURL {
            Button("启用自动替换") { model.startReplacement(pack: packURL) }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy)
        } else {
            Button("选择音效包…", action: choosePack)
                .buttonStyle(.borderedProminent)
        }
    }
}
