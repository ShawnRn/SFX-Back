# SFX Back

简体中文 · [English](README.en.md)

SFX Back 是一个 macOS 菜单栏 App，可以用内置的原创复古音效或你自备的音效包，替换截屏、访达文件操作和废纸篓等声音，也可以单独更换 macOS 的默认提示音。

## 安装和使用

当前构建面向 **Apple 芯片 Mac**，最低系统版本为 **macOS 27.0**。本地构建使用 Xcode 27.2。

下载 [v0.1.1 开发预览版](https://github.com/ShawnRn/SFX-Back/releases/tag/v0.1.1)。当前下载包为 ad-hoc 签名，尚未通过 Apple 公证；macOS 可能拒绝运行，此时推荐从源码使用 Xcode 构建。

1. 打开 `SFX-Back-0.1.1-arm64.dmg`，把 **SFX Back** 拖入「应用程序」。
2. 打开 App，在「概览」打开「自动替换」，无需先导入音效包。升级会保留仍可访问的自选音效包。
3. 如果 macOS 询问，允许 SFX Back「仅系统录音」。关闭窗口后，替换仍会在菜单栏运行。可随时从「概览」或菜单栏停用。
4. 在「支持的场景」查看当前音效包的映射。「音效库」可以试听单个文件、设置系统提示音或恢复原提示音。

通常只有启用界面音效替换或主动开始音频诊断时，App 才会发起系统录音授权检查。它通过 Core Audio 在内存中识别系统音效。诊断窗口只显示音频电平和计数。

## 可选：导入自己的音效包

[内置复古音效包](SFXBack/Resources/RetroSoundPack/PROVENANCE.md)为原创合成，不是 Apple 原版。若要换用自己可访问的 macOS Catalina 原版，可从系统卷复制下列两个目录，再点击「导入…」选择包含它们的父文件夹。保留 `SystemSounds` 里的子目录和文件名，后者用于自动匹配。随时可点击「使用内置包」切回；更换后下一次启用自动替换时生效。

| 来源目录 | 放到音效包中 |
| --- | --- |
| `/System/Library/Sounds/` | `Alerts/` |
| `/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/` | `SystemSounds/` |

如果只想更换默认提示音，可以在「音效库」打开一个自备的 AIFF 文件并点击「设为系统提示音」。Catalina 安装包和其他参考音源见[音源与场景清单](SOUND-SOURCES.md)。

## 支持范围

| 场景 | 当前支持 |
| --- | --- |
| 废纸篓 | 拖入废纸篓、清空废纸篓 |
| 截屏 | 系统截屏声 |
| 访达与磁盘 | 系统卷挂载音。已验证的访达粘贴、同卷移动和撤回在测试机器上复用同一音效 |
| Siri | 开始、短版开始、取消及确认样本。识别已通过样本回归，实际 Siri 播放路径待核对 |
| 默认提示音 | 把所选 AIFF 设为 macOS 提示音，可随时恢复 |

未识别的声音照常播放。更换设备时会先恢复原声，兼容的输出就绪后再恢复替换。系统音效进程被系统回收、音频线路停顿或处理超时后，也会自动释放并重建替换；处理故障采用逐步延长的重试间隔，连续五次重试仍不成功则保留原声并提示手动启用。「高级工具」提供同卷文件移动补播和系统音频诊断。高频桌面操作和不同输出设备的实机覆盖仍在完善，见[开发计划](PLAN.md)。

## 自定义映射

可在音效包根目录添加 `sfxback.json`。清单可以覆盖默认映射，也可以为捕获到的其他系统声音添加规则。每条规则使用一个参考来源。

```json
{
  "version": 1,
  "replacements": [
    {
      "name": "卷推出",
      "systemSample": "system/Volume Unmount.aif",
      "replacement": "Alerts/Funk.aiff"
    },
    {
      "name": "媒体键",
      "referenceSample": "User Samples/Modern Media Keys.aif",
      "replacement": "Alerts/Funk.aiff"
    }
  ]
}
```

`systemSample` 相对于当前系统的 Core Audio `SystemSounds` 目录。`referenceSample` 和 `replacement` 相对于音效包根目录。

## 构建和打包

用 Xcode 打开 `SFXBack.xcodeproj`，选择 `SFXBack` scheme，在 My Mac 上运行。需要固定本地签名身份时，可在 Git 忽略的 `Config/Signing.local.xcconfig` 中指定签名配置。

打包使用 [create-dmg/create-dmg](https://github.com/create-dmg/create-dmg) 的 shell 版本，已用 v1.3.0 验证。运行下面的命令会构建 arm64 Release 并将带背景的 DMG 输出到 `dist/`。

```sh
brew install create-dmg
./scripts/package-dmg.sh
```

如果机器上的同名命令来自 npm，可用 `SFXBACK_CREATE_DMG` 指向 shell 版本。脚本也接受一个已构建的 `.app` 路径，便于复用签名后的构建产物。

```sh
SFXBACK_CREATE_DMG=/path/to/create-dmg ./scripts/package-dmg.sh "/path/to/SFX Back.app"
```

当前本地 DMG 用于开发验证。公开分发时，请用 Developer ID 签名并完成 Apple 公证。[Apple 公证文档](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## 回归测试

在仓库根目录执行以下命令。音效识别测试使用本地 Catalina 音效包，线路恢复测试使用模拟设备。

```sh
test_dir="$(mktemp -d)"
xcrun swiftc -O -swift-version 6 \
  SFXBack/Diagnostics/InterfaceSoundRules.swift SFXBack/Diagnostics/InterfaceSoundRouter.swift \
  SFXBack/Diagnostics/InterfaceAudioPipeline.swift Tests/InterfaceAudioRegression.swift \
  -o "$test_dir/interface-audio-regression"
"$test_dir/interface-audio-regression" "LocalSoundPacks/Catalina 10.15.7 (19H15)"

xcrun swiftc -O -swift-version 6 SFXBack/Diagnostics/*.swift Tests/AudioRouteRecoveryRegression.swift \
  -o "$test_dir/route-recovery"
"$test_dir/route-recovery"
```
