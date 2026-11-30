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

// The composition list controls which feature factories and targets ship in the app.
let builtins = [
    "LiteEditPluginProjectSearch", "LiteEditPluginExplorer", "LiteEditPluginMediaPreview",
    "LiteEditPluginShell", "LiteEditPluginSourceControl", "LiteEditPluginLanguageSupport",
]
let builtinDependencies: [Target.Dependency] = builtins.map { .target(name: $0) }
let builtinDefines: [SwiftSetting] = builtins.map { .define($0) }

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
        .target(name: "LiteEditEditor", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .target(name: "LiteEditGit", dependencies: ["LiteEditCore"]),
        .target(name: "LiteEditLSP", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .target(name: "LiteEditCLIProtocol"),
        .executableTarget(name: "LiteEditCLI", dependencies: ["LiteEditCLIProtocol"], linkerSettings: [
            // The helper is an executable: only its entry point needs exporting.
            .unsafeFlags(["-Xlinker", "-dead_strip", "-Xlinker", "-exported_symbol", "-Xlinker", "_main"],
                         .when(configuration: .release)),
        ]),
        .target(name: "LiteEditPluginAPI", dependencies: ["LiteEditCore"], resources: [.process("Resources")]),
        .target(name: "LiteEditWorkspaceUI", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI"]),
        .target(name: "LiteEditPluginProjectSearch", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"]),
        .target(name: "LiteEditPluginExplorer", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"]),
        .target(name: "LiteEditPluginMediaPreview", dependencies: [
            "LiteEditCore", "LiteEditEditor", "LiteEditSyntax", "LiteEditPluginAPI", "LiteEditWorkspaceUI",
        ]),
        .target(name: "LiteEditPluginShell", dependencies: ["LiteEditCore", "LiteEditCLIProtocol", "LiteEditPluginAPI", "LiteEditWorkspaceUI"]),
        .target(name: "LiteEditPluginSourceControl", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditGit", "LiteEditPluginAPI", "LiteEditWorkspaceUI"]),
        .target(name: "LiteEditPluginLanguageSupport", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditLSP", "LiteEditSyntax", "LiteEditPluginAPI", "LiteEditWorkspaceUI"]),
        .target(name: "LiteEditBuiltins", dependencies: ["LiteEditCore", "LiteEditPluginAPI", "LiteEditWorkspaceUI"] + builtinDependencies, swiftSettings: builtinDefines),
        .executableTarget(name: "LiteEditApp", dependencies: [
            "LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI", "LiteEditBuiltins",
        ], linkerSettings: [
            // SwiftPM targets link into the executable. No plugin needs a dynamic symbol export.
            .unsafeFlags(["-Xlinker", "-dead_strip", "-Xlinker", "-exported_symbol", "-Xlinker", "_main"],
                         .when(configuration: .release)),
        ]),
        .testTarget(name: "AppTests", dependencies: [
            "LiteEditApp", "LiteEditCore", "LiteEditEditor", "LiteEditGit", "LiteEditLSP", "LiteEditCLIProtocol", "LiteEditPluginAPI", "LiteEditWorkspaceUI",
        ] + builtinDependencies),
        .testTarget(name: "CoreTests", dependencies: ["LiteEditCore", "LiteEditCLIProtocol"]),
        .testTarget(name: "GitTests", dependencies: ["LiteEditCore", "LiteEditGit"]),
        .testTarget(name: "SyntaxTests", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .testTarget(name: "EditorTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor"]),
        .testTarget(name: "LSPTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditLSP"]),
    ]
)
