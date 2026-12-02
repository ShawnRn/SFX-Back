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
            .disabled(model.isMonitoring)

            HStack {
                Button("刷新进程") {
                    model.refresh()
                }
                .disabled(model.isMonitoring)

                if model.isMonitoring {
                    Button("停止监听") {
                        model.stop()
                    }
                } else {
                    Button("开始监听") {
                        model.start()
                    }
                    .disabled(model.selectedProcessID == nil)
                }
            }

            if let tap = model.tap {
                TapReadings(tap: tap)
            }
            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("系统音频诊断")
        } footer: {
            Text("开始监听时，macOS 可能请求系统音频录制权限。诊断仅显示电平和计数，系统音频照常播放。")
        }
        .task {
            if !model.isMonitoring {
                model.refresh()
            }
        }
    }
}

private struct TapReadings: View {
    let tap: ProcessTap

    var body: some View {
        LabeledContent("采样格式", value: "\(Int(tap.format.mSampleRate)) Hz · \(tap.format.mChannelsPerFrame) 声道")
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let peak = tap.meter.peak
            let callbacks = tap.meter.callbackCount
            LabeledContent("会话峰值", value: peak > 0 ? (20 * log10(peak)).formatted(.number.precision(.fractionLength(1))) + " dBFS" : "—")
                .monospacedDigit()
            LabeledContent("有声缓冲 / 回调", value: "\(tap.meter.audibleBufferCount) / \(callbacks)")
                .monospacedDigit()
            if callbacks == 0 {
                Text("等待音频回调。请触发目标音效，或检查系统音频录制权限。")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
