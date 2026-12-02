import SwiftUI

struct DiagnosticsSection: View {
    @Bindable var model: DiagnosticsModel

    var body: some View {
        Section {
            Picker("音频进程", selection: $model.selectedProcessID) {
                Text("选择进程").tag(nil as AudioProcess.ID?)
                ForEach(model.processes) { process in
                    Text(process.label).tag(Optional(process.id))
                }
            }
            .disabled(model.isBusy)

            HStack {
                Button("刷新进程") {
                    model.refresh()
                }
                .disabled(model.isBusy)

                if model.isMonitoring && !model.isReplacing {
                    Button(model.isStarting ? "取消启动" : "停止监听") {
                        model.stop()
                    }
                } else {
                    Button("开始监听") {
                        model.start()
                    }
                    .disabled(model.isBusy || (!model.processes.isEmpty && model.selectedProcessID == nil))
                }
            }

            if model.isStarting && !model.isReplacing {
                Text("正在启动监听。").foregroundStyle(.secondary)
            }
            if let statistics = model.statistics, !model.isReplacing {
                TapReadings(statistics: statistics)
            }
            if let error = model.diagnosticErrorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("系统音频诊断")
        } footer: {
            Text("开始监听时，macOS 可能请求系统音频录制权限。诊断仅显示电平和计数，系统音频照常播放。")
        }
    }
}

private struct TapReadings: View {
    let statistics: TapStatistics

    var body: some View {
        LabeledContent("采样格式", value: "\(statistics.sampleRate.formatted(.number.precision(.fractionLength(0)))) Hz · \(statistics.channelCount) 声道")
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let peak = statistics.meter.peak
            let callbacks = statistics.meter.callbackCount
            LabeledContent("会话峰值", value: peak > 0 ? (20 * log10(peak)).formatted(.number.precision(.fractionLength(1))) + " dBFS" : "—")
                .monospacedDigit()
            LabeledContent("有声缓冲 / 回调", value: "\(statistics.meter.audibleBufferCount) / \(callbacks)")
                .monospacedDigit()
            if callbacks == 0 {
                Text("等待音频回调。请触发目标音效，或检查系统音频录制权限。")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
