# Mosa

面向 macOS 的原生极速截屏与本地 AI 隐私打码工具，全部截屏、OCR 与推理均在本机完成。

## 核心特性

- **类 Snipaste 极速截屏**：全局快捷键触发多屏并行定格、窗口与辅助功能元素吸附、像素级放大镜与轻量悬浮工具栏，支持标注、马赛克/模糊、贴图（Pin）、复制与导出。
- **Apple Vision OCR**：基于 `RecognizeTextRequest` 提取文本并保留词级与行级精确包围盒，兼顾文字识别复制与打码区域反查定位。
- **本地 AI 自定义 Prompt 一键打码**：
  - **快速通道保底**：视觉检测（人脸、二维码/条码）、结构化规则（手机号、邮箱、证件号、银行卡、IP、API Key/Token）与自定义关键词/正则毫秒级响应。
  - **语义通道增强**：基于 macOS 26+ Apple Foundation Models（`@Generable` 结构化输出），支持多套预设模板与临时自然语言指令即时重跑；模型仅返回行号与原文，由 Vision 词级坐标精准反查定位，杜绝坐标幻觉，并内置可用性检查与护栏触发降级策略。
- **按需辅助窗口**：日常截屏轻快无打扰；需要深度处理时可从悬浮工具栏一键转入辅助窗口，共享同一文档实例与撤销历史，支持打码建议逐项勾选、修改 Prompt 重跑与 OCR 文本校对复制。
- **全原生 AppKit + 局部 SwiftUI**：菜单栏常驻（`LSUIElement`）、全屏遮罩、放大镜、矢量画布（Core Image Metal 渲染）及辅助窗口壳均由 AppKit 构建；设置窗口、权限引导及低频表单侧栏采用 SwiftUI 经 `NSHostingController` 嵌入。

## 系统要求

- **操作系统**：macOS 26.0 及以上
- **芯片架构**：Apple Silicon（`arm64`）
- **开发工具**：Xcode（支持 Swift 6 语言模式与严格并发检查）、[Tuist](https://tuist.io/)

## 架构与设计文档

- [架构与模块设计总览](docs/architecture.md)：系统约束、Tuist 模块划分与依赖拓扑、坐标空间、并发模型、状态机及分阶段实施路线。
- [OCR 与本地 AI 打码管线](docs/redaction-pipeline.md)：Vision OCR、快速通道、Foundation Models 自定义 Prompt 语义引擎、坐标定位反查、降级矩阵与 MLX 扩展接口。

## 本地开发与测试

本项目由 Tuist 管理工程结构，仓库中默认不提交 `.xcodeproj` 与 `.xcworkspace` 等生成产物。本地默认使用 ad-hoc 签名（`CODE_SIGN_IDENTITY = "-"`、`CODE_SIGNING_REQUIRED = NO`），无需配置开发者证书或 `DEVELOPMENT_TEAM` 即可完成本地编译与测试。

### 生成工程

```bash
tuist generate --no-open
```

生成完成后可使用 `open Mosa.xcworkspace` 打开工程，或直接使用命令行构建与测试。

### 运行单元测试

```bash
xcodebuild test \
  -workspace Mosa.xcworkspace \
  -scheme Mosa \
  -destination 'platform=macOS,arch=arm64'
```

`Mosa` Scheme 默认包含 `MosaCoreTests`、`MosaCanvasTests` 与 `MosaRedactionTests` 三个测试目标。

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPLv3)** 协议开源，完整协议文本见 [LICENSE](LICENSE)。
