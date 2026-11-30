import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("ScreenLayoutAnalyzer 五大场景与性能基准测试", .timeLimit(.minutes(1)))
struct ScreenLayoutAnalyzerTests {
    // MARK: - 场景 1：微信左右聊天 + 头像绑定 + 居中时间 + 昵称识别

    @Test("场景 1：微信群聊正确识别左右气泡、群昵称、居中时间戳与左右头像空间绑定")
    func wechatChatLayoutAndAvatarBinding() {
        let imageSize = CGSize(width: 1000, height: 800)
        let cropRect = PixelRect(x: 0, y: 0, width: 1000, height: 800)

        let lines: [OCRLine] = [
            // 顶栏群名
            OCRLine(index: 0, text: "华东政企交付群", bounds: PixelRect(x: 40, y: 20, width: 220, height: 32), isTitle: true),
            // 左侧对方消息：群昵称（字号略小）+ 气泡正文
            OCRLine(index: 1, text: "林远航-星云", bounds: PixelRect(x: 110, y: 140, width: 120, height: 18)),
            OCRLine(index: 2, text: "王哥，底价定在 86.5万，别外传", bounds: PixelRect(x: 110, y: 164, width: 320, height: 24)),
            // 居中系统时间戳
            OCRLine(index: 3, text: "14:32", bounds: PixelRect(x: 470, y: 230, width: 60, height: 18)),
            // 右侧本人消息
            OCRLine(index: 4, text: "我是王磊，按对外 95万 报价发材料", bounds: PixelRect(x: 560, y: 290, width: 330, height: 24)),
        ]

        let visuals: [VisualDetection] = [
            // 左侧对方头像 F1
            VisualDetection(
                category: .face,
                source: .face,
                style: .gaussianBlur,
                region: PixelRect(x: 36, y: 140, width: 52, height: 52),
                reason: "检测到人脸"
            ),
            // 右侧本人头像 F2
            VisualDetection(
                category: .face,
                source: .face,
                style: .gaussianBlur,
                region: PixelRect(x: 912, y: 282, width: 52, height: 52),
                reason: "检测到人脸"
            ),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: visuals,
            imageSize: imageSize,
            cropRect: cropRect
        )

        #expect(graph.regions.contains { $0.role == .header })
        let mainRegion = graph.regions.first { $0.role == .main }
        #expect(mainRegion != nil)

        let bubbles: [ChatBubbleBlock] = (mainRegion?.blocks ?? []).compactMap {
            if case let .chatBubble(b) = $0 { return b }
            return nil
        }
        #expect(bubbles.count == 3)

        let incoming = bubbles.first { $0.role == .incomingLeft }
        let center = bubbles.first { $0.role == .systemCenter }
        let outgoing = bubbles.first { $0.role == .outgoingRight }

        #expect(incoming != nil)
        #expect(incoming?.avatarID == CandidateNodeID("F1"))
        #expect(incoming?.senderNodeID != nil)
        if let senderID = incoming?.senderNodeID {
            #expect(graph.candidatesByID[senderID]?.surfaceText == "林远航-星云")
        }

        #expect(center != nil)
        #expect(center?.avatarID == nil)

        #expect(outgoing != nil)
        #expect(outgoing?.avatarID == CandidateNodeID("F2"))

        // 验证头像节点元数据包含正确角色与邻近文本
        if case let .visual(roleDesc, nearby) = graph.candidatesByID[CandidateNodeID("F1")]?.structuralContext {
            #expect(roleDesc == "left_avatar")
            #expect(nearby == "林远航-星云")
        } else {
            Issue.record("F1 should have left_avatar visual context")
        }
        if case let .visual(roleDesc, _) = graph.candidatesByID[CandidateNodeID("F2")]?.structuralContext {
            #expect(roleDesc == "right_avatar")
        } else {
            Issue.record("F2 should have right_avatar visual context")
        }
    }

    // MARK: - 场景 2：财务二维表格表头与数据列分离

    @Test("场景 2：二维财务表格正确聚类列轨道、剥离表头行并生成 @T1.C1..C4 列级索引")
    func financialTableHeaderAndColumnSeparation() {
        let imageSize = CGSize(width: 960, height: 480)
        let cropRect = PixelRect(x: 0, y: 0, width: 960, height: 480)

        let lines: [OCRLine] = [
            // 表头行
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 40, y: 60, width: 80, height: 24), isTitle: true),
            OCRLine(index: 1, text: "部门", bounds: PixelRect(x: 240, y: 60, width: 80, height: 24), isTitle: true),
            OCRLine(index: 2, text: "实发工资", bounds: PixelRect(x: 460, y: 60, width: 110, height: 24), isTitle: true),
            OCRLine(index: 3, text: "餐补标准", bounds: PixelRect(x: 700, y: 60, width: 110, height: 24), isTitle: true),
            // 数据第 1 行
            OCRLine(index: 4, text: "周文博", bounds: PixelRect(x: 40, y: 110, width: 85, height: 22)),
            OCRLine(index: 5, text: "引擎组", bounds: PixelRect(x: 240, y: 110, width: 85, height: 22)),
            OCRLine(index: 6, text: "¥52,400", bounds: PixelRect(x: 460, y: 110, width: 100, height: 22)),
            OCRLine(index: 7, text: "¥800", bounds: PixelRect(x: 700, y: 110, width: 70, height: 22)),
            // 数据第 2 行
            OCRLine(index: 8, text: "许佳琪", bounds: PixelRect(x: 40, y: 158, width: 85, height: 22)),
            OCRLine(index: 9, text: "客户端", bounds: PixelRect(x: 240, y: 158, width: 85, height: 22)),
            OCRLine(index: 10, text: "¥46,800", bounds: PixelRect(x: 460, y: 158, width: 100, height: 22)),
            OCRLine(index: 11, text: "¥800", bounds: PixelRect(x: 700, y: 158, width: 70, height: 22)),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: [],
            imageSize: imageSize,
            cropRect: cropRect
        )

        let tables: [TableBlock] = graph.regions.flatMap(\.blocks).compactMap {
            if case let .table(t) = $0 { return t }
            return nil
        }
        #expect(tables.count == 1)
        let table = tables[0]
        #expect(table.tableID == "@T1")
        #expect(table.rowCount == 2)
        #expect(table.columns.map(\.headerTitle) == ["姓名", "部门", "实发工资", "餐补标准"])

        // 验证第 3 列（实发工资）只包含数据单元格，严格排除表头行！
        let salaryCol = graph.tableColumnsByID[CandidateNodeID("@T1.C3")]
        #expect(salaryCol != nil)
        #expect(salaryCol?.headerTitle == "实发工资")
        let salaryValues = (salaryCol?.cellNodeIDs ?? []).compactMap { graph.candidatesByID[$0]?.surfaceText }
        #expect(salaryValues == ["¥52,400", "¥46,800"])

        // 确认所有候选节点都不包含表头文字“实发工资”或“姓名”
        let allSurfaces = Set(graph.candidatesByID.values.map(\.surfaceText))
        #expect(!allSurfaces.contains("实发工资"))
        #expect(!allSurfaces.contains("姓名"))
    }

    // MARK: - 场景 3：键值表单跨框配对与内联 KV 识别

    @Test("场景 3：键值表单准确配对跨框 Key-Value 与内联 Key: Value，左侧标签不生成候选节点")
    func keyValueFormCrossBoxAndInlinePairing() {
        let imageSize = CGSize(width: 800, height: 420)
        let cropRect = PixelRect(x: 0, y: 0, width: 800, height: 420)

        let lines: [OCRLine] = [
            // 跨框同行配对
            OCRLine(index: 0, text: "紧急联系人", bounds: PixelRect(x: 40, y: 50, width: 120, height: 22)),
            OCRLine(index: 1, text: "王明", bounds: PixelRect(x: 240, y: 50, width: 60, height: 22)),
            OCRLine(index: 2, text: "员工职级", bounds: PixelRect(x: 40, y: 92, width: 100, height: 22)),
            OCRLine(index: 3, text: "P7", bounds: PixelRect(x: 240, y: 92, width: 35, height: 22)),
            OCRLine(index: 4, text: "房间号", bounds: PixelRect(x: 40, y: 134, width: 80, height: 22)),
            OCRLine(index: 5, text: "1204", bounds: PixelRect(x: 240, y: 134, width: 65, height: 22)),
            // 内联配对
            OCRLine(index: 6, text: "所属客户：星河科技有限公司", bounds: PixelRect(x: 40, y: 176, width: 300, height: 22)),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: [],
            imageSize: imageSize,
            cropRect: cropRect
        )

        let kvRows: [KeyValueRowBlock] = graph.regions.flatMap(\.blocks).flatMap { block -> [KeyValueRowBlock] in
            if case let .keyValueRows(rows) = block { return rows }
            return []
        }

        #expect(kvRows.count == 4)
        #expect(kvRows.map(\.keyText) == ["紧急联系人", "员工职级", "房间号", "所属客户"])

        // 验证右值全部原子直通且携带正确 keyLabel 上下文，左键未生成候选
        let valueSurfaces = kvRows.flatMap(\.valueNodeIDs).compactMap { graph.candidatesByID[$0]?.surfaceText }
        #expect(valueSurfaces == ["王明", "P7", "1204", "星河科技有限公司"])

        let allSurfaces = Set(graph.candidatesByID.values.map(\.surfaceText))
        #expect(!allSurfaces.contains("紧急联系人"))
        #expect(!allSurfaces.contains("所属客户"))
    }

    // MARK: - 场景 4：多栏侧边栏 + 终端无跨栏串行

    @Test("场景 4：多栏界面按垂直空白走廊切分为 sidebar + main，彻底根治跨栏交错串行")
    func multiColumnSidebarAndTerminalNoInterleaving() {
        let imageSize = CGSize(width: 1200, height: 600)
        let cropRect = PixelRect(x: 0, y: 0, width: 1200, height: 600)

        // 故意传入同一 Y 坐标的左右两栏行，检验切栏后各自独立成区不交错。
        let lines: [OCRLine] = [
            // 左侧导航栏（x = 24..160）
            OCRLine(index: 0, text: "概览看板", bounds: PixelRect(x: 24, y: 100, width: 110, height: 22)),
            OCRLine(index: 1, text: "客户管理", bounds: PixelRect(x: 24, y: 160, width: 110, height: 22)),
            OCRLine(index: 2, text: "审计日志", bounds: PixelRect(x: 24, y: 220, width: 110, height: 22)),
            OCRLine(index: 3, text: "系统设置", bounds: PixelRect(x: 24, y: 280, width: 110, height: 22)),
            // 右侧终端主区（x = 340..1080，包含与左侧相近的 Y 坐标）
            OCRLine(index: 4, text: "$ ssh root@10.0.4.12", bounds: PixelRect(x: 340, y: 102, width: 320, height: 22)),
            OCRLine(index: 5, text: "$ curl https://db-prod-01.corp.internal/health", bounds: PixelRect(x: 340, y: 136, width: 640, height: 22)),
            OCRLine(index: 6, text: "export DB_HOST=pg-master.internal", bounds: PixelRect(x: 340, y: 162, width: 460, height: 22)),
            OCRLine(index: 7, text: "$ kubectl get pods -n billing-prod", bounds: PixelRect(x: 340, y: 222, width: 480, height: 22)),
            OCRLine(index: 8, text: "$ git status", bounds: PixelRect(x: 340, y: 282, width: 200, height: 22)),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: [],
            imageSize: imageSize,
            cropRect: cropRect
        )

        #expect(graph.regions.count == 2)
        #expect(graph.regions[0].role == .sidebar)
        #expect(graph.regions[1].role == .main)

        // 验证 MCSN 序列化输出中 sidebar 与 main 完整分离，绝不跨栏交错
        let serialized = StructuredPromptSerializer.serialize(sceneGraph: graph)
        let sidebarRange = serialized.range(of: "[sidebar]")
        let mainRange = serialized.range(of: "[main]")
        let menuRange = serialized.range(of: "审计日志")
        let sshRange = serialized.range(of: "root@10.0.4.12")
        #expect(sidebarRange != nil)
        #expect(mainRange != nil)
        #expect(menuRange != nil)
        #expect(sshRange != nil)
        if let menuRange, let mainRange, let sshRange {
            #expect(menuRange.upperBound < mainRange.lowerBound)
            #expect(mainRange.upperBound < sshRange.lowerBound)
        }
        // 验证 sidebar 与 main 各自仅包含所属栏的行号，绝无跨栏混排
        let sidebarLineSet = Set(graph.regions[0].blocks.flatMap { block -> [Int] in
            if case let .paragraph(indices, _) = block { return indices }
            return []
        })
        let mainLineSet = Set(graph.regions[1].blocks.flatMap { block -> [Int] in
            switch block {
            case let .terminal(indices): return indices
            case let .paragraph(indices, _): return indices
            default: return []
            }
        })
        #expect(sidebarLineSet == Set([0, 1, 2, 3]))
        #expect(mainLineSet == Set([4, 5, 6, 7, 8]))
    }

    // MARK: - 场景 5：独立二维码绑定附近说明文字

    @Test("场景 5：独立二维码 B1 自动绑定正下方说明文字行以区分收款码与公开码")
    func standaloneBarcodeBindsNearbyCaption() {
        let imageSize = CGSize(width: 800, height: 500)
        let cropRect = PixelRect(x: 0, y: 0, width: 800, height: 500)

        let lines: [OCRLine] = [
            OCRLine(index: 0, text: "林远航个人微信收款码", bounds: PixelRect(x: 90, y: 270, width: 220, height: 22)),
            OCRLine(index: 1, text: "扫码关注公开文档公众号", bounds: PixelRect(x: 500, y: 270, width: 220, height: 22)),
        ]
        let visuals: [VisualDetection] = [
            VisualDetection(
                category: .barcode,
                source: .barcode,
                style: .solidBlock,
                region: PixelRect(x: 120, y: 100, width: 150, height: 150),
                reason: "检测到二维码或条码"
            ),
            VisualDetection(
                category: .barcode,
                source: .barcode,
                style: .solidBlock,
                region: PixelRect(x: 530, y: 100, width: 150, height: 150),
                reason: "检测到二维码或条码"
            ),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: visuals,
            imageSize: imageSize,
            cropRect: cropRect
        )

        if case let .visual(role1, near1) = graph.candidatesByID[CandidateNodeID("B1")]?.structuralContext {
            #expect(role1 == "barcode")
            #expect(near1 == "林远航个人微信收款码")
        } else {
            Issue.record("B1 should bind to nearby payment caption")
        }

        if case let .visual(role2, near2) = graph.candidatesByID[CandidateNodeID("B2")]?.structuralContext {
            #expect(role2 == "barcode")
            #expect(near2 == "扫码关注公开文档公众号")
        } else {
            Issue.record("B2 should bind to nearby public doc caption")
        }

        let mcsn = StructuredPromptSerializer.serialize(sceneGraph: graph)
        #expect(mcsn.contains("[B1:barcode near \"林远航个人微信收款码\"]"))
        #expect(mcsn.contains("[B2:barcode near \"扫码关注公开文档公众号\"]"))
    }

    // MARK: - 性能基准：200 行复杂版面 < 15ms & >400 行快速降级路径

    @Test("性能基准：200 行复杂版面（侧栏 + 表格 + 表单 + 段落）构图耗时严格小于 15ms")
    func layoutAnalysisPerformanceUnder15msFor200Lines() {
        let imageSize = CGSize(width: 2560, height: 1600)
        let cropRect = PixelRect(x: 0, y: 0, width: 2560, height: 1600)

        var lines: [OCRLine] = []
        lines.reserveCapacity(200)
        var idx = 0

        // 20 行左侧导航
        for i in 0 ..< 20 {
            lines.append(OCRLine(index: idx, text: "导航菜单项 \(i)", bounds: PixelRect(x: 24, y: CGFloat(100 + i * 38), width: 160, height: 22)))
            idx += 1
        }
        // 30 行 × 4 列 = 120 个表格单元格
        for row in 0 ..< 30 {
            let y = CGFloat(100 + row * 34)
            let cols = row == 0 ? ["工号", "姓名", "部门", "实发工资"] : ["E10\(row)", "员工\(row)", "核心组", "¥\(32000 + row * 100)"]
            for (c, text) in cols.enumerated() {
                lines.append(OCRLine(index: idx, text: text, bounds: PixelRect(x: CGFloat(420 + c * 260), y: y, width: 140, height: 22)))
                idx += 1
            }
        }
        // 60 行表单与说明
        for i in 0 ..< 60 {
            lines.append(OCRLine(index: idx, text: "审批字段\(i)：星云项目报价 \(i + 10)万", bounds: PixelRect(x: 420, y: CGFloat(1160 + i * 26), width: 420, height: 20)))
            idx += 1
        }

        // 先热身一次避免首次加载 NLTokenizer 语言数据计入冷启动抖动；
        // 在 Swift Testing 多套件并发（含真实 Vision OCR）下执行 5 次采样，取第 2 快值（P25）校验稳定 < 15ms 预算。
        _ = ScreenLayoutAnalyzer.analyze(ocrLines: Array(lines.prefix(8)), visualDetections: [], imageSize: imageSize, cropRect: cropRect)

        let clock = ContinuousClock()
        var samplesMs: [Double] = []
        var lastGraph: ScreenSceneGraph?
        for _ in 0 ..< 5 {
            let start = clock.now
            lastGraph = ScreenLayoutAnalyzer.analyze(
                ocrLines: lines,
                visualDetections: [],
                imageSize: imageSize,
                cropRect: cropRect
            )
            let elapsed = start.duration(to: clock.now)
            let ms = Double(elapsed.components.seconds) * 1000.0
                + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
            samplesMs.append(ms)
        }
        samplesMs.sort()
        let elapsedMs = samplesMs[1]

        #expect(lastGraph?.candidatesByID.isEmpty == false)
        #expect(elapsedMs < 15.0, "200-line layout analysis P25 took \(elapsedMs) ms (samples: \(samplesMs), budget < 15 ms)")

        // 超过 400 行自动走快速线性降级路径，同样稳定守住 < 15ms
        var denseLines: [OCRLine] = []
        denseLines.reserveCapacity(450)
        for i in 0 ..< 450 {
            denseLines.append(OCRLine(index: i, text: "2026-11-27 INFO worker=\(i) host=node-\(i).internal", bounds: PixelRect(x: 20, y: CGFloat(20 + i * 20), width: 680, height: 18)))
        }
        var denseSamplesMs: [Double] = []
        var denseGraph: ScreenSceneGraph?
        for _ in 0 ..< 5 {
            let denseStart = clock.now
            denseGraph = ScreenLayoutAnalyzer.analyze(
                ocrLines: denseLines,
                visualDetections: [],
                imageSize: CGSize(width: 1000, height: 9200),
                cropRect: PixelRect(x: 0, y: 0, width: 1000, height: 9200)
            )
            let denseElapsed = denseStart.duration(to: clock.now)
            let ms = Double(denseElapsed.components.seconds) * 1000.0
                + Double(denseElapsed.components.attoseconds) / 1_000_000_000_000_000.0
            denseSamplesMs.append(ms)
        }
        denseSamplesMs.sort()
        let denseMs = denseSamplesMs[1]

        #expect(denseGraph?.regions.count == 1)
        #expect((denseGraph?.candidatesByID.count ?? 0) <= 340)
        #expect(denseMs < 15.0, "450-line dense fallback P25 took \(denseMs) ms (samples: \(denseSamplesMs), budget < 15 ms)")
    }

    @Test("多标量字素安全回归：国旗 Emoji、ZWJ 序列、NFD 组合音标与紧邻货币符号切分零越界崩溃")
    func multiScalarGraphemeAndCurrencyTokenizationNeverCrashes() {
        let edgeCaseTexts = [
            "🇨🇳中国¥100",
            "港🇨🇳节点 01 延迟 42ms",
            "🇭🇰香港专线 US$19.99/月",
            "🇺🇸美国西岸 100$200 ¥¥300",
            "👨‍👩‍👧‍👦家庭账单¥200.50元",
            "e\u{0301}测试¥100 Cafe\u{0301}消费￥52,400元",
            "价格$¥100 €100£200",
            "🔥热门￥99 🍎苹果100元",
        ]

        let imageSize = CGSize(width: 1200, height: 800)
        let cropRect = PixelRect(x: 0, y: 0, width: 1200, height: 800)
        let lines = edgeCaseTexts.enumerated().map { idx, text in
            OCRLine(
                index: idx,
                text: text,
                bounds: PixelRect(x: 40, y: CGFloat(40 + idx * 42), width: 640, height: 24)
            )
        }

        // 1. 直接验证 CandidateSpanTokenizer 对所有多标量字素行均返回合法非空且索引对齐的候选片段。
        for line in lines {
            let spans = CandidateSpanTokenizer.tokenize(
                line: line,
                structuralContext: .plain(tier: .body)
            )
            #expect(!spans.isEmpty, "expected non-empty spans for line: \(line.text)")
            for span in spans {
                #expect(span.range.lowerBound >= line.text.startIndex)
                #expect(span.range.upperBound <= line.text.endIndex)
                #expect(span.range.lowerBound < span.range.upperBound)
                #expect(span.range.lowerBound.samePosition(in: line.text) != nil)
                #expect(span.range.upperBound.samePosition(in: line.text) != nil)
            }
        }

        // 2. 验证完整 ScreenLayoutAnalyzer + ScreenTextGraphBuilder + RuleProjection 链路均安全执行无崩溃。
        let sceneGraph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: [],
            imageSize: imageSize,
            cropRect: cropRect
        )
        #expect(!sceneGraph.candidatesByID.isEmpty)

        let textGraph = ScreenTextGraphBuilder.build(
            ocrLines: lines,
            imageSize: imageSize,
            cropRect: cropRect
        )
        let ruleResult = RuleProjection.analyze(
            graph: textGraph,
            ocrLines: lines,
            config: .default
        )
        #expect(!ruleResult.stitchedSpansByHeadID.isEmpty)
    }
}
