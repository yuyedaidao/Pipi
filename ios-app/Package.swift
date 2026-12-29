// swift-tools-version: 6.2
// Pipi 核心纯 Swift 本地包（单向依赖，支持 macOS 26 无模拟器运行 swift test 与 iOS 26 真机/模拟器构建）

import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "PipiCore",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(name: "PipiProtocol", targets: ["PipiProtocol"]),
        .library(name: "PipiCrypto", targets: ["PipiCrypto"]),
        .library(name: "PipiStorage", targets: ["PipiStorage"]),
        .library(name: "PipiNetwork", targets: ["PipiNetwork"]),
        .library(name: "PipiMarkdown", targets: ["PipiMarkdown"]),
        .library(name: "PipiRuntime", targets: ["PipiRuntime"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.0"),
    ],
    targets: [
        // 1. 协议层（零外部依赖）
        .target(
            name: "PipiProtocol",
            swiftSettings: swiftSettings
        ),
        // 2. 密码学引擎（依赖 PipiProtocol + Apple CryptoKit）
        .target(
            name: "PipiCrypto",
            dependencies: ["PipiProtocol"],
            swiftSettings: swiftSettings
        ),
        // 3. 安全与持久化存储层（依赖 PipiProtocol + Apple Security）
        .target(
            name: "PipiStorage",
            dependencies: ["PipiProtocol"],
            swiftSettings: swiftSettings
        ),
        // 4. 网络传输、配对与诊断层（依赖上述三层）
        .target(
            name: "PipiNetwork",
            dependencies: [
                "PipiProtocol",
                "PipiCrypto",
                "PipiStorage",
            ],
            swiftSettings: swiftSettings
        ),
        // 5. Plan Markdown 分块解析器（内部封装 swift-markdown，对外仅暴露 Sendable 模型）
        .target(
            name: "PipiMarkdown",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
            ],
            swiftSettings: swiftSettings
        ),
        // 6. 运行时编排层（33ms DeltaCoalescer + 会话流状态机 + 跨主机协调器）
        .target(
            name: "PipiRuntime",
            dependencies: [
                "PipiProtocol",
                "PipiStorage",
                "PipiNetwork",
                "PipiMarkdown",
            ],
            swiftSettings: swiftSettings
        ),

        // --- Swift Testing 单元测试套件 ---
        .testTarget(
            name: "PipiProtocolTests",
            dependencies: ["PipiProtocol"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "PipiCryptoTests",
            dependencies: ["PipiCrypto", "PipiProtocol"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "PipiStorageTests",
            dependencies: ["PipiStorage", "PipiProtocol"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "PipiNetworkTests",
            dependencies: [
                "PipiNetwork",
                "PipiCrypto",
                "PipiStorage",
                "PipiProtocol",
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "PipiMarkdownTests",
            dependencies: ["PipiMarkdown"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "PipiRuntimeTests",
            dependencies: [
                "PipiRuntime",
                "PipiMarkdown",
                "PipiNetwork",
                "PipiStorage",
                "PipiProtocol",
            ],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
