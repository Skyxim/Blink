# Blink

Blink 是一款开源的 macOS 截图工具。截取选区后，可以标注、提取文字、打码，也可以把截图贴在桌面上。

## 下载与安装

**系统要求：** macOS 26 或更新版本，Apple Silicon（arm64）。

- **DMG**：正式版将发布到 [GitHub Releases](https://github.com/Skyxim/Blink/releases)。下载 DMG 后，将 `Blink.app` 拖到「应用程序」。
- **Homebrew**：首个正式版同步到 [Skyxim Tap](https://github.com/Skyxim/homebrew-tap) 后，可运行 `brew install --cask skyxim/tap/blink`。

首次使用需授予屏幕录制权限。分发包未经过 Apple 公证，请从上面的官方渠道下载。发布页提供 `SHA256SUMS.txt`，可在下载目录运行 `shasum -a 256 -c SHA256SUMS.txt` 核对 DMG。

## 主要功能

- **截图与贴图**：快捷键启动截图，支持多屏、窗口吸附和像素级放大；可标注、复制、导出，或将截图置顶。
- **文字识别**：使用 Apple Vision 提取截图文字，可校对和复制识别结果。
- **隐私打码**：识别人脸、二维码和常见敏感文本，支持自定义规则。语义识别可选 Apple Foundation Models、本机 MLX 或 OpenAI 兼容服务。需要完全本机处理时，请选本机后端；已知限制：打码渲染失败时，复制或导出可能包含未打码内容。分享前请检查最终文件。

## 从源码构建

需要 Xcode、[Tuist](https://tuist.io/)、`just` 和 Metal Toolchain。若缺少 Metal Toolchain，运行 `xcodebuild -downloadComponent MetalToolchain`。

```bash
just setup
just build
```

## 许可证

[GNU GPL v3.0](LICENSE)
