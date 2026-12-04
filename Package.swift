// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TokenBar",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "TokenBar", targets: ["TokenBar"])],
    targets: [
        .target(name: "TokenBarWidgetShared", path: "Shared", resources: [.process("providers.json")]),
        .executableTarget(name: "TokenBar", dependencies: ["TokenBarWidgetShared"], plugins: [.plugin(name: "GenerateBrandLogoPaths")]),
        .executableTarget(name: "GenerateBrandLogoPathsTool", path: "Tools/GenerateBrandLogoPaths"),
        .plugin(name: "GenerateBrandLogoPaths", capability: .buildTool(), dependencies: ["GenerateBrandLogoPathsTool"]),
        .testTarget(name: "TokenBarTests", dependencies: ["TokenBar", "TokenBarWidgetShared"])
    ]
)
