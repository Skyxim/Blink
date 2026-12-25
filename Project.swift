import ProjectDescription
import ProjectDescriptionHelpers

// MARK: - 模块目标定义（Phase 4 的 BlinkRedactionMLX 将在此处扩展）

let blinkCore = BlinkModule.framework(
    name: "BlinkCore",
    mainActorDefault: false,
    dependencies: [
        .sdk(name: "Security", type: .framework),
    ]
)

let blinkCoreTests = BlinkModule.unitTests(
    for: "BlinkCore",
    mainActorDefault: false
)

let blinkCapture = BlinkModule.framework(
    name: "BlinkCapture",
    mainActorDefault: false,
    dependencies: [
        .target(name: "BlinkCore"),
        .sdk(name: "ScreenCaptureKit", type: .framework),
        .sdk(name: "Carbon", type: .framework),
        .sdk(name: "ApplicationServices", type: .framework),
    ]
)

let blinkCanvas = BlinkModule.framework(
    name: "BlinkCanvas",
    mainActorDefault: true,
    dependencies: [
        .target(name: "BlinkCore"),
        .sdk(name: "CoreImage", type: .framework),
        .sdk(name: "Metal", type: .framework),
        .sdk(name: "UniformTypeIdentifiers", type: .framework),
    ]
)

let blinkCanvasTests = BlinkModule.unitTests(
    for: "BlinkCanvas",
    mainActorDefault: true
)

let blinkRedaction = BlinkModule.framework(
    name: "BlinkRedaction",
    mainActorDefault: false,
    dependencies: [
        .target(name: "BlinkCore"),
        .sdk(name: "Vision", type: .framework),
        .sdk(name: "NaturalLanguage", type: .framework),
        .sdk(name: "FoundationModels", type: .framework),
    ]
)

let blinkRedactionTests = BlinkModule.unitTests(
    for: "BlinkRedaction",
    mainActorDefault: false
)

let blinkRedactionMLX = BlinkModule.framework(
    name: "BlinkRedactionMLX",
    mainActorDefault: false,
    dependencies: [
        .target(name: "BlinkCore"),
        .target(name: "BlinkRedaction"),
        .external(name: "MLXLLM"),
        .external(name: "MLXLMCommon"),
        .external(name: "MLX"),
        .external(name: "Hub"),
    ]
)

let blinkRedactionMLXTests = BlinkModule.unitTests(
    for: "BlinkRedactionMLX",
    mainActorDefault: false,
    dependencies: [
        .target(name: "BlinkCore"),
        .target(name: "BlinkRedaction"),
    ]
)

let blinkUI = BlinkModule.framework(
    name: "BlinkUI",
    mainActorDefault: true,
    dependencies: [
        .target(name: "BlinkCore"),
        .target(name: "BlinkCapture"),
        .target(name: "BlinkCanvas"),
        .target(name: "BlinkRedaction"),
        .sdk(name: "ServiceManagement", type: .framework),
        .sdk(name: "UniformTypeIdentifiers", type: .framework),
        .sdk(name: "QuartzCore", type: .framework),
    ]
)

let blinkUITests = BlinkModule.unitTests(
    for: "BlinkUI",
    mainActorDefault: true
)

let blinkApp: Target = .target(
    name: "Blink",
    destinations: .macOS,
    product: .app,
    bundleId: BlinkModule.bundlePrefix,
    deploymentTargets: BlinkModule.deploymentTarget,
    infoPlist: .extendingDefault(with: [
        "CFBundleDisplayName": "Blink",
        "LSApplicationCategoryType": "public.app-category.utilities",
        "LSUIElement": true,
        "LSMinimumSystemVersion": "26.0",
        "NSHumanReadableCopyright": "Blink",
    ]),
    sources: ["App/Sources/**"],
    resources: ["App/Resources/**"],
    entitlements: .file(path: "App/Blink.entitlements"),
    dependencies: [
        .target(name: "BlinkCore"),
        .target(name: "BlinkCapture"),
        .target(name: "BlinkCanvas"),
        .target(name: "BlinkRedaction"),
        .target(name: "BlinkRedactionMLX"),
        .target(name: "BlinkUI"),
    ],
    settings: .settings(
        base: BlinkModule.baseSettings(mainActorDefault: true).merging([
            "ENABLE_HARDENED_RUNTIME": "YES",
            "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
            "PRODUCT_NAME": "Blink",
            "MARKETING_VERSION": "0.1.1",
            "CURRENT_PROJECT_VERSION": "2",
        ]) { _, new in new }
    )
)

// MARK: - 工程定义

let project = Project(
    name: "Blink",
    options: .options(
        defaultKnownRegions: ["zh-Hans", "en"],
        developmentRegion: "zh-Hans"
    ),
    targets: [
        blinkApp,
        blinkUI,
        blinkCanvas,
        blinkCapture,
        blinkRedaction,
        blinkRedactionMLX,
        blinkCore,
        blinkCoreTests,
        blinkCanvasTests,
        blinkUITests,
        blinkRedactionTests,
        blinkRedactionMLXTests,
    ],
    schemes: [
        .scheme(
            name: "Blink",
            shared: true,
            buildAction: .buildAction(targets: ["Blink"]),
            testAction: .targets([
                "BlinkCoreTests",
                "BlinkCanvasTests",
                "BlinkUITests",
                "BlinkRedactionTests",
                "BlinkRedactionMLXTests",
            ]),
            runAction: .runAction(executable: "Blink")
        ),
        .scheme(
            name: "BlinkInteractionTests",
            shared: true,
            buildAction: .buildAction(targets: ["BlinkUI"]),
            testAction: .targets(["BlinkUITests", "BlinkCanvasTests"])
        ),
    ]
)
