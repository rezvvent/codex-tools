// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CodexSwitchboard",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SwitchboardCore", targets: ["SwitchboardCore"]),
        .library(name: "SwitchboardUI", targets: ["SwitchboardUI"]),
        .executable(name: "SwitchboardApp", targets: ["SwitchboardApp"]),
        .executable(name: "codex-switchboard", targets: ["SwitchboardCLI"]),
        .executable(name: "switchboard-gateway", targets: ["GatewayHeadless"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.3"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.37.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.3.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.8")
    ],
    targets: [
        .target(name: "Domain"),
        .target(name: "Storage", dependencies: ["Domain", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "CodexRuntime", dependencies: ["Domain", "Storage"]),
        .target(name: "ProfileService", dependencies: ["Domain", "Storage", "CodexRuntime"]),
        .target(name: "QuotaService", dependencies: ["Domain", "Storage", "CodexRuntime", "ProfileService"]),
        .target(name: "SessionCoordinator", dependencies: ["Domain", "Storage", "CodexRuntime", "ProfileService"]),
        .target(name: "Gateway", dependencies: [
            "Domain", .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSL", package: "swift-nio-ssl"),
            .product(name: "AsyncHTTPClient", package: "async-http-client")
        ]),
        .target(name: "SwitchboardCore", dependencies: [
            "Domain", "Storage", "CodexRuntime", "ProfileService", "QuotaService", "SessionCoordinator", "Gateway"
        ]),
        .target(name: "SwitchboardUI", dependencies: ["SwitchboardCore", "Domain", "Storage", "CodexRuntime", "Gateway", "ProfileService", "QuotaService", "SessionCoordinator"],
                resources: [.process("Resources")],
                swiftSettings: [.defaultIsolation(MainActor.self)]),
        .executableTarget(name: "SwitchboardApp", dependencies: ["SwitchboardUI"]),
        .executableTarget(name: "SwitchboardCLI", dependencies: [
            "SwitchboardCore", "Domain", "Storage", "CodexRuntime", .product(name: "ArgumentParser", package: "swift-argument-parser")
        ]),
        .executableTarget(name: "GatewayHeadless", dependencies: ["Domain", "Gateway"]),
        .testTarget(name: "DomainTests", dependencies: ["Domain", "Storage"]),
        .testTarget(name: "IntegrationTests", dependencies: ["Domain", "Storage", "CodexRuntime", "SwitchboardCore", "Gateway"],
                    resources: [.copy("Fixtures")])
    ],
    swiftLanguageModes: [.v6]
)
