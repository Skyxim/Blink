import ProjectDescription

/// Blink 工程共享的默认构建参数与目标工厂。
public enum BlinkModule {
    public static let bundlePrefix = "dev.blink.app"
    public static let deploymentTarget: DeploymentTargets = .macOS("26.0")

    /// 通用 Swift 6 与 arm64 构建设置。
    public static func baseSettings(mainActorDefault: Bool) -> SettingsDictionary {
        var settings: SettingsDictionary = [
            "ARCHS": "arm64",
            "SWIFT_VERSION": "6.0",
            "SWIFT_STRICT_CONCURRENCY": "complete",
            "MACOSX_DEPLOYMENT_TARGET": "26.0",
            "CODE_SIGN_IDENTITY": "-",
            "CODE_SIGNING_REQUIRED": "NO",
        ]
        settings["SWIFT_DEFAULT_ACTOR_ISOLATION"] = mainActorDefault ? "MainActor" : "nonisolated"
        return settings
    }

    /// 创建模块静态框架目标。
    public static func framework(
        name: String,
        mainActorDefault: Bool = false,
        dependencies: [TargetDependency] = []
    ) -> Target {
        .target(
            name: name,
            destinations: .macOS,
            product: .staticFramework,
            bundleId: "\(bundlePrefix).\(name.lowercased())",
            deploymentTargets: deploymentTarget,
            sources: ["Modules/\(name)/Sources/**"],
            dependencies: dependencies,
            settings: .settings(base: baseSettings(mainActorDefault: mainActorDefault))
        )
    }

    /// 创建模块单元测试目标。
    public static func unitTests(
        for moduleName: String,
        mainActorDefault: Bool = false,
        dependencies: [TargetDependency] = []
    ) -> Target {
        .target(
            name: "\(moduleName)Tests",
            destinations: .macOS,
            product: .unitTests,
            bundleId: "\(bundlePrefix).\(moduleName.lowercased()).tests",
            deploymentTargets: deploymentTarget,
            sources: ["Modules/\(moduleName)/Tests/**"],
            dependencies: [.target(name: moduleName)] + dependencies,
            settings: .settings(base: baseSettings(mainActorDefault: mainActorDefault))
        )
    }
}
