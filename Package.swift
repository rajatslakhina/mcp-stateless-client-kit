// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MCPStatelessClient",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // The only thing a real consumer needs. Pure Swift/Foundation protocol core: no
        // UI, no fakes, no app target — buildable and testable on any platform, including
        // headless Linux CI.
        .library(name: "MCPStatelessClient", targets: ["MCPStatelessClient"]),
        // Fakes and demo orchestration. Deliberately a SEPARATE product so a simulated
        // server and a token-minting test double never end up linked into a shipping app
        // just because they were convenient to reach.
        .library(name: "MCPStatelessClientHarness", targets: ["MCPStatelessClientHarness"]),
        // The demo surface. Apple platforms only, and not a component library.
        .library(name: "MCPStatelessClientUI", targets: ["MCPStatelessClientUI"]),
    ],
    targets: [
        .target(
            name: "MCPStatelessClient",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPStatelessClientHarness",
            dependencies: ["MCPStatelessClient"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPStatelessClientUI",
            dependencies: ["MCPStatelessClient", "MCPStatelessClientHarness"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPStatelessClientTests",
            dependencies: ["MCPStatelessClient", "MCPStatelessClientHarness"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
