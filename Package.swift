// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftAgentHarness",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2)
    ],
    products: [
        .library(
            name: "SwiftAgentHarness",
            targets: ["SwiftAgentHarness"]
        ),
        .library(
            name: "SwiftAgentHarnessProviders",
            targets: ["SwiftAgentHarnessProviders"]
        ),
        .library(
            name: "SwiftAgentHarnessComputerUseMac",
            targets: ["SwiftAgentHarnessComputerUseMac"]
        ),
    ],
    dependencies: [
        // .package(url: "https://github.com/JamieScanlon/SwiftAgentKit.git", revision: "6a5c5b642273da98c7a995015f84c81fd58196c8"),
        .package(url: "https://github.com/JamieScanlon/SwiftAgentKit.git", from: "0.26.0"),
        // .package(url: "https://github.com/JamieScanlon/SwiftAgentKit.git", revision: "59f20badfafea33a71150445e6e1e55f273eca93"),
        .package(url: "https://github.com/JamieScanlon/OllamaKit.git", from: "1.0.8"),
    //    .package(url: "https://github.com/JamieScanlon/OllamaKit.git", revision: "56f78f94c1684bffd2bf61d62f4eb539cd04645f"),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.121.4"),
        .package(url: "https://github.com/vapor/jwt-kit.git", from: "5.0.0"),
        .package(url: "https://github.com/swiftwasm/WasmKit.git", from: "0.5.1"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.99.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.19.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.7.0"),
    ],
    targets: [
        .target(
            name: "SwiftAgentHarness",
            dependencies: [
                .product(name: "OllamaKit", package: "OllamaKit"),
                .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitOrchestrator", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitSkills", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitMCP", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitA2A", package: "SwiftAgentKit"),
                .product(name: "JWTKit", package: "jwt-kit"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "WasmKit", package: "WasmKit"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ],
            resources: [
                .process("Backends/ExecutionEnvironments/manifests"),
                .copy("Core/ToolSystem/CodeMode/Engine/quickjs-codemode.wasm"),
            ]
        ),
        .target(
            name: "SwiftAgentHarnessProviders",
            dependencies: [
                "SwiftAgentHarness",
                .product(name: "OllamaKit", package: "OllamaKit"),
                .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            ],
            resources: [
                .process("manifests"),
                .process("catalogs"),
            ]
        ),
        // macOS display-target drivers (ScreenCaptureKit, Accessibility, input events). Linked only by hosts;
        // the harness library stays free of these frameworks.
        .target(
            name: "SwiftAgentHarnessComputerUseMac",
            dependencies: ["SwiftAgentHarness"]
        ),
        .testTarget(
            name: "SwiftAgentHarnessComputerUseMacTests",
            dependencies: ["SwiftAgentHarnessComputerUseMac", "SwiftAgentHarness"]
        ),
        .testTarget(
            name: "SwiftAgentHarnessTests",
            dependencies: [
                "SwiftAgentHarness",
                "SwiftAgentHarnessProviders",
                .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitOrchestrator", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitSkills", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitMCP", package: "SwiftAgentKit"),
                .product(name: "SwiftAgentKitA2A", package: "SwiftAgentKit"),
                .product(name: "VaporTesting", package: "vapor"),
            ],
            resources: [
                .copy("Resources/PromptConfig.json"),
            ]
        ),
    ]
)
