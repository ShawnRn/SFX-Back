# SFX Back 项目约定

## GitHub 发布与 DMG 打包

- 发布到 `ShawnRn/SFX-Back`。让发布 Tag 对应构建安装包的源码提交；Tag 和 GitHub Release 使用 `v<版本>`，DMG 文件名使用 `SFX-Back-<版本>-arm64.dmg`。构建后核对 App 的版本号与架构。
- **发布 DMG 必须使用 [create-dmg/create-dmg](https://github.com/create-dmg/create-dmg) 的 shell CLI**（已验证 v1.3.0），不要误用同名的 npm CLI。若 PATH 中有多个版本，通过 `SFXBACK_CREATE_DMG` 指定正确的可执行文件。
- **默认保留项目图片背景**。运行 [打包脚本](scripts/package-dmg.sh)，使用 [默认背景](Packaging/dmg-background.tiff)、Finder 图标布局和拖放到「应用程序」的链接。可以传入单独构建好的发布版 App，而不覆盖正在运行的本地开发版本：

  ```sh
  SFXBACK_CREATE_DMG=/path/to/create-dmg \
    ./scripts/package-dmg.sh '/path/to/Release/SFX Back.app'
  ```

- 打包需在 Finder 自动化可用的 macOS 图形会话运行。若 Finder 超时，先排查并重试；不要使用 `--skip-jenkins`、`--sandbox-safe` 或无背景的普通镜像作为发布替代。打包后用 `hdiutil verify` 验证镜像，并只读挂载核对 `.background/dmg-background.tiff`、Finder `.DS_Store` 的背景设置、`Applications` 链接和 App 签名。
- 在 DMG 同一目录生成 `.dmg.sha256` 文件，将两者上传到 GitHub Release，并核对上传件的 SHA-256。没有 Developer ID 签名和 Apple 公证的构建应标注为开发预览，说明签名和公证状态，不指示用户绕过系统安全保护。
- 不提交或分发 `LocalSoundPacks/`、本地签名配置、构建目录，或 iCloud 产生的重复 Xcode 工程。安装包不附带 Apple 系统音效素材。
