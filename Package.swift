// swift-tools-version: 5.9
import PackageDescription

func grammar(
    _ name: String, path: String, sourceDirectory: String = "src",
    headers: String, hasScanner: Bool = true, externalTables: Bool = false
) -> Target {
    let names = hasScanner ? ["parser.c", "scanner.c"] : ["parser.c"]
    return .target(name: name, dependencies: externalTables ? ["CLiteEditGrammarSupport"] : [],
                   path: "Vendor/" + path, sources: names.map { sourceDirectory + "/" + $0 },
                   publicHeadersPath: headers,
                   cSettings: [.headerSearchPath(sourceDirectory)] + (externalTables ? [.define("LITEEDIT_EXTERNAL_TABLES")] : []),
                   linkerSettings: externalTables ? [
                       .unsafeFlags(["-Xlinker", "-exported_symbol", "-Xlinker", "_liteedit_grammar_v1"]),
                   ] : [])
}

// The composition list controls which feature factories and targets ship in the app.
let builtins: [String] = [
    "LiteEditPluginProjectSearch", "LiteEditPluginExplorer", "LiteEditPluginMediaPreview",
    "LiteEditPluginShell", "LiteEditPluginSourceControl", "LiteEditPluginLanguageSupport",
    "LiteEditPluginReviewWindow",
]
let builtinDependencies: [Target.Dependency] = builtins.map { .target(name: $0) }
let coldRelease: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]
let builtinDefines: [SwiftSetting] = builtins.map { .define($0) }

let package = Package(
    name: "LiteEdit",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "LiteEdit", targets: ["LiteEditApp"]),
        .executable(name: "lite", targets: ["LiteEditCLI"]),
        .library(name: "LiteEditGit", targets: ["LiteEditGit"]),
        .library(name: "LiteEditGrammarSwift", type: .dynamic, targets: ["CTreeSitterSwift"]),
        .library(name: "LiteEditGrammarTypeScript", type: .dynamic, targets: ["CTreeSitterTypeScript"]),
        .library(name: "LiteEditGrammarTSX", type: .dynamic, targets: ["CTreeSitterTSX"]),
    ],
    targets: [
        .target(name: "CTreeSitter", path: "Vendor/tree-sitter/lib",
                sources: ["src/lib.c"], publicHeadersPath: "include",
                cSettings: [.headerSearchPath("src"), .unsafeFlags(["-O3"], .when(configuration: .release))]),
        .target(name: "CLiteEditGrammarSupport", linkerSettings: [.linkedLibrary("compression"), .linkedLibrary("z")]),
        grammar("CTreeSitterGo", path: "tree-sitter-go",
                headers: "bindings/swift/TreeSitterGo", hasScanner: false),
        grammar("CTreeSitterSwift", path: "tree-sitter-swift", headers: "bindings/swift/TreeSitterSwift", externalTables: true),
        grammar("CTreeSitterRust", path: "tree-sitter-rust", headers: "bindings/swift/TreeSitterRust"),
        grammar("CTreeSitterTypeScript", path: "tree-sitter-typescript", sourceDirectory: "typescript/src",
                headers: "bindings/swift/typescript/TreeSitterTypeScript", externalTables: true),
        grammar("CTreeSitterTSX", path: "tree-sitter-typescript", sourceDirectory: "tsx/src",
                headers: "bindings/swift/tsx/TreeSitterTSX", externalTables: true),
        grammar("CTreeSitterPython", path: "tree-sitter-python", headers: "bindings/swift/TreeSitterPython"),
        .target(name: "LiteEditCore", swiftSettings: coldRelease),
        .target(name: "LiteEditSyntax", dependencies: [
            "LiteEditCore", "CTreeSitter", "CTreeSitterGo", "CTreeSitterRust", "CTreeSitterPython",
        ], resources: [.copy("Queries"), .copy("GrammarTables")]),
        .target(name: "LiteEditEditor", dependencies: ["LiteEditCore", "LiteEditSyntax"]),
        .target(name: "LiteEditGit", dependencies: ["LiteEditCore"], swiftSettings: coldRelease),
        .target(name: "LiteEditLSP", dependencies: ["LiteEditCore", "LiteEditSyntax"], swiftSettings: coldRelease),
        .target(name: "LiteEditCLIProtocol", swiftSettings: coldRelease),
        .executableTarget(name: "LiteEditCLI", dependencies: ["LiteEditCLIProtocol"], swiftSettings: coldRelease, linkerSettings: [
            // The helper is an executable: only its entry point needs exporting.
            .unsafeFlags(["-Xlinker", "-dead_strip", "-Xlinker", "-exported_symbol", "-Xlinker", "_main"],
                         .when(configuration: .release)),
        ]),
        .target(name: "LiteEditPluginAPI", dependencies: ["LiteEditCore"], resources: [.process("Resources")], swiftSettings: coldRelease),
        .target(name: "LiteEditWorkspaceUI", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginProjectSearch", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginExplorer", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginMediaPreview", dependencies: [
            "LiteEditCore", "LiteEditEditor", "LiteEditSyntax", "LiteEditPluginAPI", "LiteEditWorkspaceUI",
        ], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginShell", dependencies: ["LiteEditCore", "LiteEditCLIProtocol", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginSourceControl", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditGit", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginLanguageSupport", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditLSP", "LiteEditSyntax", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditPluginReviewWindow", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"], swiftSettings: coldRelease),
        .target(name: "LiteEditBuiltins", dependencies: ["LiteEditCore", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI"] + builtinDependencies, swiftSettings: builtinDefines + coldRelease),
        .executableTarget(name: "LiteEditApp", dependencies: [
            "LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditPluginAPI", "LiteEditWorkspaceUI", "LiteEditBuiltins",
        ], swiftSettings: coldRelease, linkerSettings: [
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
        .testTarget(name: "EditorTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditEditor", "LiteEditWorkspaceUI"]),
        .testTarget(name: "LSPTests", dependencies: ["LiteEditCore", "LiteEditSyntax", "LiteEditLSP"]),
    ]
)
