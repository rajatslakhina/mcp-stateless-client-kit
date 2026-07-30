// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MCPStatelessClient",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Pure Swift/Foundation protocol core. No UI, no app target — deliberately
        // buildable and testable on any platform, including headless Linux CI.
        .library(name: "MCPStatelessClient", targets: ["MCPStatelessClient"]),
        // SwiftUI surface layered on top of the core. Apple platforms only.
        .library(name: "MCPStatelessClientUI", targets: ["MCPStatelessClientUI"]),
    ],
    targets: [
        .target(
            name: "MCPStatelessClient",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPStatelessClientUI",
            dependencies: ["MCPStatelessClient"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPStatelessClientTests",
            dependencies: ["MCPStatelessClient"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
