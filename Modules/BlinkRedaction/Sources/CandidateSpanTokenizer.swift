import CoreGraphics
import Foundation
import BlinkCore
import NaturalLanguage

/// 细粒度候选片段结果（绑定所属 `OCRLine` 的精确字符区间与预计算像素区域）。
public struct TokenizedCandidateSpan: Sendable, Hashable {
    public let surfaceText: String
    public let range: Range<String.Index>
    public let resolvedRegions: [PixelRect]
    public let defaultFastEnabled: Bool

    public init(
        surfaceText: String,
        range: Range<String.Index>,
        resolvedRegions: [PixelRect],
        defaultFastEnabled: Bool
    ) {
        self.surfaceText = surfaceText
        self.range = range
        self.resolvedRegions = resolvedRegions
        self.defaultFastEnabled = defaultFastEnabled
    }
}

/// 基于 `NLTokenizer` 与标点/专名凝聚规则的细粒度候选节点切分器。
/// 负责将 OCR 文本行拆分为确定性的候选片段 `N0..Nk` 并预先计算整图 `PixelRect`，
/// 从而让语义模型仅输出节点 ID 即可实现行内词级精准打码。
public enum CandidateSpanTokenizer {
    /// 常见中英文停用词/功能词集合（在无自定义指令时仅作为只读上下文保留，不生成候选节点）。
    public static let defaultStopWords: Set<String> = [
        // 中文高频虚词、代词、助词与常见口语连接词
        "的", "了", "在", "是", "我", "你", "他", "她", "它", "们", "把", "被", "给", "请",
        "收到", "明天", "今天", "昨天", "这个", "那个", "这些", "那些", "以及", "和", "与", "或",
        "按", "对", "从", "到", "为", "就", "也", "都", "很", "将", "别", "不要", "可以", "一下",
        "已经", "正在", "一个", "没有", "不是", "如果", "因为", "所以", "但是", "然后", "需要",
        "确定", "取消", "保存", "关闭", "打开", "编辑", "删除", "查看", "设置", "返回", "搜索",
        "发送", "复制", "粘贴", "更多", "全部", "默认", "当前", "已", "未", "有", "无",
        // 英文高频功能词
        "the", "a", "an", "is", "are", "was", "were", "be", "been", "to", "of", "in", "on",
        "for", "and", "or", "with", "from", "at", "by", "as", "it", "this", "that", "not",
        "please", "ok", "yes", "no", "cancel", "save", "edit", "close", "open",
    ]

    /// 常见中英文量词/单位后缀，允许与前方数字凝聚为单一候选（如 `86.5 万`、`52,400 元`）。
    private static let numericUnitSuffixes: Set<String> = [
        "万", "亿", "千", "百", "元", "块", "美金", "美元", "港币", "欧元", "日元",
        "rmb", "cny", "usd", "hkd", "eur", "gbp", "k", "m", "b", "w", "%", "号", "栋", "室", "楼",
    ]

    /// 终端命令内置词集合（静态缓存，避免热路径重复构造 Set）。
    private static let shellBuiltins: Set<String> = [
        "$", "#", ">", "ssh", "scp", "curl", "wget", "export", "set", "env",
        "git", "docker", "kubectl", "sudo", "cd", "ls", "cat", "grep", "echo",
        "-i", "-p", "-h", "-u", "-f", "-x", "-v", "-o", "--header",
    ]

    /// 金额与数字允许附带的符号与量词字符集合（静态缓存）。
    private static let numericAllowedSymbols: Set<Character> = [
        "¥", "￥", "$", "€", "£", ",", ".", "+", "-", "%",
        "万", "亿", "千", "百", "元", "块", "k", "K", "m", "M", "w", "W",
    ]

    /// 强标点与结构分隔字符（用于先切出自然短语块，同时保留域名/金额/路径内部字符）。
    private static let hardSeparators: Set<Character> = [
        ",", "，", "。", "；", ";", "、", "|", "(", ")", "（", "）",
        "[", "]", "【", "】", "<", ">", "\"", "'", "“", "”", "‘", "’",
        "!", "！", "?", "？", "\t", "\n", "\r",
    ]

    /// 线程安全的 `NLTokenizer` 复用池，避免每次构图重复初始化底层 CoreFoundation/ICU 分词器。
    private final class TokenizerPool: @unchecked Sendable {
        private let lock = NSLock()
        private var available: [NLTokenizer] = []

        func withTokenizer<R>(_ body: (NLTokenizer) -> R) -> R {
            let tokenizer: NLTokenizer = lock.withLock {
                if let cached = available.popLast() {
                    return cached
                }
                return NLTokenizer(unit: .word)
            }
            defer {
                tokenizer.string = nil
                lock.withLock {
                    if available.count < 8 {
                        available.append(tokenizer)
                    }
                }
            }
            return body(tokenizer)
        }
    }

    private static let sharedPool = TokenizerPool()

    /// 对单条 `OCRLine` 执行细粒度候选切分。
    /// - Parameters:
    ///   - line: 原始 OCR 行（含词级 `pixelRects(for:)` 能力）。
    ///   - restrictionRange: 可选子区间（如内联 KV 行仅切分分隔符右侧的 Value 区间）。
    ///   - maskedOutRanges: 已被高敏规则替换为 `⟦Rn⟧` 的原文字符区间（绝不生成候选节点）。
    ///   - fastMatchedRanges: 阶段一快速通道（规则/NER）命中的字符区间，用于标记 `defaultFastEnabled`。
    ///   - structuralContext: 该行所在的结构上下文。
    ///   - hasCustomDirective: 是否存在用户临时指令（存在时放宽停用词过滤）。
    ///   - sharedTokenizer: 可选外部复用的 `NLTokenizer` 实例，避免高频重复初始化开销。
    public static func tokenize(
        line: OCRLine,
        restrictionRange: Range<String.Index>? = nil,
        maskedOutRanges: [Range<String.Index>] = [],
        fastMatchedRanges: [Range<String.Index>] = [],
        structuralContext: NodeStructuralContext,
        hasCustomDirective: Bool = false,
        sharedTokenizer: NLTokenizer? = nil
    ) -> [TokenizedCandidateSpan] {
        let text = line.text
        guard !text.isEmpty else { return [] }

        let effectiveRange = restrictionRange ?? (text.startIndex ..< text.endIndex)
        guard !effectiveRange.isEmpty,
              effectiveRange.lowerBound >= text.startIndex,
              effectiveRange.upperBound <= text.endIndex
        else {
            return []
        }

        // 1. 先剔除已被高敏占位替换的 `⟦Rn⟧` 区间，得到剩余可切分片段。
        let unmaskedSlices = subtractRanges(maskedOutRanges, from: effectiveRange)
        guard !unmaskedSlices.isEmpty else { return [] }

        // 2. 原子直通场景：表格数据单元格、群聊发言人昵称、短 KV 值直接整体作为单个候选节点。
        if shouldPassThroughAtomically(
            in: text,
            unmaskedSlices: unmaskedSlices,
            structuralContext: structuralContext
        ), let onlySlice = unmaskedSlices.first,
            let trimmedRange = trimRange(onlySlice, in: text)
        {
            let surface = String(text[trimmedRange])
            if isMeaningfulCandidate(surface, hasCustomDirective: true) {
                let regions = line.pixelRects(for: trimmedRange).filter { !$0.isEmpty }
                if !regions.isEmpty {
                    return [
                        TokenizedCandidateSpan(
                            surfaceText: surface,
                            range: trimmedRange,
                            resolvedRegions: regions,
                            defaultFastEnabled: overlapsAny(trimmedRange, with: fastMatchedRanges)
                        ),
                    ]
                }
            }
            return []
        }

        // 3. 常规长句 / 气泡正文 / 终端命令：标点分片 + 复用 NLTokenizer 切词 + 实词短语凝聚。
        var rawRanges: [Range<String.Index>] = []
        let extractAll: (NLTokenizer?) -> Void = { tokenizer in
            for slice in unmaskedSlices {
                let clauseRanges = splitByHardSeparators(slice, in: text)
                for clause in clauseRanges {
                    let extracted = extractCandidateRanges(
                        in: text,
                        clauseRange: clause,
                        structuralContext: structuralContext,
                        hasCustomDirective: hasCustomDirective,
                        tokenizer: tokenizer
                    )
                    rawRanges.append(contentsOf: extracted)
                }
            }
        }

        if let sharedTokenizer {
            extractAll(sharedTokenizer)
        } else if case .terminalOrCode = structuralContext {
            extractAll(nil)
        } else {
            sharedPool.withTokenizer { pooled in
                extractAll(pooled)
            }
        }

        // 4. 构造确定性候选并预计算整图词级 `PixelRect`。
        var spans: [TokenizedCandidateSpan] = []
        spans.reserveCapacity(rawRanges.count)
        for range in rawRanges {
            guard let trimmed = trimRange(range, in: text) else { continue }
            let surface = String(text[trimmed])
            guard isMeaningfulCandidate(surface, hasCustomDirective: hasCustomDirective) else { continue }
            let regions = line.pixelRects(for: trimmed).filter { !$0.isEmpty }
            guard !regions.isEmpty else { continue }
            spans.append(
                TokenizedCandidateSpan(
                    surfaceText: surface,
                    range: trimmed,
                    resolvedRegions: regions,
                    defaultFastEnabled: overlapsAny(trimmed, with: fastMatchedRanges)
                )
            )
        }

        return spans
    }

    /// 将已高敏脱敏的 `maskedText` 与当前行的候选节点渲染为内联 `{Ni:文本}` 紧凑格式。
    public static func renderInlineMarkedText(
        maskedText: String,
        nodeIDs: [CandidateNodeID],
        candidatesByID: [CandidateNodeID: RedactionCandidateNode]
    ) -> String {
        guard !nodeIDs.isEmpty, !maskedText.isEmpty else {
            return maskedText
        }

        var result = ""
        result.reserveCapacity(maskedText.count + nodeIDs.count * 6)
        var cursor = maskedText.startIndex

        for nodeID in nodeIDs {
            guard let node = candidatesByID[nodeID], !node.surfaceText.isEmpty else { continue }
            guard cursor < maskedText.endIndex else { break }

            if let match = maskedText.range(of: node.surfaceText, range: cursor ..< maskedText.endIndex) {
                result.append(contentsOf: maskedText[cursor ..< match.lowerBound])
                result.append("{\(nodeID.rawValue):\(node.surfaceText)}")
                cursor = match.upperBound
            }
        }

        if cursor < maskedText.endIndex {
            result.append(contentsOf: maskedText[cursor ..< maskedText.endIndex])
        }
        return result
    }

    // MARK: - 内部切分与凝聚逻辑

    private static func shouldPassThroughAtomically(
        in text: String,
        unmaskedSlices: [Range<String.Index>],
        structuralContext: NodeStructuralContext
    ) -> Bool {
        guard unmaskedSlices.count == 1, let onlySlice = unmaskedSlices.first else {
            return false
        }
        guard let trimmed = trimRange(onlySlice, in: text) else {
            return false
        }
        let surface = String(text[trimmed])

        switch structuralContext {
        case .tableCell:
            return true
        case let .chat(_, isSenderName, _):
            return isSenderName
        case .keyValue:
            let hasClausePunctuation = surface.contains { $0 == "," || $0 == "，" || $0 == ";" || $0 == "；" || $0 == "。" }
            return surface.count <= 24 && !hasClausePunctuation
        case let .plain(tier):
            // 短标题行直接整段直通，避免把群名或文档标题切碎。
            if tier == .title, surface.count <= 28, !surface.contains("，"), !surface.contains("。") {
                return true
            }
            return false
        case .terminalOrCode, .visual:
            return false
        }
    }

    private static func extractCandidateRanges(
        in text: String,
        clauseRange: Range<String.Index>,
        structuralContext: NodeStructuralContext,
        hasCustomDirective: Bool,
        tokenizer: NLTokenizer?
    ) -> [Range<String.Index>] {
        guard let trimmedClause = trimRange(clauseRange, in: text) else { return [] }
        let clauseStr = String(text[trimmedClause])

        // 终端或代码行优先按空白与 `=` 切分，保留完整主机名、路径、邮箱与命令行参数。
        if case .terminalOrCode = structuralContext {
            return tokenizeTerminalClause(in: text, range: trimmedClause, hasCustomDirective: hasCustomDirective)
        }

        // 若整个短语是连续的 ASCII 标识符/主机名/邮箱/金额，直接作为一个整体保留。
        if isCohesiveIdentifierOrAmount(clauseStr) {
            return [trimmedClause]
        }

        // 先按空白拆为分段，再对含中文或混合文本的分段使用 NLTokenizer 切词与凝聚。
        let spaceChunks = splitByWhitespace(trimmedClause, in: text)
        var rawTokens: [(range: Range<String.Index>, isStop: Bool, isNumeric: Bool, isUnit: Bool, isASCIIWord: Bool)] = []
        rawTokens.reserveCapacity(spaceChunks.count * 2)

        for chunk in spaceChunks {
            let chunkStr = String(text[chunk])
            let chunkIsASCII = chunkStr.allSatisfy(\.isASCII)
            if chunkIsASCII || isCohesiveIdentifierOrAmount(chunkStr) {
                let lower = chunkStr.lowercased()
                let isStop = !hasCustomDirective && defaultStopWords.contains(lower)
                rawTokens.append((
                    range: chunk,
                    isStop: isStop,
                    isNumeric: looksNumericOrCurrency(chunkStr),
                    isUnit: numericUnitSuffixes.contains(lower),
                    isASCIIWord: chunkIsASCII
                ))
                continue
            }

            // 对单个非空白非 ASCII 分段执行 NLTokenizer 切词：
            // 1. 显式指定中文语言跳过隐式语种识别开销；
            // 2. 通过 UTF-8 字节偏移 O(1) 映射回原文并严格对齐到 Character 边界，
            //    彻底避免国旗 Emoji（🇨🇳）或 NFD 组合字符被 NLTokenizer 切成重叠/非对齐子区间导致索引越界崩溃。
            var subRanges: [Range<String.Index>] = []
            if let tokenizer {
                tokenizer.string = chunkStr
                if containsCJK(chunkStr) {
                    tokenizer.setLanguage(.simplifiedChinese)
                }
                let chunkUTF8 = chunkStr.utf8
                let textUTF8 = text.utf8
                tokenizer.enumerateTokens(in: chunkStr.startIndex ..< chunkStr.endIndex) { subRange, _ in
                    let startUTF8Offset = chunkUTF8.distance(from: chunkStr.startIndex, to: subRange.lowerBound)
                    let endUTF8Offset = chunkUTF8.distance(from: chunkStr.startIndex, to: subRange.upperBound)
                    guard startUTF8Offset >= 0,
                          endUTF8Offset > startUTF8Offset,
                          let rawStart = textUTF8.index(chunk.lowerBound, offsetBy: startUTF8Offset, limitedBy: chunk.upperBound),
                          let rawEnd = textUTF8.index(chunk.lowerBound, offsetBy: endUTF8Offset, limitedBy: chunk.upperBound),
                          let aligned = alignRangeToCharacters(rawStart ..< rawEnd, in: text, bounds: chunk)
                    else {
                        return true
                    }

                    // 保证输出子区间严格单调不重叠（NLTokenizer 对国旗 Emoji 等会吐出重叠的第二个区域指示符）。
                    if let last = subRanges.last, aligned.lowerBound < last.upperBound {
                        if aligned.upperBound > last.upperBound {
                            subRanges[subRanges.count - 1] = last.lowerBound ..< aligned.upperBound
                        }
                        return true
                    }
                    subRanges.append(aligned)
                    return true
                }
            }

            if subRanges.isEmpty {
                subRanges = [chunk]
            }

            // 将紧贴数字前方的货币符号（如 `¥`、`$`、`€`）并回首词元。
            var adjustedSubRanges: [Range<String.Index>] = []
            for r in subRanges {
                var start = r.lowerBound
                let lowerFloor = adjustedSubRanges.last?.upperBound ?? chunk.lowerBound
                if start > lowerFloor {
                    let prev = text.index(before: start)
                    let prevChar = text[prev]
                    if prevChar == "¥" || prevChar == "￥" || prevChar == "$" || prevChar == "€" || prevChar == "£" {
                        start = prev
                    }
                }
                // 将紧跟小数点/百分号/连接符的数字或专名合并。
                if let last = adjustedSubRanges.last {
                    if start < last.upperBound {
                        if r.upperBound > last.upperBound {
                            adjustedSubRanges[adjustedSubRanges.count - 1] = last.lowerBound ..< r.upperBound
                        }
                        continue
                    }
                    let between = text[last.upperBound ..< start]
                    let isConnector = between == "." || between == "-" || between == "_" || between == "@" || between == "/" || between == ","
                    if isConnector {
                        adjustedSubRanges[adjustedSubRanges.count - 1] = last.lowerBound ..< r.upperBound
                        continue
                    }
                }
                if start < r.upperBound {
                    adjustedSubRanges.append(start ..< r.upperBound)
                }
            }

            for r in adjustedSubRanges {
                let tokenText = String(text[r])
                let lower = tokenText.lowercased()
                let isStop = !hasCustomDirective && defaultStopWords.contains(lower)
                rawTokens.append((
                    range: r,
                    isStop: isStop,
                    isNumeric: looksNumericOrCurrency(tokenText),
                    isUnit: numericUnitSuffixes.contains(lower),
                    isASCIIWord: tokenText.allSatisfy(\.isASCII)
                ))
            }
        }

        // 凝聚相邻实词短语（数字 + 单位、连续非停用实词）。
        var coalesced: [Range<String.Index>] = []
        var idx = 0
        while idx < rawTokens.count {
            let current = rawTokens[idx]
            if current.isStop {
                idx += 1
                continue
            }

            var mergedRange = current.range
            var lastToken = current
            var nextIdx = idx + 1

            while nextIdx < rawTokens.count {
                let next = rawTokens[nextIdx]
                if next.isStop { break }

                if next.range.lowerBound < mergedRange.upperBound {
                    if next.range.upperBound > mergedRange.upperBound {
                        mergedRange = mergedRange.lowerBound ..< next.range.upperBound
                        lastToken = next
                    }
                    nextIdx += 1
                    continue
                }

                let gap = text[mergedRange.upperBound ..< next.range.lowerBound]
                let gapIsTight = gap.isEmpty || gap == " " || gap == "-" || gap == "·" || gap == "."
                guard gapIsTight else { break }

                let shouldMerge: Bool
                if lastToken.isNumeric && next.isUnit {
                    shouldMerge = true
                } else if gap == "-" || gap == "·" || gap == "." {
                    shouldMerge = true
                } else if gap.isEmpty && lastToken.isNumeric && next.isNumeric {
                    shouldMerge = true
                } else if gap.isEmpty && !lastToken.isASCIIWord && !next.isASCIIWord {
                    // 相邻无空格的中文短词凝聚（如 `华东` + `政企` + `交付群`），控制上限 16 字符避免吞掉整个长句。
                    let combinedCount = text.distance(from: mergedRange.lowerBound, to: next.range.upperBound)
                    shouldMerge = combinedCount <= 16
                } else if gap == " " && lastToken.isASCIIWord && next.isASCIIWord {
                    // 连续首字母大写的英文专名（如 `Acme Corp`、`John Smith`）合并。
                    let prevFirst = text[lastToken.range.lowerBound]
                    let nextFirst = text[next.range.lowerBound]
                    let combinedCount = text.distance(from: mergedRange.lowerBound, to: next.range.upperBound)
                    shouldMerge = prevFirst.isUppercase && nextFirst.isUppercase && combinedCount <= 28
                } else {
                    shouldMerge = false
                }

                if shouldMerge {
                    mergedRange = mergedRange.lowerBound ..< next.range.upperBound
                    lastToken = next
                    nextIdx += 1
                } else {
                    break
                }
            }

            coalesced.append(mergedRange)
            idx = nextIdx
        }

        return coalesced
    }

    private static func tokenizeTerminalClause(
        in text: String,
        range: Range<String.Index>,
        hasCustomDirective: Bool
    ) -> [Range<String.Index>] {
        let chunks = splitByWhitespace(range, in: text)

        var results: [Range<String.Index>] = []
        for chunk in chunks {
            let str = String(text[chunk])
            let lower = str.lowercased()
            if !hasCustomDirective, Self.shellBuiltins.contains(lower) {
                continue
            }
            // 对 `KEY=VALUE` 形态，拆出右侧 VALUE 区间（若非空）保留为候选。
            if let eqIdx = text[chunk].firstIndex(of: "="), eqIdx > chunk.lowerBound {
                let valueStart = text.index(after: eqIdx)
                if valueStart < chunk.upperBound {
                    let valueRange = valueStart ..< chunk.upperBound
                    if !String(text[valueRange]).trimmingCharacters(in: .whitespaces).isEmpty {
                        results.append(valueRange)
                        continue
                    }
                }
            }
            results.append(chunk)
        }
        return results
    }

    private static func splitByHardSeparators(
        _ range: Range<String.Index>,
        in text: String
    ) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var segStart = range.lowerBound
        var cursor = range.lowerBound

        while cursor < range.upperBound {
            let ch = text[cursor]
            // 保留金额中的千分位逗号（如 `¥52,400`）。
            if ch == ",", cursor > range.lowerBound {
                let prev = text[text.index(before: cursor)]
                let nextIdx = text.index(after: cursor)
                if prev.isNumber, nextIdx < range.upperBound, text[nextIdx].isNumber {
                    cursor = nextIdx
                    continue
                }
            }

            if hardSeparators.contains(ch) {
                if segStart < cursor {
                    result.append(segStart ..< cursor)
                }
                cursor = text.index(after: cursor)
                segStart = cursor
            } else {
                cursor = text.index(after: cursor)
            }
        }

        if segStart < range.upperBound {
            result.append(segStart ..< range.upperBound)
        }
        return result
    }

    private static func splitByWhitespace(
        _ range: Range<String.Index>,
        in text: String
    ) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            while cursor < range.upperBound, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            let start = cursor
            while cursor < range.upperBound, !text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            if start < cursor {
                result.append(start ..< cursor)
            }
        }
        return result
    }

    private static func subtractRanges(
        _ excluded: [Range<String.Index>],
        from fullRange: Range<String.Index>
    ) -> [Range<String.Index>] {
        let clamped = excluded
            .compactMap { range -> Range<String.Index>? in
                let lower = max(range.lowerBound, fullRange.lowerBound)
                let upper = min(range.upperBound, fullRange.upperBound)
                return lower < upper ? (lower ..< upper) : nil
            }
            .sorted { $0.lowerBound < $1.lowerBound }

        guard !clamped.isEmpty else { return [fullRange] }

        var remaining: [Range<String.Index>] = []
        var cursor = fullRange.lowerBound
        for mask in clamped {
            if cursor < mask.lowerBound {
                remaining.append(cursor ..< mask.lowerBound)
            }
            if mask.upperBound > cursor {
                cursor = mask.upperBound
            }
        }
        if cursor < fullRange.upperBound {
            remaining.append(cursor ..< fullRange.upperBound)
        }
        return remaining
    }

    private static func trimRange(
        _ range: Range<String.Index>,
        in text: String
    ) -> Range<String.Index>? {
        guard let aligned = alignRangeToCharacters(range, in: text, bounds: text.startIndex ..< text.endIndex) else {
            return nil
        }
        var lower = aligned.lowerBound
        var upper = aligned.upperBound
        while lower < upper, isTrimCharacter(text[lower]) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if isTrimCharacter(text[prev]) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? (lower ..< upper) : nil
    }

    /// 将可能落在扩展字素簇内部的索引（如国旗 Emoji、ZWJ 序列或 NFD 组合音标）O(1) 对齐到合法的 `Character` 边界。
    private static func alignRangeToCharacters(
        _ range: Range<String.Index>,
        in text: String,
        bounds: Range<String.Index>
    ) -> Range<String.Index>? {
        let clampedLower = min(max(range.lowerBound, bounds.lowerBound), bounds.upperBound)
        let clampedUpper = min(max(range.upperBound, bounds.lowerBound), bounds.upperBound)
        guard clampedLower < clampedUpper else { return nil }

        var lower = clampedLower
        while lower > bounds.lowerBound, lower.samePosition(in: text) == nil {
            lower = text.unicodeScalars.index(before: lower)
        }
        var upper = clampedUpper
        while upper < bounds.upperBound, upper.samePosition(in: text) == nil {
            upper = text.unicodeScalars.index(after: upper)
        }

        let finalLower = max(lower, bounds.lowerBound)
        let finalUpper = min(upper, bounds.upperBound)
        return finalLower < finalUpper ? (finalLower ..< finalUpper) : nil
    }

    private static func isTrimCharacter(_ ch: Character) -> Bool {
        ch.isWhitespace || ch == ":" || ch == "：" || ch == "•" || ch == "·"
    }

    private static func isMeaningfulCandidate(_ surface: String, hasCustomDirective: Bool) -> Bool {
        let trimmed = surface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // 严禁把占位符或占位残片作为候选节点。
        if trimmed.contains("⟦") || trimmed.contains("⟧") { return false }
        // 至少包含一个字母或数字。
        guard trimmed.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        if !hasCustomDirective {
            if trimmed.count == 1, trimmed.allSatisfy(\.isASCII) {
                return false
            }
            if defaultStopWords.contains(trimmed.lowercased()) {
                return false
            }
        }
        return true
    }

    private static func isCohesiveIdentifierOrAmount(_ text: String) -> Bool {
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return false }
        // 货币或数字量词短语（如 ¥52,400、86.5万、$120.50）
        if looksNumericOrCurrency(text) {
            return true
        }
        // 域名、主机名、邮箱、路径、工号、混合代号（纯 ASCII 且含分隔点/斜杠/@/-/_ 或数字）
        let isPureASCII = text.allSatisfy(\.isASCII)
        if isPureASCII, text.count >= 3,
           text.contains(where: { $0 == "." || $0 == "@" || $0 == "/" || $0 == "-" || $0 == "_" || $0.isNumber })
        {
            return true
        }
        return false
    }

    private static func looksNumericOrCurrency(_ text: String) -> Bool {
        guard text.contains(where: \.isNumber) else { return false }
        return text.allSatisfy { $0.isNumber || Self.numericAllowedSymbols.contains($0) }
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00 ... 0x9FFF).contains(scalar.value)
                || (0x3400 ... 0x4DBF).contains(scalar.value)
        }
    }

    /// 供 `ScreenLayoutAnalyzer` 在一次构图期间借用池化 `NLTokenizer`，避免重复构造。
    static func withPooledTokenizer<R>(_ body: (NLTokenizer) -> R) -> R {
        sharedPool.withTokenizer(body)
    }

    private static func overlapsAny(
        _ range: Range<String.Index>,
        with targets: [Range<String.Index>]
    ) -> Bool {
        targets.contains { target in
            range.lowerBound < target.upperBound && target.lowerBound < range.upperBound
        }
    }
}
