import Foundation
import Observation

// MARK: - 应用偏好存储

/// 应用设置持久化协议。
@MainActor
public protocol SettingsStoring: AnyObject {
    var settings: AppSettings { get set }
    func update(_ transform: (inout AppSettings) -> Void)
    func resetToDefaults()
}

/// 基于 UserDefaults 的可观察应用设置存储。
@MainActor
@Observable
public final class UserDefaultsSettingsStore: SettingsStoring {
    @ObservationIgnored
    private let userDefaults: UserDefaults
    @ObservationIgnored
    private let storageKey: String

    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            persist(settings)
        }
    }

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "dev.blink.app.settings.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.settings = Self.load(from: userDefaults, key: storageKey)
    }

    public func update(_ transform: (inout AppSettings) -> Void) {
        var draft = settings
        transform(&draft)
        settings = draft
    }

    public func resetToDefaults() {
        settings = AppSettings()
    }

    private static func load(from userDefaults: UserDefaults, key: String) -> AppSettings {
        guard let data = userDefaults.data(forKey: key) else {
            return AppSettings()
        }
        do {
            return try JSONDecoder().decode(AppSettings.self, from: data)
        } catch {
            BlinkLog.app.error("failed to decode app settings: \(error.localizedDescription)")
            return AppSettings()
        }
    }

    private func persist(_ value: AppSettings) {
        do {
            let data = try JSONEncoder().encode(value)
            userDefaults.set(data, forKey: storageKey)
        } catch {
            BlinkLog.app.error("failed to encode app settings: \(error.localizedDescription)")
        }
    }
}

// MARK: - Prompt 预设持久化存储

/// Prompt 预设文件结构（带版本字段便于后续迁移）。
private struct PromptPresetEnvelope: Sendable, Codable {
    let schemaVersion: Int
    var presets: [PromptPreset]
}

/// Prompt 预设模板存储（持久化到 Application Support/Blink/presets.json）。
@MainActor
@Observable
public final class PromptPresetStore {
    public nonisolated static let currentSchemaVersion = 1

    /// 通用隐私内置预设固定 ID。
    public nonisolated static let generalPrivacyPresetID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    /// 开发者内置预设固定 ID。
    public nonisolated static let developerPresetID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    /// 聊天记录内置预设固定 ID。
    public nonisolated static let chatHistoryPresetID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!
    /// 财务票据内置预设固定 ID。
    public nonisolated static let financialReceiptPresetID = UUID(uuidString: "10000000-0000-4000-8000-000000000004")!

    /// 四套内置中文默认预设。
    public nonisolated static let builtInPresets: [PromptPreset] = [
        PromptPreset(
            id: generalPrivacyPresetID,
            name: "通用隐私",
            body: "识别并打码常见个人隐私信息，包括真实姓名、手机号、电子邮箱、身份证号、家庭或办公地址、银行卡号、账号密码及各类密钥凭证。",
            categories: [
                .face, .barcode, .personName, .address,
                .phone, .email, .idNumber, .financial, .credential,
            ],
            isBuiltIn: true
        ),
        PromptPreset(
            id: developerPresetID,
            name: "开发者",
            body: "面向代码、终端与运维界面截图，重点打码 API Key、Access Token、私钥、登录密码、内部域名、内网 IP 地址、数据库连接串及本地路径中的用户名。",
            categories: [
                .credential, .internalHost, .email, .organization,
            ],
            isBuiltIn: true
        ),
        PromptPreset(
            id: chatHistoryPresetID,
            name: "聊天记录",
            body: "面向即时通讯与社交软件截图，重点打码联系人真实姓名或可识别昵称、头像人脸、手机号、社交账号、收货地址及对话中提及的个人敏感细节。",
            categories: [
                .face, .personName, .phone, .email, .address, .organization,
            ],
            isBuiltIn: true
        ),
        PromptPreset(
            id: financialReceiptPresetID,
            name: "财务票据",
            body: "面向发票、账单、转账凭证与合同截图，重点打码银行卡号、支付账号、交易流水号、纳税人识别号、身份证号、收付款方主体及二维码。",
            categories: [
                .financial, .idNumber, .personName, .phone, .address, .organization, .barcode,
            ],
            isBuiltIn: true
        ),
    ]

    public private(set) var presets: [PromptPreset]

    @ObservationIgnored
    public let storageURL: URL

    public init(
        directoryURL: URL? = nil,
        fileName: String = "presets.json"
    ) {
        let baseDir = directoryURL ?? Self.defaultDirectoryURL()
        self.storageURL = baseDir.appendingPathComponent(fileName, isDirectory: false)
        self.presets = Self.builtInPresets
        loadInitialPresets()
    }

    /// 按 ID 查找预设。
    public func preset(withID id: UUID) -> PromptPreset? {
        presets.first { $0.id == id }
    }

    /// 新增预设并持久化。
    public func add(_ preset: PromptPreset) {
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        persistSafely()
    }

    /// 更新已有预设并持久化。
    public func update(_ preset: PromptPreset) {
        guard let index = presets.firstIndex(where: { $0.id == preset.id }) else {
            return
        }
        presets[index] = preset
        persistSafely()
    }

    /// 删除指定预设并持久化。
    public func delete(id: UUID) {
        presets.removeAll { $0.id == id }
        persistSafely()
    }

    /// 重置全部内置预设为默认内容，同时保留用户自定义预设。
    public func resetBuiltInPresets() {
        let builtInIDs = Set(Self.builtInPresets.map(\.id))
        let customPresets = presets.filter { !$0.isBuiltIn && !builtInIDs.contains($0.id) }
        presets = Self.builtInPresets + customPresets
        persistSafely()
    }

    /// 从磁盘重新加载预设。
    public func reload() throws {
        let data = try Data(contentsOf: storageURL)
        let envelope = try JSONDecoder().decode(PromptPresetEnvelope.self, from: data)
        presets = envelope.presets
    }

    /// 显式将当前预设持久化到磁盘。
    public func save() throws {
        let directory = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let envelope = PromptPresetEnvelope(
            schemaVersion: Self.currentSchemaVersion,
            presets: presets
        )
        let data = try encoder.encode(envelope)
        try data.write(to: storageURL, options: [.atomic])
    }

    private func loadInitialPresets() {
        guard FileManager.default.fileExists(atPath: storageURL.path(percentEncoded: false)) else {
            presets = Self.builtInPresets
            persistSafely()
            return
        }

        do {
            try reload()
            if presets.isEmpty {
                presets = Self.builtInPresets
                persistSafely()
            }
        } catch {
            BlinkLog.app.error("failed to load prompt presets: \(error.localizedDescription)")
            presets = Self.builtInPresets
        }
    }

    private func persistSafely() {
        do {
            try save()
        } catch {
            BlinkLog.app.error("failed to save prompt presets: \(error.localizedDescription)")
        }
    }

    private static func defaultDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Blink", isDirectory: true)
    }
}
