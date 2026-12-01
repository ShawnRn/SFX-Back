# macOS 经典音效还原 App 调研与方案记录

---

## 提问 1：实现可行性与技术路线

> **用户**：我想做一个 macOS App，类似「Bring Back SFX」，就是把经典的 Big Sur 之前的 macOS 音效带回来，我觉得新的不好听，看看有没有办法实现

### 核心结论

完全可行，而且**不需要关闭 SIP**，用原生 Swift + SwiftUI 就能做出体验很完整的常驻菜单栏 App。

动手前需要先把 macOS 的系统音效拆成两类来看，两者的实现难度完全不在一个维度：

1. **提示音（Alert Sounds）**：如经典的 Basso、Funk、Glass、Purr、Sosumi、Submarine、Tink 等，原文件在 `/System/Library/Sounds/`。这类**极好解决**——把 Big Sur 之前的 `.aiff` 文件放进 `~/Library/Sounds/` 即可直接出现在系统设置里，再通过 `defaults` 写入配置就能一键切换，零权限门槛。
2. **系统 UI 音效（System UI SFX）**：真正让人怀念的「灵魂」都在这里，比如清空废纸篓的揉纸声、拖入废纸篓、截屏快门、音量调节的哒哒声、Finder 移动/复制完成、磁盘挂载等。它们位于 `/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/`。从 Big Sur 引入 **SSV（Signed System Volume）** 后，整个 `/System` 分区是加密签名的只读快照，直接覆盖文件必须关 SIP + 关 `authenticated-root` + 重建快照，每次系统更新还会还原，完全不适合做成正经 App。

绕开 SSV 限制，目前有两条无需关闭 SIP 的实用技术路线，各有取舍：

### 路线一：Core Audio Process Tap 实时「拦截替换」（覆盖最全、最有意思）

macOS 的绝大多数系统音效（包括 `AudioServicesPlaySystemSound` 触发的 UI 音效）都是交由系统守护进程 **`systemsoundserverd`** 统一播放的。

借助 macOS 14.2 起原生提供的 **Core Audio Process Tap**（`AudioHardwareCreateProcessTap`），可以在**不装虚拟声卡驱动（无需 BlackHole）**的前提下，精准接管单个进程的音频流：

1. **静音并抓取原声**：从 `kAudioHardwarePropertyProcessObjectList` 找到 `systemsoundserverd`，创建 `CATapDescription` 并将 `muteBehavior` 设为 `.mutedWhenTapped`。这样新版音效不会从扬声器出来，但 App 会在回调里拿到它的实时 PCM 音频流。
2. **20–30 ms 极速音频指纹匹配**：SSV 只禁写、**不禁读**。App 启动时直接读取系统目录里那十几个新版 `.aif` 文件的前 1024–2048 个采样点（约 20–40 ms），配合 Accelerate 框架的 `vDSP` 做归一化互相关（抵消提示音量滑块缩放和采样率差异）。
3. **命中即替换，未命中即透传**：
   - 一旦匹配到某个新版系统音效（例如新版 `EmptyTrash.aif`），直接丢弃原音频，用预加载在内存里的 `AVAudioEngine` 瞬间补播旧版经典揉纸声；
   - 如果没匹配上（比如某些第三方 App 借用系统通道发出的通知音），直接把 PCM 透传给默认输出设备，不破坏其他软件的正常声音。

**实测前需要注意的坑：**
* 需要申请轻量级的「仅限系统音频录制（System Audio Recording Only）」权限；
* 需实测确认个别交互（例如音量键反馈 `OSDUIHelper` 或部分 Finder 声音）是否全部走 `systemsoundserverd`，还是有进程自己通过 `NSSound` 独立发声；
* 常驻监听系统进程音频流时，需要留意是否会触发系统状态栏的音频录制隐私指示点。

### 路线二：静音原生 UI 音效 + 监听系统事件补播（最稳妥、功耗极低）

如果不想常驻抓取音频流，可以走经典的「关原声 + 听事件 + 补播」思路：

1. **关闭系统原生 UI 音效**：引导用户关闭（或用 `defaults` 写入 `com.apple.systemsound` 关闭）系统的「播放用户界面声音效果」与「更改音量时播放反馈音」。
2. **分场景用系统 API 监听并低延迟补播**：

| 音效场景 | 监听方案 / 系统 API | 所需权限与局限 |
| :--- | :--- | :--- |
| **系统提示音** | 安装旧版 `.aiff` 至 `~/Library/Sounds/` 并修改偏好设置 | 无额外权限，100% 原生覆盖 |
| **音量调节哒哒声** | `CoreAudio` 监听默认设备音量属性变化，或 `CGEventTap` 监听媒体键 | 辅助功能权限（如用键鼠监听），手感还原度极高 |
| **拖入 / 清空废纸篓** | `FSEvents` / `DispatchSource` 监听 `~/.Trash` 文件数增减与归零 | 需「完全磁盘访问权限」（TCC 保护废纸篓） |
| **截屏快门声** | `NSMetadataQuery` 监听 `kMDItemIsScreenCapture == 1`，或监听截屏目录与 `screencaptureui` | 略微有一点落盘延迟，复制到剪贴板的截图需配合 `NSPasteboard` 检测 |
| **磁盘挂载 / 弹出** | `NSWorkspace.didMountNotification` / `didUnmountNotification` | 无权限要求，精准零延迟 |

这条路线的优点是极其轻量、稳定、没有音频录制指示器干扰；缺点是像「Finder 文件拷贝完成」「拖放归位」这类没有公开通知的私有行为很难做到 100% 无缝接管。

### 架构建议与版权注意点

* **推荐混合架构**：提示音直接走 `~/Library/Sounds/` 原生替换；核心 UI 音效优先写一个极简 Demo 测试 **路线一（Process Tap + `systemsoundserverd`）** 能否顺利抓取并静默替换。如果实测跑通，体验会直接降维打击；如果遇到系统隐私指示灯或进程隔离限制，再平滑退回 **路线二（事件监听）**。
* **素材与扩展性**：Big Sur 之前的原生 `.aif` 音频文件属于 Apple 版权资产。如果打算开源或公开发布，建议把 App 做成**音效包驱动的架构（Sound Pack Engine）**——内置一套自制/免版权音效，同时支持用户一键导入自备的 Catalina / Mojave 经典音效包（甚至可以顺手支持 Mac OS 9、Windows XP、Switch 这类自定义主题包），规避版权风险的同时可玩性高很多。

---

## 提问 2：现有开源项目与竞品调研

> **用户**：先找一下有没有已经实现了这个功能/目的的开源项目，不然又重复造轮子了

### 调研结论

**目前还没有一个开源、独立、专门用来还原 Big Sur 之前 macOS 完整系统 UI 音效的 App**。网上流传最广的方案依然停留在「手动把旧版 `.aiff` 拷进 `~/Library/Sounds/`」的攻略，只能恢复提示音，完全管不了废纸篓、截图、音量哒哒声这些系统 UI 音效。

### 一、最接近目标的现有项目

| 项目名称 | 性质 | 核心功能与局限 |
| :--- | :--- | :--- |
| **Xounds Redux** | 商业闭源（$10） | 2026 年推出的经典软件现代重制版，支持为 100 多种 macOS 界面交互自定义音效，兼容 Mac OS 8–9 Sound Sets、Windows 主题包和 Mechvibes 音效包。但它不开源，且限定 Apple Silicon 与 macOS 26.5+；不过作者披露了其底层高度依赖 Accessibility（辅助功能）监听 UI 事件，验证了事件路线的上限。 |
| **eploko/PlatinumSnd.spoon** | 开源（Lua） | 基于 Hammerspoon 的插件，用于在现代 macOS 上还原 Mac OS 9 界面音效，已实现清空废纸篓、拖拽文件到图标并放下等事件触发。缺点是依赖 Hammerspoon 宿主且仅 5 Star 左右，并非独立原生 App。 |
| **charlierobin/oscar-the-grouch-version-1** | 开源 | 专门监听 macOS 废纸篓操作并播放自定义音效的小工具，在 Catalina、Big Sur 和 Monterey 上验证过，适合参考废纸篓检测逻辑。 |
| **dannystewart/volumeHUD** | 开源（Swift） | 用来带回经典音量 HUD 的原生工具，但顺手把「拦截音量键 + 遵循系统音量反馈音偏好 + 按住 Shift 反转反馈音」的逻辑写得很完整，做旧版音量哒哒声时可以直接复用思路。 |

### 二、可直接参考的底层开源轮子

* **Core Audio Process Tap 拦截方案参考**：
  * **insidegui/AudioCap**：目前社区最标准的 `AudioHardwareCreateProcessTap` + `CATapDescription` 示例代码，清晰演示了如何按进程抓取系统音频。
  * **FineTune** 与 **bahmetpalanci/teams-volume**：均为免虚拟声卡驱动的开源 Swift / SwiftUI 菜单栏项目，基于 macOS 14.2+ / 15+ 的 Process Tap API 实时拦截并控制指定进程音频，能直接参考它们的后台保活与权限处理。
* **系统音效清单与对照素材**：
  * **extratone/macOSsystemsounds** 与 **ThisIsNoahEvans/BigSurSounds**：GitHub 上已经有人整理了多格式的系统音效存档以及 Big Sur 完整的新版音效列表（如 `Drag To Trash`、`Poof Item Off Dock` 等），如果走「音频指纹匹配替换」路线，正好拿来做比对清单。

### 总结

这**完全不算重复造轮子**。目前市场上缺的就是一个**开源、免费、免关 SIP、开箱即用还原 Catalina 时代经典 UI 音效（并支持扩展自定义音效包）**的原生 SwiftUI 菜单栏 App。