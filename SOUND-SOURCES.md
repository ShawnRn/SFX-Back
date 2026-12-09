# 音源与场景清单

在 SFX Back 中点击「选择音效包」，打开下列目录即可试听。同一个场景的素材文件、历史版本和现代 macOS 触发方式分别核对。

## 本地音效包

| 目录（位于 `LocalSoundPacks/`） | 来源与用途 |
| --- | --- |
| `Catalina 10.15.7 (19H15)` | Apple 产品 `001-68446` 的 `InstallESDDmg.pkg`。`pkgutil --check-signature` 显示 `signed Apple Software`，包内 `SystemVersion.plist` 确认为 10.15.7（19H15）。共提取 89 个原始文件，包括 14 个提示音、62 个 Core Audio 音效及 13 个其他系统资源。所有音频均已解码，逐文件 SHA-256 保存在包内。[Apple CDN 原包](https://swcdn.apple.com/content/downloads/26/37/001-68446/r1dbqtmf3mtpikjnd04cq31p4jk91dceh8/InstallESDDmg.pkg) |
| `Reference - Current Alerts` | [extratone/macOSsystemsounds](https://github.com/extratone/macOSsystemsounds/tree/f3e8dcd8d2318d099ade479ad1b9778ce4e65cc7/aiff) 的 14 个独立 AIFF。它们和本机 macOS 27.2.1 `/System/Library/Sounds/` 中的同名文件逐字节相同，作为现代提示音对照。 |
| `Mac OS 9 Platinum - Finder` | [EHowardHill/Mac-OS-9-Platinum-Sounds](https://github.com/EHowardHill/Mac-OS-9-Platinum-Sounds/tree/c9a3f234c46494651a92b16b4632ffdf19daa4f3/wav) 导出的两份 WAV。原资源 ID 为 `fdrp`（Receive Drop）和 `fcpd`（Copy Done）。两份都是独立的 Mac OS 9 主题候选，[事件对应表](https://github.com/eploko/PlatinumSnd.spoon/blob/602f2eaa60387f42cef1cda7c235f31fe0150588/docs/sound-decode.md)。 |

上述本地素材存放在项目忽略的 `LocalSoundPacks/` 目录，不进 Git 或安装包。App 默认使用独立合成的[原创复古音效包](SFXBack/Resources/RetroSoundPack/PROVENANCE.md)，不包含 Apple 原版录音。

## Catalina 界面音效

| 场景 | 原始文件（相对 `SystemSounds/`） |
| --- | --- |
| Finder 移到废纸篓 | `finder/move to trash.aif` |
| Dock 接收拖至废纸篓 | `dock/drag to trash.aif` |
| 清空废纸篓 | `finder/empty trash.aif` |
| 截图与快门 | `system/Grab.aif`、`system/Shutter.aif`，各操作对应关系待实测 |
| 音量键反馈 | `AppSounds/BezelServices/volume.aiff`，来自 `BezelServices.loginPlugin`。`system/Media Keys.aif` 也在包内 |
| 磁盘挂载、推出 | `system/Volume Mount.aif`、`system/Volume Unmount.aif` |
| 从 Dock 拖出项目 | `dock/poof item off dock.aif` |
| 开始、结束录制 | `system/begin_record.caf`、`system/end_record.caf`，触发映射待实测 |
| 辅助功能 | `accessibility/` 下的鼠标键、慢速键、粘滞键音效 |
| 电源连接、AirDrop、邮件、信息 | `AppSounds/PowerChime/`、`AppSounds/AirDrop/`、`AppSounds/Mail/`、`AppSounds/Messages/` |
| 系统通话、FaceTime、Siri、手写 | `telephony/`、`facetime/`、`siri/`、`ink/` |

对照本机 macOS 27.2.1，14 个旧提示音、清空废纸篓、Dock 拖到废纸篓和卷挂载的同名文件字节有变化。Finder 移到废纸篓、旧快门、媒体键、推出及 BezelServices 音量提示的同名文件仍与 Catalina 一致。现代系统另外有 `system/Screen Capture.aif`。文件一致性只说明资源存在，具体场景使用哪个文件需要实测。

Catalina 的 `Core.pkg` 清单中，Core Audio 的 Finder 目录只有「移到废纸篓」「清空废纸篓」两份音效。Finder.app 另有 `Invitation.aiff`。普通移动、放回和复制完成暂无确认的 Catalina 独立音效文件，当前仍需验证 Catalina 操作时是否播放共用音效。

### Siri 音效映射

对比本机 macOS 27.2.1 与 Catalina 包，`siri/jbl_begin.caf`、`siri/jbl_cancel.caf`、`siri/jbl_confirm.caf` 解码后的样本均不同，分别映射到 Catalina 的同名音效。本机另有 `siri/jbl_begin_short.caf`，样本与长版不同，共用 Catalina 开始音。取消音约有 44 ms 的近静音前导，匹配从有效波形开始，原样回放前导。

已验证四段完整样本进入识别器后的单次匹配及替换，暂未确认 Siri 实际使用的进程和音频路径。

## Finder 场景验证

| 场景 | 真机触发方式 |
| --- | --- |
| 同卷移动 | 在两个文件夹之间拖放，另测复制后用 ⌘⌥V 移动 |
| 跨卷移动 | 按住 ⌘ 拖放到另一卷，等进度结束 |
| 复制完成 | 同卷按住 ⌥ 拖放，跨卷直接拖放，另测小文件和有进度窗口的大文件 |
| 移到废纸篓 | 分别使用 ⌘⌫ 和拖到废纸篓 |
| 清空废纸篓 | 在仅有测试文件的环境中执行清空 |
| 放回 | 从废纸篓对测试文件选择「放回」 |

Finder 的跨卷拖放和按住 ⌘ 拖放分别对应复制与移动。[Apple Finder 使用手册](https://support.apple.com/guide/mac-help/organize-files-in-folders-mh26885/mac)

对每个场景记录实际音频进程、是否观察到 PCM、命中的素材及是否出现双响。跨卷和同卷的结果独立记录。

在 macOS 27.2.1 实机上，隔离目录中的普通粘贴、撤回、同卷移动和撤回移动均识别为系统 `system/Volume Mount.aif`。这里比对的是该系统实际送出的样本。前 Big Sur 系统同一操作对应的播放行为仍待历史实机核对。
