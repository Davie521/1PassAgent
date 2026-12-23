// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "1PassAgent",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "1passagent", targets: ["PassAgentCLI"]),
        .executable(name: "1passagent-card", targets: ["PurposeCard"]),
        .executable(name: "1passagent-keychain", targets: ["KeychainHelper"]),
    ],
    targets: [
        .target(name: "OpSignature"),
        .target(name: "PassAgentCore", dependencies: ["OpSignature"]),
        .executableTarget(name: "PassAgentCLI", dependencies: ["PassAgentCore"]),
        .target(name: "CardLogic"),
        .executableTarget(name: "PurposeCard", dependencies: ["CardLogic"]),
        .executableTarget(name: "KeychainHelper", dependencies: ["OpSignature"]),

        // Test doubles. They are never installed or released.
        .executableTarget(name: "FakeOp", path: "Tests/FakeOp"),
        .executableTarget(name: "FakeCard", path: "Tests/FakeCard"),

        .testTarget(name: "CoreTests", dependencies: ["PassAgentCore", "CardLogic"]),
        .testTarget(
            name: "RegressionTests",
            dependencies: ["PassAgentCore", "PassAgentCLI", "PurposeCard", "KeychainHelper", "FakeOp", "FakeCard"]
        ),
    ]
)
