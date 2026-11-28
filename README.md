# Mosa

面向 macOS 的原生极速截屏与本地 AI 隐私打码工具，全部截屏、OCR 与本地推理均在本机完成。

## 核心特性

- **类 Snipaste 极速截屏与 Liquid Glass 悬浮工具栏**：全局快捷键触发多屏并行定格、窗口与辅助功能元素吸附、像素级放大镜与 Liquid Glass 悬浮工具栏，支持标注、马赛克/模糊、贴图（Pin）、复制与导出。
- **Apple Vision OCR**：基于 `RecognizeTextRequest` 提取文本并保留词级与行级精确包围盒，兼顾文字识别复制与打码区域反查定位。
- **多后端本地 AI 自定义 Prompt 打码**：
  - **快速通道毫秒级保底**：视觉检测（人脸、二维码/条码）、结构化规则（手机号、邮箱、证件号、银行卡、IP、API Key/Token）、`NLTagger` 离线命名实体识别（人名、机构、地名，国行设备可用）以及自定义关键词/正则。
  - **多引擎语义通道路由**：支持 **Apple Foundation Models**（macOS 26+ `@Generable` 结构化输出）、**内嵌 MLX 离线小模型**（基于 `mlx-swift-lm` 与 `MosaRedactionMLX` 模块，支持在设置页一键下载、切换与卸载 4-bit 量化模型，并支持镜像地址配置与空闲自动卸载）以及 **OpenAI 兼容本地/自托管端点**（预设 Ollama、LM Studio 与自定义端点，API Key 加密存储于系统 Keychain）。支持自动优先或手动指定后端，以及多套预设模板与临时自然语言指令即时重跑；模型仅返回行号与原文，由 Vision 词级坐标精准反查定位，杜绝坐标幻觉。
- **贴图与辅助编辑工作台**：支持截屏直接贴图置顶（Pin）；需要深度处理时可从悬浮工具栏一键转入辅助编辑工作台，共享同一文档实例与撤销历史，支持缩放画布、打码建议逐项勾选与悬停联动高亮、切换预设/修改 Prompt 重跑及 OCR 文本校对复制。
- **全原生 AppKit + Liquid Glass 设置体验**：菜单栏常驻（`LSUIElement`）、全屏遮罩、放大镜、矢量画布（Core Image Metal 渲染）及辅助窗口壳均由 AppKit 构建；设置窗口与权限引导采用 macOS 26+ 原生 `NavigationSplitView` 侧栏与 Liquid Glass 分组卡片设计。

## 系统要求

- **操作系统**：macOS 26.0 及以上
- **芯片架构**：Apple Silicon（`arm64`）
- **开发工具**：Xcode（支持 Swift 6 语言模式与严格并发检查）、[Tuist](https://tuist.io/)、Metal Toolchain（构建 `mlx-swift` 所需；若缺失可通过 `xcodebuild -downloadComponent MetalToolchain` 安装）

## 架构与设计文档

- [架构与模块设计总览](docs/architecture.md)：系统约束、Tuist 模块划分与依赖拓扑、坐标空间、并发模型、状态机及分阶段实施路线。
- [OCR 与本地 AI 打码管线](docs/redaction-pipeline.md)：Vision OCR、快速通道、`NLTagger` 实体识别、多后端语义引擎路由、坐标定位反查与降级矩阵。
- [UI 与交互设计规范](docs/ui-design.md)：Liquid Glass 视觉规范、截屏遮罩与悬浮工具栏、贴图、辅助编辑工作台与设置窗口设计。

## 本地开发与测试

本项目由 Tuist 管理工程结构与 `Tuist/Package.swift` 外部 SPM 依赖，仓库中默认不提交 `.xcodeproj`、`.xcworkspace` 与 `Tuist/.build`。本地与 CI 统一使用 ad-hoc 签名（`CODE_SIGN_IDENTITY = "-"`、`CODE_SIGNING_REQUIRED = NO`），无需配置开发者证书或 `DEVELOPMENT_TEAM` 即可完成本地编译、测试与打包。

### 常用 `just` 快捷命令

仓库根目录提供 `justfile` 封装常用开发流程：

- `just install`：解析并安装 `Tuist/Package.swift` 声明的外部 SPM 依赖（`tuist install`）
- `just setup`：一键拉取外部依赖并生成 `Mosa.xcworkspace`（`tuist install && tuist generate --no-open`）
- `just generate`：仅重新生成 `Mosa.xcworkspace`（不自动打开 Xcode）
- `just build` / `just build-release`：使用 ad-hoc 签名构建 Debug / Release 版本
- `just test`：生成工程并运行全部单元测试（含 60 秒单测超时限制）
- `just package [version] [output_dir]`：执行 Release 构建、校验签名与 `default.metallib` 资源并打包无证书 DMG、ZIP 与 `SHA256SUMS.txt`（默认版本 `0.1.0`，输出至 `dist/`）
- `just setup-local-sign` / `just package-local [version]`：在本机登录钥匙串初始化个人自签名证书并用其本地签名打包（仅存本机不入库，解决本地反复替换 `Mosa.app` 后录屏/辅助功能权限失效问题）
- `just clean`：清理生成工程、构建缓存与 `dist/` 产物

### 手动生成工程与运行单元测试

新克隆仓库或更新 `Tuist/Package.swift` 后，需在 `tuist generate --no-open` 之前先执行 `tuist install`（或直接运行 `just setup`）：

```bash
tuist install
tuist generate --no-open
```

若编译 `mlx-swift` 时提示缺少 Metal Toolchain，可执行以下命令下载安装：

```bash
xcodebuild -downloadComponent MetalToolchain
```

生成完成后可使用 `open Mosa.xcworkspace` 打开工程，或直接使用命令行运行单元测试（包含 `MosaCoreTests`、`MosaCanvasTests`、`MosaRedactionTests` 与 `MosaRedactionMLXTests`）：

```bash
xcodebuild test \
  -workspace Mosa.xcworkspace \
  -scheme Mosa \
  -destination 'platform=macOS,arch=arm64' \
  -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -maximum-test-execution-time-allowance 60 \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO
```

### 本地无证书打包

使用仓库自带脚本可生成面向 `arm64` 的 DMG 镜像、ZIP 压缩包与 SHA-256 校验文件，并自动校验 `Mosa.app` 仅包含 ad-hoc 签名及内置 MLX `default.metallib` 着色器库：

```bash
./scripts/package-dmg.sh --version <ver>
```

产物默认输出至 `dist/` 目录，包含：

- `dist/Mosa-<ver>-arm64.dmg`
- `dist/Mosa-<ver>-arm64.zip`
- `dist/SHA256SUMS.txt`

## 开源分发安装与首次运行说明

开源分发版采用 ad-hoc 签名（不含 Apple 开发者证书或公证）。

### 通过 Homebrew 安装（推荐）

正式版本发布后会自动同步至通用 Tap `Skyxim/homebrew-tap`（Cask）：

```bash
brew tap skyxim/tap
brew install --cask --no-quarantine mosa
```

后续更新：

```bash
brew upgrade --cask mosa
```

> Release 工作流（`.github/workflows/release.yml`）支持通过 `PROTON_PASS_PAT`（读取 `pass://Env/ci/HOMEBREW_TAP_TOKEN`）或仓库 Secret `HOMEBREW_TAP_TOKEN` 自动推送正式版 `Casks/mosa.rb` 更新；预发布标签（含 `-`，如 `v0.2.0-preview`）会自动标记为 Pre-release 且跳过覆写稳定版 Cask。

### 手动下载安装包

下载发布产物后，建议先校验完整性：

```bash
shasum -a 256 -c SHA256SUMS.txt
```

将 `Mosa.app` 拖入 `/Applications` 后，若首次启动遇到 macOS Gatekeeper 安全提示，可在终端执行以下命令解除隔离属性后重新打开：

```bash
xattr -cr /Applications/Mosa.app
```

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPLv3)** 协议开源，完整协议文本见 [LICENSE](LICENSE)。
