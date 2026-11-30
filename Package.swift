// swift-tools-version: 5.9
import PackageDescription

func grammar(
    _ name: String, path: String, sourceDirectory: String = "src",
    headers: String, hasScanner: Bool = true
) -> Target {
    let names = hasScanner ? ["parser.c", "scanner.c"] : ["parser.c"]
    return .target(name: name, path: "Vendor/" + path,
                   sources: names.map { sourceDirectory + "/" + $0 },
                   publicHeadersPath: headers, cSettings: [.headerSearchPath(sourceDirectory)])
}

let package = Package(
    name: "LiteEdit",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "LiteEdit", targets: ["LiteEditApp"]),
        .executable(name: "lite", targets: ["LiteEditCLI"]),
        .library(name: "LiteEditGit", targets: ["LiteEditGit"]),
    ],
    targets: [
        .target(name: "CTreeSitter", path: "Vendor/tree-sitter/lib",
                sources: ["src/lib.c"], publicHeadersPath: "include",
                cSettings: [.headerSearchPath("src")]),
        grammar("CTreeSitterGo", path: "tree-sitter-go",
                headers: "bindings/swift/TreeSitterGo", hasScanner: false),
        grammar("CTreeSitterSwift", path: "tree-sitter-swift", headers: "bindings/swift/TreeSitterSwift"),
        grammar("CTreeSitterRust", path: "tree-sitter-rust", headers: "bindings/swift/TreeSitterRust"),
        grammar("CTreeSitterTypeScript", path: "tree-sitter-typescript", sourceDirectory: "typescript/src",
                headers: "bindings/swift/typescript/TreeSitterTypeScript"),
        grammar("CTreeSitterPython", path: "tree-sitter-python", headers: "bindings/swift/TreeSitterPython"),
        .target(name: "LiteEditCore"),
        .target(name: "LiteEditSyntax", dependencies: [
            "LiteEditCore", "CTreeSitter", "CTreeSitterGo", "CTreeSitterSwift", "CTreeSitterRust",
            "CTreeSitterTypeScript", "CTreeSitterPython",
        ], resources: [.copy("Queries")]),
        .target(name: "LiteEditEditor", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditGit"]),
        .target(name: "LiteEditGit", dependencies: ["LiteEditCore"]),
        .target(name: "LiteEditLSP", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .executableTarget(name: "LiteEditCLI", dependencies: ["LiteEditCore"], linkerSettings: [
            // The helper is an executable: only its entry point needs exporting.
            .unsafeFlags(["-Xlinker", "-dead_strip", "-Xlinker", "-exported_symbol", "-Xlinker", "_main"],
                         .when(configuration: .release)),
        ]),
        .executableTarget(name: "LiteEditApp", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditGit", "LiteEditLSP"],
                          resources: [.process("Resources")]),
        .testTarget(name: "AppTests", dependencies: ["LiteEditApp", "LiteEditCore", "LiteEditEditor", "LiteEditGit", "LiteEditLSP"]),
        .testTarget(name: "CoreTests", dependencies: ["LiteEditCore"]),
        .testTarget(name: "GitTests", dependencies: ["LiteEditCore", "LiteEditGit"]),
        .testTarget(name: "SyntaxTests", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .testTarget(name: "EditorTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditGit"]),
        .testTarget(name: "LSPTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditLSP"]),
    ]
)
