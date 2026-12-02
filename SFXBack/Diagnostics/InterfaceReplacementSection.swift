import SwiftUI

struct InterfaceReplacementSection: View {
    let model: DiagnosticsModel
    let packURL: URL?
    let choosePack: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingScenes = false

    var body: some View {
        let status = presentation
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("自动替换", systemImage: "waveform")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.84))
                Spacer()
                action
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(status.title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(status.detail)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let status = model.statistics?.replacement {
                Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
                    .accessibilityHidden(true)
                HStack {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let last = status.lastRule.load(ordering: .relaxed)
                        let count = status.replacements.load(ordering: .relaxed)
                        Text("本次已替换 \(count) 次")
                            .monospacedDigit()
                            .help(status.ruleNames.indices.contains(last) ? status.ruleNames[last] : "")
                    }
                    Spacer()
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.34)) {
                            showingScenes.toggle()
                        }
                    } label: {
                        Label {
                            Text("支持的场景")
                        } icon: {
                            Image(systemName: "chevron.down")
                                .rotationEffect(.degrees(showingScenes ? 180 : 0))
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityValue(showingScenes ? "已展开" : "已收起")
                }
                .font(.callout)
                .foregroundStyle(.white.opacity(0.84))

                if showingScenes {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), alignment: .leading)], spacing: 10) {
                        ForEach(status.ruleNames.indices, id: \.self) { index in
                            Text(status.ruleNames[index])
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.body)
                    .padding(12)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
            if let error = model.replacementErrorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.84))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .foregroundStyle(.white)
        .background(Color(red: 0.15, green: 0.18, blue: 0.30), in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
    }

    private var presentation: (title: LocalizedStringKey, detail: LocalizedStringKey) {
        if model.isStoppingReplacement {
            return ("正在停用", "缓冲中的声音播放完后恢复原声。")
        }
        if model.isReconnecting {
            return ("等待音频设备", "系统原声照常播放，线路就绪后会自动恢复替换。")
        }
        if model.isStarting && model.isReplacing {
            return ("正在启用", "如果 macOS 询问，请允许系统音频录制。")
        }
        if model.statistics?.replacement != nil {
            return ("运行中", "关闭窗口后仍会在菜单栏运行。")
        }
        if model.isBusy {
            return model.isReplacing
                ? ("正在停用", "即将恢复播放系统原声。")
                : ("已关闭", "音频诊断结束后即可启用。")
        }
        if packURL == nil {
            return ("等待选择音效包", "请选择包含经典音效的文件夹。")
        }
        return ("已关闭", "打开开关即可使用当前音效包。")
    }

    @ViewBuilder
    private var action: some View {
        if model.isReplacing || packURL != nil {
            Toggle("自动替换", isOn: Binding(
                get: { model.isReplacing },
                set: { isOn in
                    if isOn, let packURL {
                        model.startReplacement(pack: packURL)
                    } else if !isOn {
                        model.stop()
                    }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("自动替换")
            .tint(Color(red: 0.38, green: 0.77, blue: 0.68))
            .disabled(model.isReplacing ? !model.isMonitoring || model.isStoppingReplacement : model.isBusy)
        } else {
            Button("选择音效包…", action: choosePack)
                .buttonStyle(.bordered)
        }
    }
}
