// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LiteEdit",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "LiteEdit", targets: ["LiteEditApp"]),
        .library(name: "LiteEditGit", targets: ["LiteEditGit"]),
    ],
    targets: [
        .target(name: "LiteEditCore"),
        .target(name: "LiteEditSyntax", dependencies: ["LiteEditCore"]),
        .target(name: "LiteEditEditor", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .target(name: "LiteEditGit", dependencies: ["LiteEditCore"]),
        .executableTarget(name: "LiteEditApp", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditGit"]),
        .testTarget(name: "CoreTests", dependencies: ["LiteEditCore"]),
        .testTarget(name: "GitTests", dependencies: ["LiteEditCore", "LiteEditGit"]),
        .testTarget(name: "SyntaxTests", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .testTarget(name: "EditorTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor"]),
    ]
)
