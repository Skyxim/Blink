import ProjectDescription
import ProjectDescriptionHelpers

// MARK: - 模块目标定义（Phase 4 的 MosaRedactionMLX 将在此处扩展）

let mosaCore = MosaModule.framework(
    name: "MosaCore",
    mainActorDefault: false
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
    ]
)

let mosaRedactionTests = MosaModule.unitTests(
    for: "MosaRedaction",
    mainActorDefault: false
)

let mosaUI = MosaModule.framework(
    name: "MosaUI",
    mainActorDefault: true,
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaCapture"),
        .target(name: "MosaCanvas"),
        .target(name: "MosaRedaction"),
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
        "LSUIElement": true,
        "LSMinimumSystemVersion": "26.0",
        "NSHumanReadableCopyright": "Mosa",
    ]),
    sources: ["App/Sources/**"],
    entitlements: .file(path: "App/Mosa.entitlements"),
    dependencies: [
        .target(name: "MosaCore"),
        .target(name: "MosaCapture"),
        .target(name: "MosaCanvas"),
        .target(name: "MosaRedaction"),
        .target(name: "MosaUI"),
    ],
    settings: .settings(
        base: MosaModule.baseSettings(mainActorDefault: true).merging([
            "ENABLE_HARDENED_RUNTIME": "YES",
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
        mosaCore,
        mosaCoreTests,
        mosaCanvasTests,
        mosaRedactionTests,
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
            ]),
            runAction: .runAction(executable: "Mosa")
        ),
    ]
)
