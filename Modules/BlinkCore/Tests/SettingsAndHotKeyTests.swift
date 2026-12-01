import Foundation
import Testing
@testable import BlinkCore

@Suite("设置、预设存储与快捷键展示测试", .timeLimit(.minutes(1)))
struct SettingsAndHotKeyTests {
    @Test("AppSettings 编解码往返与自定义规则保持一致")
    func appSettingsCodableRoundTrip() throws {
        let presetID = PromptPresetStore.developerPresetID
        let rule = CustomTextRule(
            pattern: "internal\\.corp\\.example",
            kind: .regex,
            category: .internalHost,
            isEnabled: true
        )
        let original = AppSettings(
            captureHotKey: HotKeyDescriptor(
                keyCode: HotKeyDescriptor.KeyCode.num4,
                modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
            ),
            pinHotKey: HotKeyDescriptor(
                keyCode: HotKeyDescriptor.KeyCode.p,
                modifiers: HotKeyDescriptor.Modifiers.option | HotKeyDescriptor.Modifiers.command
            ),
            showsCursorInCapture: true,
            defaultExportFormat: .heic,
            defaultSaveDirectoryPath: "/tmp/blink-exports",
            defaultRedactionStyle: .solidBlock,
            launchAtLogin: true,
            aiRedactionEnabled: false,
            selectedPresetID: presetID,
            fastRedaction: FastRedactionPreferences(
                face: true,
                barcode: false,
                phone: true,
                email: true,
                idNumber: true,
                personName: false,
                address: true,
                organization: false,
                bankCard: false,
                financialAmount: true,
                licensePlate: false,
                publicIP: false,
                privateIP: true,
                macAddress: true,
                url: true,
                credential: true
            ),
            customRules: [rule],
            aiEnginePreference: .openAICompatible,
            openAICompatible: OpenAICompatibleConfig(
                provider: .lmStudio,
                baseURL: "http://127.0.0.1:1234/v1",
                modelName: "qwen3-4b",
                timeoutSeconds: 45
            ),
            embeddedModel: EmbeddedModelConfig(
                selectedModelID: "mlx-community/Qwen3-4B-4bit",
                mirrorBaseURL: "https://hf-mirror.com",
                idleUnloadMinutes: 10
            ),
            autoFastRedactOnSelection: false,
            unifyRedactionStyle: false
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(decoded == original)
    }

    @Test("AppSettings 解码缺省字段与旧版 JSON 时安全回退到默认值")
    func appSettingsDecodesPartialJSONWithDefaults() throws {
        let data = Data("{}".utf8)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(decoded.captureHotKey == .defaultCapture)
        #expect(decoded.pinHotKey == .defaultPin)
        #expect(decoded.defaultExportFormat == .png)
        #expect(decoded.fastRedaction == .default)
        #expect(decoded.fastRedaction.publicIP == true)
        #expect(decoded.fastRedaction.privateIP == false)
        #expect(decoded.fastRedaction.macAddress == false)
        #expect(decoded.fastRedaction.url == false)
        #expect(decoded.fastRedaction.personName == true)
        #expect(decoded.fastRedaction.address == true)
        #expect(decoded.fastRedaction.organization == true)
        #expect(decoded.fastRedaction.financialAmount == true)
        #expect(decoded.fastRedaction.licensePlate == true)
        #expect(decoded.aiRedactionEnabled == true)
        #expect(decoded.aiEnginePreference == .auto)
        #expect(decoded.openAICompatible == .default)
        #expect(decoded.openAICompatible.provider == .ollama)
        #expect(decoded.openAICompatible.baseURL == "http://127.0.0.1:11434/v1")
        #expect(decoded.openAICompatible.timeoutSeconds == 30)
        #expect(decoded.embeddedModel == .default)
        #expect(decoded.embeddedModel.selectedModelID == EmbeddedModelConfig.defaultModelID)
        #expect(decoded.embeddedModel.idleUnloadMinutes == 5)
        #expect(decoded.autoFastRedactOnSelection == true)
        #expect(decoded.unifyRedactionStyle == true)
        #expect(decoded.customRules.isEmpty)

        // 默认构造的新体验字段均为 true。
        #expect(AppSettings.default.autoFastRedactOnSelection == true)
        #expect(AppSettings.default.unifyRedactionStyle == true)

        // 旧版 fastRedaction JSON 迁移校验：
        // - ipAddress: false -> publicIP == false, privateIP == false
        // - naturalLanguageNER: false -> personName/address/organization == false
        let legacyDisabledJSON = Data(#"{"fastRedaction":{"face":false,"ipAddress":false,"naturalLanguageNER":false}}"#.utf8)
        let legacyDisabled = try JSONDecoder().decode(AppSettings.self, from: legacyDisabledJSON)
        #expect(legacyDisabled.fastRedaction.face == false)
        #expect(legacyDisabled.fastRedaction.publicIP == false)
        #expect(legacyDisabled.fastRedaction.privateIP == false)
        #expect(legacyDisabled.fastRedaction.personName == false)
        #expect(legacyDisabled.fastRedaction.address == false)
        #expect(legacyDisabled.fastRedaction.organization == false)

        // 旧版 ipAddress: true 迁移后仍仅开启公网 IP，内网 IP 保持默认关闭。
        let legacyIPTrueJSON = Data(#"{"fastRedaction":{"ipAddress":true}}"#.utf8)
        let legacyIPTrue = try JSONDecoder().decode(AppSettings.self, from: legacyIPTrueJSON)
        #expect(legacyIPTrue.fastRedaction.publicIP == true)
        #expect(legacyIPTrue.fastRedaction.privateIP == false)
        #expect(legacyIPTrue.fastRedaction.personName == true)
        #expect(legacyIPTrue.autoFastRedactOnSelection == true)
        #expect(legacyIPTrue.unifyRedactionStyle == true)
    }

    @Test("OpenAICompatibleConfig 与 PresetProvider 默认值及有效性校验")
    func openAICompatibleConfigValidation() {
        #expect(OpenAIPresetProvider.ollama.defaultBaseURL == "http://127.0.0.1:11434/v1")
        #expect(OpenAIPresetProvider.lmStudio.defaultBaseURL == "http://127.0.0.1:1234/v1")
        #expect(OpenAIPresetProvider.custom.defaultBaseURL.isEmpty)

        let unconfigured = OpenAICompatibleConfig()
        #expect(!unconfigured.isConfigured)

        let valid = OpenAICompatibleConfig(
            provider: .ollama,
            baseURL: "http://127.0.0.1:11434/v1",
            modelName: "qwen3:1.7b",
            timeoutSeconds: 30
        )
        #expect(valid.isConfigured)

        let invalidScheme = OpenAICompatibleConfig(
            provider: .custom,
            baseURL: "ftp://example.com/v1",
            modelName: "gpt-test"
        )
        #expect(!invalidScheme.isConfigured)
    }

    @Test("DecisionsAPIConfig、AIEnginePreference 与 AppSettings 旧 JSON 兼容回退")
    func decisionsAPIConfigAndLegacyCompatibility() throws {
        // 1. AIEnginePreference 顺序保持不变且新增 decisionsAPI
        #expect(AIEnginePreference.allCases == [.auto, .appleIntelligence, .embeddedMLX, .openAICompatible, .decisionsAPI])
        #expect(AIEnginePreference.decisionsAPI.displayName == "云端决策 API")

        // 2. Keychain 账号常量
        #expect(KeychainSecretStore.decisionsAPIKeyAccount == "decisions.api.key")

        // 3. DecisionsAPIProvider 默认值
        #expect(DecisionsAPIProvider.openAI.defaultBaseURL == "https://api.openai.com/v1")
        #expect(DecisionsAPIProvider.openAI.defaultModelName == "gpt-6-luna")
        #expect(DecisionsAPIProvider.gemini.defaultBaseURL == "https://generativelanguage.googleapis.com/v1beta")
        #expect(DecisionsAPIProvider.gemini.defaultModelName == "gemini-decision-1")

        // 4. DecisionsAPIConfig 默认值、阈值钳制与 URL 校验
        let defaultCfg = DecisionsAPIConfig.default
        #expect(defaultCfg.provider == .openAI)
        #expect(defaultCfg.baseURL == "https://api.openai.com/v1")
        #expect(defaultCfg.modelName == "gpt-6-luna")
        #expect(defaultCfg.autoRedactThreshold == 0.65)
        #expect(defaultCfg.candidateSuggestionThreshold == 0.35)
        #expect(defaultCfg.timeoutSeconds == 15)
        #expect(defaultCfg.isConfigured)

        let clampedCfg = DecisionsAPIConfig(
            provider: .gemini,
            autoRedactThreshold: 0.50,
            candidateSuggestionThreshold: 0.80,
            timeoutSeconds: 1
        )
        #expect(clampedCfg.baseURL == "https://generativelanguage.googleapis.com/v1beta")
        #expect(clampedCfg.modelName == "gemini-decision-1")
        #expect(clampedCfg.autoRedactThreshold == 0.50)
        #expect(clampedCfg.candidateSuggestionThreshold == 0.50)
        #expect(clampedCfg.timeoutSeconds == 5)

        let invalidCfg = DecisionsAPIConfig(provider: .openAI, baseURL: "not-a-url", modelName: "")
        #expect(!invalidCfg.isConfigured)

        // 5. 缺省字段容错解码与往返编码（确认不包含 apiKey 字段）
        let partialData = Data(#"{"provider":"gemini"}"#.utf8)
        let partialDecoded = try JSONDecoder().decode(DecisionsAPIConfig.self, from: partialData)
        #expect(partialDecoded.provider == .gemini)
        #expect(partialDecoded.baseURL == "https://generativelanguage.googleapis.com/v1beta")
        #expect(partialDecoded.modelName == "gemini-decision-1")
        #expect(partialDecoded.autoRedactThreshold == 0.65)
        #expect(partialDecoded.candidateSuggestionThreshold == 0.35)
        #expect(partialDecoded.timeoutSeconds == 15)

        let encoded = try JSONEncoder().encode(clampedCfg)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        #expect(!encodedText.lowercased().contains("apikey"))
        #expect(try JSONDecoder().decode(DecisionsAPIConfig.self, from: encoded) == clampedCfg)

        // 6. AppSettings 旧版 JSON（无 decisionsAPI 字段）100% 平滑回退 .default
        let legacyAppJSON = Data(#"{"aiEnginePreference":"openAICompatible","aiRedactionEnabled":true}"#.utf8)
        let decodedApp = try JSONDecoder().decode(AppSettings.self, from: legacyAppJSON)
        #expect(decodedApp.aiEnginePreference == .openAICompatible)
        #expect(decodedApp.decisionsAPI == .default)
    }

    @Test("KeychainSecretStore 支持写入、读取、更新与删除且不保留已清空密钥")
    func keychainSecretStoreLifecycle() throws {
        let testService = "dev.blink.app.secrets.tests.\(UUID().uuidString)"
        let account = "test.api.key"
        let store = KeychainSecretStore(service: testService)
        defer { try? store.deleteAPIKey(account: account) }

        #expect(try store.loadAPIKey(account: account) == nil)

        try store.saveAPIKey("sk-test-placeholder-value-1", account: account)
        #expect(try store.loadAPIKey(account: account) == "sk-test-placeholder-value-1")

        try store.saveAPIKey("sk-test-placeholder-value-2", account: account)
        #expect(try store.loadAPIKey(account: account) == "sk-test-placeholder-value-2")

        // 清空进程内内存缓存后仍可从真实钥匙串准确读回最新密钥。
        store.invalidateCache()
        #expect(try store.loadAPIKey(account: account) == "sk-test-placeholder-value-2")

        // 传入空白字符串自动删除条目。
        try store.saveAPIKey("   ", account: account)
        #expect(try store.loadAPIKey(account: account) == nil)

        // 再次删除不存在条目保持幂等成功。
        try store.deleteAPIKey(account: account)
    }

    @Test("UserDefaultsSettingsStore 支持读写持久化与重置默认值")
    @MainActor
    func userDefaultsSettingsStorePersistence() throws {
        let suiteName = "dev.blink.tests.settings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(userDefaults: defaults, storageKey: "test.settings")
        store.update { settings in
            settings.showsCursorInCapture = true
            settings.defaultExportFormat = .jpeg
            settings.fastRedaction.publicIP = false
            settings.fastRedaction.privateIP = true
        }

        let reloaded = UserDefaultsSettingsStore(userDefaults: defaults, storageKey: "test.settings")
        #expect(reloaded.settings.showsCursorInCapture == true)
        #expect(reloaded.settings.defaultExportFormat == .jpeg)
        #expect(reloaded.settings.fastRedaction.publicIP == false)
        #expect(reloaded.settings.fastRedaction.privateIP == true)

        reloaded.resetToDefaults()
        #expect(reloaded.settings.showsCursorInCapture == false)
        #expect(reloaded.settings.defaultExportFormat == .png)
        #expect(reloaded.settings.fastRedaction.publicIP == true)
        #expect(reloaded.settings.fastRedaction.privateIP == false)
    }

    @Test("PromptPresetStore 初始化内置预设并支持增删改持久化与重置")
    @MainActor
    func promptPresetStoreLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blink-presets-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = PromptPresetStore(directoryURL: tempDir)
        #expect(store.presets.count == 4)
        #expect(store.presets.map(\.name) == ["通用隐私", "开发者", "聊天记录", "财务票据"])
        #expect(FileManager.default.fileExists(atPath: store.storageURL.path(percentEncoded: false)))

        // 校验落盘 JSON 含 schemaVersion = 1
        let rawData = try Data(contentsOf: store.storageURL)
        let jsonObject = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        #expect(jsonObject["schemaVersion"] as? Int == 1)

        // 新增自定义预设
        let custom = PromptPreset(
            name: "合同审查",
            body: "隐藏甲方乙方公司名与报价金额",
            categories: [.organization, .financial],
            isBuiltIn: false
        )
        store.add(custom)
        #expect(store.presets.count == 5)

        // 修改内置预设与自定义预设
        var modifiedBuiltIn = try #require(store.preset(withID: PromptPresetStore.developerPresetID))
        modifiedBuiltIn.body = "自定义开发者规则"
        store.update(modifiedBuiltIn)

        var modifiedCustom = custom
        modifiedCustom.name = "合同审查-已更新"
        store.update(modifiedCustom)

        // 重新加载验证持久化
        let reloaded = PromptPresetStore(directoryURL: tempDir)
        #expect(reloaded.presets.count == 5)
        #expect(reloaded.preset(withID: PromptPresetStore.developerPresetID)?.body == "自定义开发者规则")
        #expect(reloaded.preset(withID: custom.id)?.name == "合同审查-已更新")

        // 重置内置预设：恢复内置内容，保留自定义预设
        reloaded.resetBuiltInPresets()
        #expect(reloaded.presets.count == 5)
        #expect(reloaded.preset(withID: PromptPresetStore.developerPresetID)?.body != "自定义开发者规则")
        #expect(reloaded.preset(withID: custom.id)?.name == "合同审查-已更新")

        // 删除自定义预设并验证持久化
        reloaded.delete(id: custom.id)
        let afterDelete = PromptPresetStore(directoryURL: tempDir)
        #expect(afterDelete.presets.count == 4)
        #expect(afterDelete.preset(withID: custom.id) == nil)
    }

    @Test("HotKeyDescriptor.displayString 正确格式化功能键与修饰键组合")
    func hotKeyDescriptorDisplayString() {
        #expect(HotKeyDescriptor.defaultCapture.displayString == "F1")
        #expect(HotKeyDescriptor.defaultCaptureOCR.displayString == "F2")
        #expect(HotKeyDescriptor.defaultPin.displayString == "F3")

        #expect(HotKeyDescriptor.defaultDescriptor(for: .capture) == .defaultCapture)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .captureOCR) == .defaultCaptureOCR)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .pinClipboard) == .defaultPin)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .capturePin) == nil)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .captureAIRedact) == nil)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .captureQuickSave) == nil)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .captureAssistant) == nil)
        #expect(HotKeyDescriptor.defaultDescriptor(for: .captureFullscreen) == nil)

        let cmdShift4 = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.num4,
            modifiers: HotKeyDescriptor.Modifiers.command | HotKeyDescriptor.Modifiers.shift
        )
        #expect(cmdShift4.displayString == "⇧⌘4")

        let allModifiersA = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.a,
            modifiers: HotKeyDescriptor.Modifiers.control
                | HotKeyDescriptor.Modifiers.option
                | HotKeyDescriptor.Modifiers.shift
                | HotKeyDescriptor.Modifiers.command
        )
        #expect(allModifiersA.displayString == "⌃⌥⇧⌘A")

        let optionSpace = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.space,
            modifiers: HotKeyDescriptor.Modifiers.option
        )
        #expect(optionSpace.displayString == "⌥Space")
    }

    @Test("AppSettings 全局快捷键支持显式停用持久化、旧版 JSON 默认回退与按动作读写")
    func appSettingsOptionalHotKeysPersistence() throws {
        // 1. 旧版 JSON 缺少全部直达快捷键键时：核心三项回退 F1/F2/F3，其余可选直达模式保持 nil。
        let legacyData = Data("{}".utf8)
        let fromLegacy = try JSONDecoder().decode(AppSettings.self, from: legacyData)
        #expect(fromLegacy.hotKey(for: .capture) == .defaultCapture)
        #expect(fromLegacy.hotKey(for: .captureOCR) == .defaultCaptureOCR)
        #expect(fromLegacy.hotKey(for: .pinClipboard) == .defaultPin)
        #expect(fromLegacy.hotKey(for: .capturePin) == nil)
        #expect(fromLegacy.hotKey(for: .captureAIRedact) == nil)
        #expect(fromLegacy.hotKey(for: .captureQuickSave) == nil)
        #expect(fromLegacy.hotKey(for: .captureAssistant) == nil)
        #expect(fromLegacy.hotKey(for: .captureFullscreen) == nil)

        // 2. 显式停用核心快捷键（置 nil）并为直达模式绑定快捷键，编码再解码后不得反弹回默认值。
        var customized = AppSettings.default
        let pinHotKey = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.p,
            modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
        )
        let aiHotKey = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.d,
            modifiers: HotKeyDescriptor.Modifiers.control | HotKeyDescriptor.Modifiers.shift
        )
        let fullHotKey = HotKeyDescriptor(
            keyCode: HotKeyDescriptor.KeyCode.f8,
            modifiers: 0
        )

        customized.setHotKey(nil, for: .capture)
        customized.setHotKey(nil, for: .captureOCR)
        customized.setHotKey(pinHotKey, for: .capturePin)
        customized.setHotKey(aiHotKey, for: .captureAIRedact)
        customized.setHotKey(fullHotKey, for: .captureFullscreen)

        let encoded = try JSONEncoder().encode(customized)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(decoded.hotKey(for: .capture) == nil)
        #expect(decoded.hotKey(for: .captureOCR) == nil)
        #expect(decoded.hotKey(for: .pinClipboard) == .defaultPin)
        #expect(decoded.hotKey(for: .capturePin) == pinHotKey)
        #expect(decoded.hotKey(for: .captureAIRedact) == aiHotKey)
        #expect(decoded.hotKey(for: .captureFullscreen) == fullHotKey)
        #expect(decoded.hotKey(for: .captureQuickSave) == nil)
        #expect(decoded.hotKey(for: .captureAssistant) == nil)
    }

    @Test("OverlayShortcutResolver 正确解析截图模式内工具、智能打码、OCR 与直达模式边界")
    func overlayShortcutResolverMatrix() {
        let selectingStandard = OverlayShortcutContext(phase: .selecting, mode: .standard)
        let adjustingStandard = OverlayShortcutContext(phase: .adjusting, mode: .standard)
        let annotatingRect = OverlayShortcutContext(
            phase: .annotating,
            mode: .standard,
            activeToolIsStyleAdjustable: true
        )
        let annotatingRedaction = OverlayShortcutContext(
            phase: .annotating,
            mode: .standard,
            activeToolIsStyleAdjustable: false
        )

        // 1. 选区前支持 ⌘A 全选当前屏、C 取色，以及 O/D/P/E/1–7/M/⌘K 悬停吸附直达
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.a, modifiers: .command, context: selectingStandard) == .selectFullScreen)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.c, modifiers: [], context: selectingStandard) == .copyPixelColor)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.o, modifiers: [], context: selectingStandard) == .runOCRCopy)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.d, modifiers: [], context: selectingStandard) == .runAIRedaction)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.p, modifiers: [], context: selectingStandard) == .pinSelection)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.e, modifiers: [], context: selectingStandard) == .openAssistant)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.m, modifiers: [], context: selectingStandard) == .activateOrCycleRedactionBrush)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.k, modifiers: .command, context: selectingStandard) == .openCustomDirective)
        // 选区前 V / H / ⌘Z 不触发
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.v, modifiers: [], context: selectingStandard) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.h, modifiers: [], context: selectingStandard) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.z, modifiers: .command, context: selectingStandard) == nil)

        // 2. 数字 1–7 严格按顺序映射工具（覆盖 macOS num5=0x17 / num6=0x16 键码）
        let toolKeyPairs: [(UInt32, OverlayShortcutTool)] = [
            (HotKeyDescriptor.KeyCode.num1, .rect),
            (HotKeyDescriptor.KeyCode.num2, .ellipse),
            (HotKeyDescriptor.KeyCode.num3, .arrow),
            (HotKeyDescriptor.KeyCode.num4, .pen),
            (HotKeyDescriptor.KeyCode.num5, .redactionBrush),
            (HotKeyDescriptor.KeyCode.num6, .text),
            (HotKeyDescriptor.KeyCode.num7, .counter),
        ]
        for (keyCode, expectedTool) in toolKeyPairs {
            #expect(OverlayShortcutResolver.resolve(keyCode: keyCode, modifiers: [], context: adjustingStandard) == .toggleTool(expectedTool))
        }

        // 3. 选区确认后：H 原图对比、V 退回选择、方向键 1px/10px 微调、撤销重做、删除选中标注
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.h, modifiers: [], context: adjustingStandard) == .toggleOriginalPreview)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.v, modifiers: [], context: annotatingRect) == .exitToolToSelect)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.leftArrow, modifiers: [], context: adjustingStandard) == .nudgeSelection(dx: -1, dy: 0))
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.downArrow, modifiers: .shift, context: adjustingStandard) == .nudgeSelection(dx: 0, dy: 10))
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.z, modifiers: .command, context: adjustingStandard) == .undo)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.z, modifiers: [.command, .shift], context: adjustingStandard) == .redo)

        let withSelectedAnnotation = OverlayShortcutContext(phase: .adjusting, mode: .standard, hasSelectedAnnotation: true)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.delete, modifiers: [], context: withSelectedAnnotation) == .deleteSelectedAnnotation)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.delete, modifiers: [], context: adjustingStandard) == nil)

        // 4. [ / ] 仅在可调样式标注工具激活时生效，打码笔激活时不触发
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.leftBracket, modifiers: [], context: annotatingRect) == .adjustStyleSize(increase: false))
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.rightBracket, modifiers: [], context: annotatingRect) == .adjustStyleSize(increase: true))
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.rightBracket, modifiers: [], context: annotatingRedaction) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.rightBracket, modifiers: [], context: adjustingStandard) == nil)

        // 5. 拖拽框选中屏蔽工具与终结键，仅保留 Esc 与 C 取色
        let draggingSelecting = OverlayShortcutContext(phase: .selecting, mode: .standard, isDragging: true)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.escape, modifiers: [], context: draggingSelecting) == .cancel)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.c, modifiers: [], context: draggingSelecting) == .copyPixelColor)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.o, modifiers: [], context: draggingSelecting) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.return, modifiers: [], context: draggingSelecting) == nil)

        // 6. 直达模式（如 .ocr）屏蔽标注工具与保存面板，但支持 Esc / Return / ⌘C / ⌘A / C 取色与同模式确认键
        let directOCR = OverlayShortcutContext(phase: .selecting, mode: .ocr)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.escape, modifiers: [], context: directOCR) == .cancel)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.return, modifiers: [], context: directOCR) == .confirmCopy)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.a, modifiers: .command, context: directOCR) == .selectFullScreen)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.o, modifiers: [], context: directOCR) == .confirmCopy)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.c, modifiers: [], context: directOCR) == .copyPixelColor)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.num1, modifiers: [], context: directOCR) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.d, modifiers: [], context: directOCR) == nil)
        #expect(OverlayShortcutResolver.resolve(keyCode: HotKeyDescriptor.KeyCode.s, modifiers: .command, context: directOCR) == nil)

        // 7. 速查表目录非空且涵盖主要分组
        #expect(OverlayShortcutCatalog.sections.count == 3)
        #expect(OverlayShortcutCatalog.sections.allSatisfy { !$0.items.isEmpty })
    }
}
