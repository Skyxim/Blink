import ProjectDescription
import ProjectDescriptionHelpers

// MARK: - 模块目标定义（Phase 4 的 MosaRedactionMLX 将在此处扩展）

let mosaCore = MosaModule.framework(
    name: "MosaCore",
    mainActorDefault: false,
    dependencies: [
        .sdk(name: "Security", type: .framework),
    ]
)

let mosaCoreTests = MosaModule.unitTests(
    for: "MosaCore",
    mainActorDefault: false
)

let mosaCapture = MosaModule.framework(
    name: "MosaCapture",
    mainActorDefault: false,
    dependencies: [
        .target(name: "MosaCore"),
        .sdk(name: "ScreenCaptureKit", type: .framework),
        .sdk(name: "Carbon", type: .framework),
        .sdk(name: "ApplicationServices", type: .framework),
    ]
)

let mosaCanvas = MosaModule.framework(
    name: "MosaCanvas",
    mainActorDefault: true,
    dependencies: [
        .target(name: "MosaCore"),
        .sdk(name: "CoreImage", type: .framework),
        .sdk(name: "Metal", type: .framework),
        .sdk(name: "UniformTypeIdentifiers", type: .framework),
    ]
)

let mosaCanvasTests = MosaModule.unitTests(
    for: "MosaCanvas",
    mainActorDefault: true
)

let mosaRedaction = MosaModule.framework(
    name: "MosaRedaction",
    mainActorDefault: false,
    dependencies: [
        .target(name: "MosaCore"),
        .sdk(name: "Vision", type: .framework),
        .sdk(name: "NaturalLanguage", type: .framework),
        .sdk(name: "FoundationModels", type: .framework),
    ]
)

let mosaRedactionTests = MosaModule.unitTests(
    for: "MosaRedaction",
    mainActorDefault: false
)

let mosaRedactionMLX = MosaModule.framework(
    name: "MosaRedactionMLX",
    mainActorDefault: false,
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaRedaction"),
        .external(name: "MLXLLM"),
        .external(name: "MLXLMCommon"),
        .external(name: "MLX"),
        .external(name: "Hub"),
    ]
)

let mosaRedactionMLXTests = MosaModule.unitTests(
    for: "MosaRedactionMLX",
    mainActorDefault: false,
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaRedaction"),
    ]
)

let mosaUI = MosaModule.framework(
    name: "MosaUI",
    mainActorDefault: true,
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaCapture"),
        .target(name: "MosaCanvas"),
        .target(name: "MosaRedaction"),
        .sdk(name: "ServiceManagement", type: .framework),
        .sdk(name: "UniformTypeIdentifiers", type: .framework),
        .sdk(name: "QuartzCore", type: .framework),
    ]
)

let mosaApp: Target = .target(
    name: "Mosa",
    destinations: .macOS,
    product: .app,
    bundleId: MosaModule.bundlePrefix,
    deploymentTargets: MosaModule.deploymentTarget,
    infoPlist: .extendingDefault(with: [
        "CFBundleDisplayName": "Mosa",
        "LSApplicationCategoryType": "public.app-category.utilities",
        "LSUIElement": true,
        "LSMinimumSystemVersion": "26.0",
        "NSHumanReadableCopyright": "Mosa",
    ]),
    sources: ["App/Sources/**"],
    resources: ["App/Resources/**"],
    entitlements: .file(path: "App/Mosa.entitlements"),
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaCapture"),
        .target(name: "MosaCanvas"),
        .target(name: "MosaRedaction"),
        .target(name: "MosaRedactionMLX"),
        .target(name: "MosaUI"),
    ],
    settings: .settings(
        base: MosaModule.baseSettings(mainActorDefault: true).merging([
            "ENABLE_HARDENED_RUNTIME": "YES",
            "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
            "PRODUCT_NAME": "Mosa",
            "MARKETING_VERSION": "0.1.0",
            "CURRENT_PROJECT_VERSION": "1",
        ]) { _, new in new }
    )
)

// MARK: - 工程定义

let project = Project(
    name: "Mosa",
    options: .options(
        defaultKnownRegions: ["zh-Hans", "en"],
        developmentRegion: "zh-Hans"
    ),
    targets: [
        mosaApp,
        mosaUI,
        mosaCanvas,
        mosaCapture,
        mosaRedaction,
        mosaRedactionMLX,
        mosaCore,
        mosaCoreTests,
        mosaCanvasTests,
        mosaRedactionTests,
        mosaRedactionMLXTests,
    ],
    schemes: [
        .scheme(
            name: "Mosa",
            shared: true,
            buildAction: .buildAction(targets: ["Mosa"]),
            testAction: .targets([
                "MosaCoreTests",
                "MosaCanvasTests",
                "MosaRedactionTests",
                "MosaRedactionMLXTests",
            ]),
            runAction: .runAction(executable: "Mosa")
        ),
    ]
)
