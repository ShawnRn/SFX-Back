# SFX Back

SFX Back 是一个 macOS 菜单栏 App，目标是在现代 macOS 上恢复 Big Sur 之前的经典提示音，以及经实测可以可靠替换的系统界面音效。

## 运行原型

用 Xcode 27.2 打开 `SFXBack.xcodeproj`，选择 `SFXBack` scheme，在 My Mac 上运行。当前原型的部署目标为 macOS 27.0。

在「概览」选择音效包并启用自动替换。「音效库」用于试听和设置系统提示音，「高级工具」包含文件移动补播与系统音频诊断。

- **启用自动替换**使用已选 Catalina 音效包，识别系统音效进程播放的「拖到废纸篓」「清空废纸篓」「截屏」「卷挂载」新版样本并回放经典声音。未知声音随同通常约 125 毫秒缓冲继续播放，识别在独立队列运行。若处理未赶上回放期限，保留已完成的音效帧，从第一个缺失帧起平滑回退原声，等缓冲中的原声播完再解除接管。若声音持续，检测到超时后最多再等待约 600 毫秒。关闭窗口后仍可从菜单栏停用。手动停用优先让已缓冲的声音播完，持续有声音时最多等待约 600 毫秒。
- **Siri 音效**为开始、短版开始、取消和确认样本提供 Catalina 替换映射。短版开始沿用 Catalina 的开始音。映射已通过本地样本回归，Siri 实际触发路径仍待实机验证。
- **Finder 文件操作**在测试的 macOS 27.2.1 上，已完成的粘贴、同卷移动和撤回会复用系统的 `Volume Mount.aif`，由自动替换播放 Catalina 对应音效。
- **文件移动补播**可为所选目录树内的同卷移动使用本地音频。已识别到相邻的 Finder 系统音效时会跳过补播，避免双响。提供 Mac OS 9 拖放音作为可选素材。
- **本地音效**可选择单个文件或整个音效包文件夹，按相对路径选择并试听。App 会记住上次打开的音效包文件夹。
- **设为系统提示音**会将所选 AIFF 复制到 `~/Library/Sounds/`，并直接把它设为 macOS 默认提示音。可用「试听当前提示音」触发系统提示音，在窗口或菜单栏选择「恢复原提示音」即可还原。启用会跨 App 重启保留。
- **系统音频诊断**从 Core Audio 已发现的进程中选择一个，显示采样率、声道数、峰值和缓冲计数。开始监听时，macOS 可能要求授权「系统音频录制」。选择进程前可先触发一次目标声音，再刷新列表。
- 计数是音频缓冲数。一次短音也可能增加多个有声缓冲。可以逐项触发声音，观察计数是否随之变化。
- 诊断保留原声，关闭窗口或停止时会释放监听。自动替换使用系统音频录制授权，支持符合条件的单声道、立体声和多声道输出。单声道会下混左右声道，多声道使用设备指定的左右声道。启动时先保留系统原声，收到可用的输入与输出缓冲后才开始接管。切换输出设备、变更采样率或首选左右声道、系统音效进程重启时，会先恢复原声，再等待兼容的音频线路稳定后恢复替换。若回连时迟迟收不到可用缓冲，会再次检查当前线路并重试。带输入通道的合并设备继续播放原声。回放超时等处理故障会停用替换。

[音源与场景清单](SOUND-SOURCES.md)说明如何找到本地音效包。[开发计划](PLAN.md)记录首版范围与验收条件。[原始调研记录](macos_app.md)记录项目背景。

## 自定义音效映射

App 每次启用界面音效替换时，会读取所选音效包根目录下可选的 `sfxback.json`。没有清单时继续使用内置 Catalina 映射。清单可以覆盖同一个系统样本的替代音，也可以增加新样本。下面是一个示例。

```json
{
  "version": 1,
  "replacements": [
    {
      "name": "自选推出音效",
      "systemSample": "system/Volume Unmount.aif",
      "replacement": "Alerts/Funk.aiff"
    },
    {
      "name": "自选媒体键音效",
      "referenceSample": "User Samples/Modern Media Keys.aif",
      "replacement": "Alerts/Funk.aiff"
    }
  ]
}
```

每条规则使用一个参考来源。`systemSample` 相对于 macOS 的 Core Audio `SystemSounds` 目录，`referenceSample` 和 `replacement` 相对于所选音效包根目录。替换发生在被捕获的系统音效进程实际播放参考波形时。无效路径、缺失音频和冲突的参考样本会在接管前报告。

## 本机构建签名

`Config/Signing.xcconfig` 可选载入同目录下的 `Signing.local.xcconfig`。在本机开发时，可将该本地文件中的 `CODE_SIGN_STYLE` 设为 `Manual`，将 `CODE_SIGN_IDENTITY` 设为钥匙串中有效的 Apple Development 签名标识。Git 忽略本地文件。构建保留相同的包标识及签名身份，有助于 macOS 在更新构建后识别同一个 App。

常规启动不会枚举 Core Audio 进程或打开音频 tap。点击启用自动替换或开始诊断时，macOS 才会核对系统音频录制授权。首次切换签名身份时，macOS 仍可能要求授权。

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

音频路由恢复可用模拟设备回归验证，运行时不接入真实音频设备。

```sh
test_dir="$(mktemp -d)"
xcrun swiftc -O -swift-version 6 SFXBack/Diagnostics/*.swift \
  Tests/AudioRouteRecoveryRegression.swift -o "$test_dir/route-recovery"
"$test_dir/route-recovery"
```
