// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "sim-use",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "sim-use", targets: ["sim-use"]),
    ],
    targets: [
        .plugin(
            name: "EmbedRunner",
            capability: .buildTool()
        ),
        .executableTarget(
            name: "sim-use",
            path: "Sources/CLI",
            plugins: [.plugin(name: "EmbedRunner")]
        ),
    ]
)
