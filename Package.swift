// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LiteEdit",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "LiteEdit", targets: ["LiteEditApp"])],
    targets: [
        .target(name: "LiteEditCore"),
        .target(name: "LiteEditSyntax", dependencies: ["LiteEditCore"]),
        .target(name: "LiteEditEditor", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .executableTarget(name: "LiteEditApp", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor"]),
        .testTarget(name: "CoreTests", dependencies: ["LiteEditCore"]),
        .testTarget(name: "SyntaxTests", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .testTarget(name: "EditorTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor"]),
    ]
)
