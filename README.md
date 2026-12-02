# SFX Back

SFX Back 是一个 macOS 菜单栏 App，目标是在现代 macOS 上恢复 Big Sur 之前的经典提示音，以及经实测可以可靠替换的系统界面音效。

## 运行原型

用 Xcode 27.2 打开 `SFXBack.xcodeproj`，选择 `SFXBack` scheme，在 My Mac 上运行。当前原型的部署目标为 macOS 27.0。

- **启用自动替换**使用已选 Catalina 音效包，识别系统音效进程播放的「拖到废纸篓」「清空废纸篓」「截屏」「卷挂载」新版样本并回放经典声音。未知声音随同通常约 125 毫秒缓冲继续播放，识别在独立队列运行。若处理未赶上回放期限，当前缓冲先播放原声，随后解除接管。关闭窗口后仍可从菜单栏停用。
- **本地音效**可选择单个文件或整个音效包文件夹，按相对路径选择并试听。App 会记住上次打开的音效包文件夹。
- **设为系统提示音**会将所选 AIFF 复制到 `~/Library/Sounds/`，并直接把它设为 macOS 默认提示音。可用「测试系统提示音」触发真正的系统 beep，在窗口或菜单栏选择「恢复原提示音」即可还原。启用会跨 App 重启保留。
- **系统音频诊断**从 Core Audio 已发现的进程中选择一个，显示采样率、声道数、峰值和缓冲计数。开始监听时，macOS 可能要求授权「系统音频录制」。选择进程前可先触发一次目标声音，再刷新列表。
- 计数是音频缓冲数。一次短音也可能增加多个有声缓冲。可以逐项触发声音，观察计数是否随之变化。
- 诊断保留原声，关闭窗口或停止时会释放监听。自动替换使用系统音频录制授权，仅支持符合条件的立体声音效输出设备。检测到音频流异常、进程或输出设备变化时会停用替换。

[音源与场景清单](SOUND-SOURCES.md)说明如何找到本地音效包。[开发计划](PLAN.md)记录首版范围与验收条件。[原始调研记录](macos_app.md)记录项目背景。

## 高频替换回归

本地音效包就绪后，可以运行以下检查，覆盖连续重叠、前一段被截断、声音采样缓慢偏移、截图原声的衰减尾音和未识别波形的逐帧透传。

```sh
test_dir="$(mktemp -d)"
xcrun swiftc -O -swift-version 6 SFXBack/Diagnostics/InterfaceSoundRules.swift \
  SFXBack/Diagnostics/InterfaceSoundRouter.swift SFXBack/Diagnostics/InterfaceAudioPipeline.swift \
  Tests/InterfaceAudioRegression.swift \
  -o "$test_dir/interface-audio-regression"
"$test_dir/interface-audio-regression" "LocalSoundPacks/Catalina 10.15.7 (19H15)"
```
