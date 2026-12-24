import AppKit
import BlinkCanvas
import BlinkCore
import BlinkRedaction
import SwiftUI

/// 工厂方法：将 SwiftUI 检查器侧栏封装在 `NSHostingController` 中返回，隔离 AppKit 窗口壳对 SwiftUI 的直接导入。
@MainActor
public func makeAssistantSidebarViewController(
    session: RedactionSessionModel,
    onFocusSuggestion: @escaping (RedactionSuggestion) -> Void
) -> NSViewController {
    let view = AssistantSidebarView(session: session, onFocusSuggestion: onFocusSuggestion)
    return NSHostingController(rootView: view)
}

private enum AssistantSidebarTab: String, CaseIterable {
    case privacy
    case ocr
}

/// 辅助窗口右侧原生通透检查器侧栏：顶部「隐私打码 / OCR 文本」双分段 + 12pt 圆角卡片 + 24×24pt 敏感类别徽章 + 画布悬停联动。
struct AssistantSidebarView: View {
    @Bindable var session: RedactionSessionModel
    let onFocusSuggestion: (RedactionSuggestion) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var sidebarTab: AssistantSidebarTab = .privacy
    @State private var showingSavePresetPopover = false
    @State private var newPresetName = ""
    @State private var copiedOCRFeedback = false

    var body: some View {
        VStack(spacing: 0) {
            // 顶部紧凑双模式分段切换（释放充裕纵向空间）
            Picker("", selection: $sidebarTab) {
                Text("隐私打码 (\(enabledSuggestionCount))").tag(AssistantSidebarTab.privacy)
                Text("OCR 文本").tag(AssistantSidebarTab.ocr)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)

            switch sidebarTab {
            case .privacy:
                privacyTabContent
            case .ocr:
                ocrTabContent
            }
        }
        .frame(minWidth: 320, idealWidth: 340, maxWidth: 420)
        .onAppear {
            session.refreshActiveEngineStatus()
        }
    }

    // MARK: - 分段 1：隐私打码

    private var privacyTabContent: some View {
        VStack(spacing: 12) {
            aiStrategyCard
            suggestionsListCard
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    // 卡片 A：AI 打码策略
    private var aiStrategyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(nsColor: BlinkColor.aiIndigo))
                Text("AI 打码策略")
                    .font(.system(size: 13, weight: .semibold))

                Spacer(minLength: 4)

                // 当前活动后端微胶囊
                Text(session.activeEngineDisplayName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        session.isSemanticEngineReady
                            ? Color(nsColor: BlinkColor.aiIndigo)
                            : Color(nsColor: BlinkColor.infoCalm)
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (session.isSemanticEngineReady
                            ? Color(nsColor: BlinkColor.aiIndigo)
                            : Color(nsColor: BlinkColor.infoCalm)
                        ).opacity(0.13),
                        in: Capsule()
                    )
                    .lineLimit(1)

                Button {
                    newPresetName = ""
                    showingSavePresetPopover = true
                } label: {
                    Image(systemName: "bookmark")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help("将当前指令另存为预设")
                .popover(isPresented: $showingSavePresetPopover, arrowEdge: .leading) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("保存当前策略为新预设")
                            .font(.system(size: 12.5, weight: .semibold))
                        TextField("预设名称", text: $newPresetName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 210)
                        HStack {
                            Spacer()
                            Button("取消") {
                                showingSavePresetPopover = false
                            }
                            .controlSize(.small)
                            Button("保存") {
                                if session.saveCurrentDirectiveAsPreset(name: newPresetName) != nil {
                                    showingSavePresetPopover = false
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(12)
                }
            }

            if session.usesConfiguredAPIBackend {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                        .padding(.top, 1)
                    Text("当前后端会将内容发送至所配置的 API，请自行甄别安全性")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.86))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: BlinkColor.warnAmberBackground))
                )
            }

            LabeledContent("预设") {
                Picker("预设", selection: $session.selectedPresetID) {
                    ForEach(session.presetStore.presets) { preset in
                        Text(preset.isBuiltIn ? preset.name : "\(preset.name)（自定义）")
                            .tag(Optional(preset.id))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .font(.system(size: 12))

            TextField(
                "补充临时要求，如：隐藏所有金额与内部代号",
                text: $session.customDirective,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .lineLimit(2...3)
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )

            HStack(spacing: 6) {
                Button {
                    session.runRedaction(skipFastChannel: true)
                } label: {
                    Label("重跑 AI", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(session.isRunningRedaction)

                Button("全量检测") {
                    session.runRedaction(skipFastChannel: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.isRunningRedaction)

                Spacer()

                if session.isRunningRedaction {
                    Button {
                        session.cancel()
                    } label: {
                        Label("停止", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .inspectorCardStyle(reduceTransparency: reduceTransparency)
    }

    // 卡片 B：打码建议清单（占满剩余高度）
    private var suggestionsListCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("打码建议")
                    .font(.system(size: 13, weight: .semibold))

                Text("\(enabledSuggestionCount)/\(session.suggestions.count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())

                Spacer()

                if !session.suggestions.isEmpty {
                    let allEnabled = enabledSuggestionCount == session.suggestions.count
                    Button(allEnabled ? "全不选" : "全选") {
                        session.setAllSuggestionsEnabled(!allEnabled)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.accentColor)
                    .disabled(session.isRunningRedaction)
                }
            }

            // 温和分级内联横幅区
            if session.isDeviceNotEligibleDegrade {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: BlinkColor.infoCalm))
                    Text("当前仅运行视觉、实体与规则快速通道；可在设置中启用内嵌 MLX 或 OpenAI 兼容端点")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: BlinkColor.infoCalmBackground))
                )
            }

            if !session.skippedLineIndices.isEmpty {
                let lineText = session.skippedLineIndices.map { "第 \($0 + 1) 行" }.joined(separator: "、")
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                    Text("安全策略跳过 \(lineText)，建议在画布手动框选打码")
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: BlinkColor.warnAmberBackground))
                )
            }

            if !session.degradeMessages.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(session.degradeMessages, id: \.self) { message in
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: BlinkColor.warnAmberBackground))
                )
            }

            if session.suggestions.isEmpty, session.unlocatedFindings.isEmpty {
                emptySuggestionsView
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(session.suggestions) { suggestion in
                            suggestionCardRow(suggestion)
                        }

                        if !session.unlocatedFindings.isEmpty {
                            unlocatedSection
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: .infinity)
            }

            // 固定高度底部状态栏：展示进度与耗时，避免进度出现/消失时导致上方建议列表上下跳动。
            HStack(spacing: 6) {
                if session.isRunningRedaction {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(session.stageMessage ?? " ")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(height: 16)
            .opacity((session.isRunningRedaction || !(session.stageMessage ?? "").isEmpty) ? 1 : 0)
        }
        .padding(12)
        .frame(maxHeight: .infinity)
        .inspectorCardStyle(reduceTransparency: reduceTransparency)
    }

    private var emptySuggestionsView: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(session.isRunningRedaction ? "正在分析截图内容…" : "暂无自动打码建议")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text("点击上方「全量检测」识别人脸、二维码、实体与敏感文本")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func suggestionCardRow(_ suggestion: RedactionSuggestion) -> some View {
        let isEnabled = session.isSuggestionEnabled(suggestion.id)
        let pendingConfirmation = isPendingConfirmation(suggestion, isEnabled: isEnabled)
        let currentStyle = session.styleForSuggestion(suggestion.id)
        let isHighlighted = session.document.highlightedSuggestionID == suggestion.id
        let badgeTint = categoryBadgeTint(for: suggestion)
        let sourceTint = sourceBadgeTint(for: suggestion.source)

        return HStack(alignment: .center, spacing: 10) {
            Toggle(
                "",
                isOn: Binding(
                    get: { isEnabled },
                    set: { _ in session.toggleSuggestion(suggestion.id) }
                )
            )
            .toggleStyle(.checkbox)
            .labelsHidden()

            // 24×24pt 彩色敏感类别徽章
            ZStack {
                RoundedRectangle(cornerRadius: BlinkRadius.badge, style: .continuous)
                    .fill(badgeTint.opacity(0.13))
                    .frame(width: 24, height: 24)
                Image(systemName: suggestion.category.symbolName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(badgeTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(suggestion.category.localizedDisplayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isEnabled ? .primary : .secondary)
                        .lineLimit(1)

                    if pendingConfirmation {
                        Text("待确认")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color(nsColor: BlinkColor.warnAmberBackground), in: Capsule())
                            .lineLimit(1)
                    }

                    Text(suggestion.source.localizedDisplayName)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(sourceTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(sourceTint.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }

                if let reason = suggestion.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(reason)
                }
            }

            Spacer(minLength: 4)

            Menu {
                ForEach(RedactionStyle.allDisplayCases, id: \.self) { style in
                    Button {
                        session.setSuggestionStyle(suggestion.id, style: style)
                    } label: {
                        if style == currentStyle {
                            Label(style.localizedDisplayName, systemImage: "checkmark")
                        } else {
                            Label(style.localizedDisplayName, systemImage: style.symbolName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: currentStyle.symbolName)
                        .font(.system(size: 10))
                    Text(shortStyleTitle(currentStyle))
                        .font(.system(size: 11))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .opacity(isEnabled ? 1.0 : (pendingConfirmation ? 0.86 : 0.62))
        .background(
            RoundedRectangle(cornerRadius: BlinkRadius.popover, style: .continuous)
                .fill(
                    isHighlighted
                        ? Color.orange.opacity(0.12)
                        : (isEnabled ? Color(nsColor: .windowBackgroundColor).opacity(0.65) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: BlinkRadius.popover, style: .continuous)
                .strokeBorder(
                    isHighlighted
                        ? Color.orange.opacity(0.85)
                        : Color.primary.opacity(isEnabled ? 0.08 : 0.12),
                    style: StrokeStyle(lineWidth: isHighlighted ? 1.2 : 0.5, dash: isEnabled || isHighlighted ? [] : [3, 2])
                )
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            session.setHighlightedSuggestion(hovering ? suggestion.id : nil)
        }
        .onTapGesture {
            onFocusSuggestion(suggestion)
        }
    }

    private var unlocatedSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("未能自动定位的 AI 提示（\(session.unlocatedFindings.count) 条，请手动打码）", systemImage: "questionmark.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(nsColor: BlinkColor.warnAmber))
                .padding(.top, 6)

            ForEach(Array(session.unlocatedFindings.enumerated()), id: \.offset) { _, finding in
                VStack(alignment: .leading, spacing: 2) {
                    Text("第 \(finding.lineIndex + 1) 行 · \(finding.category.localizedDisplayName)：\(finding.exactText)")
                        .font(.system(size: 11.5))
                        .lineLimit(2)
                    if !finding.reason.isEmpty {
                        Text(finding.reason)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: BlinkColor.warnAmberBackground))
                )
            }
        }
    }

    // MARK: - 分段 2：OCR 文本（全高卡片）

    private var ocrTabContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(ocrStatsSummary)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                if session.isRunningOCR {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        session.runOCR()
                    } label: {
                        Label("重新识别", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    BlinkExportHelper.copyTextToPasteboard(session.selectedOCRText)
                    copiedOCRFeedback = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedOCRFeedback = false
                    }
                } label: {
                    Label(
                        copiedOCRFeedback ? "已复制" : "复制所选（\(session.selectedOCRBlockIDs.count)）",
                        systemImage: copiedOCRFeedback ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(copiedOCRFeedback ? Color(nsColor: BlinkColor.readyGreen) : .accentColor)
                .disabled(session.selectedOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !session.ocrBlocks.isEmpty {
                HStack(spacing: 6) {
                    Button("全选") {
                        session.selectAllOCRBlocks()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.accentColor)

                    Button("清空") {
                        session.deselectAllOCRBlocks()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.accentColor)

                    Spacer()

                    Text("点击块可切换是否复制")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            if session.ocrBlocks.isEmpty, !session.isRunningOCR {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "doc.text.viewfinder")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("尚未提取截图文字")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Button("提取截图文字") {
                        session.runOCR()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(session.ocrBlocks) { block in
                            Button {
                                session.toggleOCRBlock(block.id)
                            } label: {
                                HStack(alignment: .top, spacing: 7) {
                                    Image(
                                        systemName: session.isOCRBlockSelected(block.id)
                                            ? "checkmark.square.fill"
                                            : "square"
                                    )
                                    .font(.system(size: 13))
                                    .foregroundStyle(
                                        session.isOCRBlockSelected(block.id)
                                            ? Color.accentColor
                                            : Color.secondary
                                    )
                                    .padding(.top, 1)

                                    Text(block.text)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                                        .fill(
                                            session.isOCRBlockSelected(block.id)
                                                ? Color.accentColor.opacity(0.08)
                                                : Color.primary.opacity(0.035)
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: BlinkRadius.control, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                )
                .frame(maxHeight: .infinity)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity)
        .inspectorCardStyle(reduceTransparency: reduceTransparency)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    // MARK: - 展示辅助

    private var enabledSuggestionCount: Int {
        session.suggestions.filter { session.isSuggestionEnabled($0.id) }.count
    }

    private var ocrStatsSummary: String {
        let total = session.ocrBlocks.count
        let selected = session.selectedOCRBlockIDs.count
        let chars = session.selectedOCRText.trimmingCharacters(in: .whitespacesAndNewlines).count
        return "\(total) 块 · 已选 \(selected) · \(chars) 字"
    }

    private func categoryBadgeTint(for suggestion: RedactionSuggestion) -> Color {
        if suggestion.category.sensitivityLevel == .high {
            return Color(nsColor: BlinkColor.dangerRed)
        }
        if suggestion.source.isSemantic {
            return Color(nsColor: BlinkColor.aiIndigo)
        }
        return Color(nsColor: BlinkColor.infoCalm)
    }

    private func sourceBadgeTint(for source: DetectionSource) -> Color {
        if source.isSemantic {
            return Color(nsColor: BlinkColor.aiIndigo)
        }
        if source.isVisual {
            return .teal
        }
        return Color(nsColor: BlinkColor.infoCalm)
    }

    private func shortStyleTitle(_ style: RedactionStyle) -> String {
        switch style {
        case .pixelate: "马赛克"
        case .gaussianBlur: "模糊"
        case .solidBlock: "纯色"
        }
    }

    /// 语义引擎产出的低置信度或面积保护软建议默认未勾选，展示克制琥珀色「待确认」微徽章。
    private func isPendingConfirmation(_ suggestion: RedactionSuggestion, isEnabled: Bool) -> Bool {
        guard !isEnabled, suggestion.source.isSemantic, let reason = suggestion.reason else {
            return false
        }
        return reason.contains("待确认") || reason.contains("置信度") || reason.contains("%")
    }
}

private extension View {
    func inspectorCardStyle(reduceTransparency: Bool) -> some View {
        background(
            RoundedRectangle(cornerRadius: BlinkRadius.cardMedium, style: .continuous)
                .fill(
                    reduceTransparency
                        ? Color(nsColor: .controlBackgroundColor)
                        : Color(nsColor: BlinkColor.cardSurface)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: BlinkRadius.cardMedium, style: .continuous)
                .strokeBorder(
                    reduceTransparency
                        ? Color(nsColor: .separatorColor)
                        : Color(nsColor: BlinkColor.cardBorder),
                    lineWidth: reduceTransparency ? 1.0 : 0.5
                )
        )
    }
}
