import Foundation
import BlinkCore
import NaturalLanguage

/// 基于 macOS 内置 `NaturalLanguage.NLTagger` 的零下载、毫秒级命名实体识别（NER）检测器。
/// 在快速通道内识别中文与英文人名、组织机构与地名，并过滤单字误报及常见 UI/代码停用词。
public struct NaturalLanguageNERDetector: Sendable {
    public static let ruleID = "nl.ner"

    /// 常见界面控件标签、系统术语与代码关键字停用词（统一小写匹配），减少误打码。
    private static let uiStopwords: Set<String> = [
        // 中文常见 UI 与日常非敏感词
        "设置", "偏好设置", "通用", "权限", "保存", "取消", "确定", "确认", "完成",
        "复制", "粘贴", "剪切", "撤销", "重做", "删除", "编辑", "文件", "视图",
        "窗口", "帮助", "搜索", "关闭", "打开", "新建", "导出", "导入", "返回",
        "下一步", "上一步", "菜单", "工具栏", "侧栏", "状态", "提示", "警告",
        "错误", "成功", "失败", "详情", "信息", "列表", "历史", "记录", "项目",
        "普通", "默认", "自动", "手动", "系统", "今天", "昨天", "明天", "上午",
        "下午", "晚上", "时间", "日期", "版本", "更新", "重启", "退出", "截图",
        "打码", "贴图", "文字", "识别", "预览", "模式", "样式", "预设", "规则",
        // 英文常见 UI、系统与开发术语
        "settings", "preferences", "general", "privacy", "security", "system",
        "cancel", "ok", "okay", "done", "save", "copy", "paste", "cut", "undo",
        "redo", "delete", "remove", "edit", "file", "view", "window", "help",
        "search", "close", "open", "new", "export", "import", "back", "next",
        "home", "profile", "account", "dashboard", "menu", "toolbar", "sidebar",
        "tab", "button", "submit", "login", "logout", "signin", "signup",
        "status", "normal", "default", "auto", "manual", "none", "true", "false",
        "null", "nil", "error", "warning", "info", "debug", "success", "failed",
        "hello", "world", "hello world", "project", "project status", "test",
        "sample", "example", "demo", "macos", "ios", "swift", "xcode", "json",
        "http", "https", "api", "url", "uri", "token", "key", "string", "int",
        "bool", "void", "class", "struct", "enum", "func", "return", "public",
        "private", "internal", "static", "async", "await", "blink",
    ]

    public init() {}

    /// 对 OCR 文本行执行 `NLTagger(.nameType)` 实体识别并转换为 `RuleMatch`；
    /// 传入 `sceneGraph` 时自动过滤表格表头与 KV 左侧键名标签上的误报。
    public func detect(
        in lines: [OCRLine],
        config: RedactionConfig,
        sceneGraph: ScreenSceneGraph? = nil
    ) -> [RuleMatch] {
        guard config.enableNaturalLanguageNER,
              config.detectPersonNames || config.detectAddresses || config.detectOrganizations,
              !lines.isEmpty
        else {
            return []
        }

        let tagger = NLTagger(tagSchemes: [.nameType])
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        var matches: [RuleMatch] = []

        for line in lines {
            let text = line.text
            guard text.count >= 2 else { continue }

            tagger.string = text
            let fullRange = text.startIndex ..< text.endIndex
            applyLanguageFallbackIfNeeded(tagger: tagger, text: text, range: fullRange)

            tagger.enumerateTags(
                in: fullRange,
                unit: .word,
                scheme: .nameType,
                options: options
            ) { tag, tokenRange in
                guard let tag, let mapped = mapTag(tag) else {
                    return true
                }
                switch mapped.category {
                case .personName where !config.detectPersonNames:
                    return true
                case .address where !config.detectAddresses:
                    return true
                case .organization where !config.detectOrganizations:
                    return true
                default:
                    break
                }
                guard let cleanedRange = trimmedRange(tokenRange, in: text) else {
                    return true
                }
                let candidate = String(text[cleanedRange])
                guard Self.passesBasicCandidateFilter(candidate, category: mapped.category) else {
                    return true
                }

                // 地理三级分级：国家/州/省/城市默认不打码，POI 仅作待确认建议，细粒度住址才默认启用。
                var isEnabled = true
                var reason = mapped.reason
                if mapped.category == .address {
                    switch GeoGranularityClassifier.classify(candidate, in: text) {
                    case .macroRegion:
                        return true
                    case .poi:
                        isEnabled = false
                        reason = "自然语言识别：疑似地点（待确认）"
                    case .fineAddress:
                        isEnabled = true
                    }
                } else if mapped.category == .organization {
                    if PublicEntityGuard.isPublicBrandOrOrganization(candidate)
                        || GeoGranularityClassifier.isPureMacroRegion(candidate)
                    {
                        return true
                    }
                } else if mapped.category == .personName {
                    if PublicEntityGuard.isPublicBrandOrOrganization(candidate)
                        || GeoGranularityClassifier.isPureMacroRegion(candidate)
                        || FieldLabelLexicon.isKnownFieldLabel(candidate)
                    {
                        return true
                    }
                }

                matches.append(
                    RuleMatch(
                        ruleID: Self.ruleID,
                        category: mapped.category,
                        source: .rule(ruleID: Self.ruleID),
                        style: config.resolvedStyle(for: mapped.category),
                        reason: reason,
                        isEnabled: isEnabled,
                        spans: [LineSpan(lineIndex: line.index, range: cleanedRange)],
                        matchedText: candidate
                    )
                )
                return true
            }
        }

        if let sceneGraph {
            return StructuredFastMatcher.filterProtectedLabelMatches(matches, in: sceneGraph, ocrLines: lines)
        }
        return matches
    }

    private func mapTag(_ tag: NLTag) -> (category: SensitiveCategory, reason: String)? {
        switch tag {
        case .personalName:
            return (.personName, "自然语言识别：人名")
        case .organizationName:
            return (.organization, "自然语言识别：组织机构")
        case .placeName:
            return (.address, "自然语言识别：地名地址")
        default:
            return nil
        }
    }

    /// 短 OCR 文本行容易被 `NLTagger` 误判为不支持 `.nameType` 的语种（如将短英文误判为荷兰语 `nl`），
    /// 此时按字符脚本显式回退至简体中文或英文以确保 NER 正常工作。
    private func applyLanguageFallbackIfNeeded(
        tagger: NLTagger,
        text: String,
        range: Range<String.Index>
    ) {
        let containsCJK = text.unicodeScalars.contains { scalar in
            (0x4E00 ... 0x9FFF).contains(scalar.value)
                || (0x3400 ... 0x4DBF).contains(scalar.value)
                || (0xF900 ... 0xFAFF).contains(scalar.value)
        }
        let containsKanaOrHangul = text.unicodeScalars.contains { scalar in
            (0x3040 ... 0x30FF).contains(scalar.value)
                || (0xAC00 ... 0xD7AF).contains(scalar.value)
        }
        let dominant = tagger.dominantLanguage
        if containsCJK, !containsKanaOrHangul {
            if dominant != .simplifiedChinese {
                tagger.setLanguage(.simplifiedChinese, range: range)
            }
            return
        }
        if let dominant,
           NLTagger.availableTagSchemes(for: .word, language: dominant).contains(.nameType)
        {
            return
        }
        tagger.setLanguage(containsCJK ? .simplifiedChinese : .english, range: range)
    }

    private func trimmedRange(_ range: Range<String.Index>, in text: String) -> Range<String.Index>? {
        var lower = min(max(range.lowerBound, text.startIndex), text.endIndex)
        var upper = min(max(range.upperBound, text.startIndex), text.endIndex)
        guard lower < upper else { return nil }
        while lower > text.startIndex, lower.samePosition(in: text) == nil {
            lower = text.unicodeScalars.index(before: lower)
        }
        while upper < text.endIndex, upper.samePosition(in: text) == nil {
            upper = text.unicodeScalars.index(after: upper)
        }
        guard lower < upper else { return nil }

        let trimSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        while lower < upper, isScalarSetMatch(text[lower], set: trimSet) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if isScalarSetMatch(text[prev], set: trimSet) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? (lower ..< upper) : nil
    }

    private func isScalarSetMatch(_ character: Character, set: CharacterSet) -> Bool {
        character.unicodeScalars.allSatisfy { set.contains($0) }
    }

    /// 供 `RuleProjection` 与独立 NER 共用的基础停用词、代码符号与短词过滤逻辑。
    public static func passesBasicCandidateFilter(
        _ candidate: String,
        category: SensitiveCategory = .personName
    ) -> Bool {
        // 1. 过滤单字误报。
        guard candidate.count >= 2 else { return false }

        // 2. 过滤常见 UI / 系统停用词。
        let lower = candidate.lowercased()
        if Self.uiStopwords.contains(lower) {
            return false
        }

        // 3. 过滤纯数字、符号或不含任何字母/汉字的片段。
        let hasLetter = candidate.contains { $0.isLetter }
        guard hasLetter else { return false }

        // 4. 过滤明显的 URL、路径、邮箱与代码标识符（如 snake_case / camelCase 单词）。
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || candidate.contains("://") {
            return false
        }
        if candidate.contains("@") || candidate.contains("/") || candidate.contains("\\") || candidate.contains("_") {
            return false
        }

        let isAllASCII = candidate.allSatisfy(\.isASCII)
        if isAllASCII {
            // 纯 ASCII 极短词（如 "OK", "ID"）容易误报。
            guard candidate.count >= 3 else { return false }

            // 若无空格且出现内部驼峰（如 `RedactionPipeline`），大概率是代码符号而非真实人名/组织。
            if !candidate.contains(" "), looksLikeCodeIdentifierStatic(candidate) {
                return false
            }

            // 如果拆分后的所有词都在停用词表中（如 "Hello World"、"Project Status"），直接跳过。
            let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if !words.isEmpty, words.allSatisfy({ Self.uiStopwords.contains($0) }) {
                return false
            }
        } else {
            // 中文/多语言短语中若包含常见标签后缀如“状态”“设置”且长度仅 2 字，跳过。
            if candidate.count == 2, category == .organization || category == .address {
                if candidate.hasSuffix("设置") || candidate.hasSuffix("状态") || candidate.hasSuffix("提示") {
                    return false
                }
            }
        }

        return true
    }

    private static func looksLikeCodeIdentifierStatic(_ token: String) -> Bool {
        var sawLower = false
        for (index, ch) in token.enumerated() {
            if ch.isLowercase {
                sawLower = true
            } else if ch.isUppercase, index > 0, sawLower {
                if token.hasPrefix("Mc") || token.hasPrefix("Mac") {
                    return false
                }
                return true
            }
        }
        return false
    }

    private func shouldAcceptCandidate(_ candidate: String, category: SensitiveCategory) -> Bool {
        Self.passesBasicCandidateFilter(candidate, category: category)
    }

    private func looksLikeCodeIdentifier(_ token: String) -> Bool {
        var sawLower = false
        for (index, ch) in token.enumerated() {
            if ch.isLowercase {
                sawLower = true
            } else if ch.isUppercase, index > 0, sawLower {
                // 常见合法姓氏前缀如 McDonald / MacArthur 放行。
                if token.hasPrefix("Mc") || token.hasPrefix("Mac") {
                    return false
                }
                return true
            }
        }
        return false
    }
}
