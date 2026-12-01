import AppKit
import LiteEditPluginAPI
import LiteEditSyntax

let arguments = CommandLine.arguments.dropFirst()
let checkResources = arguments.elementsEqual(["--check-resources"])

if checkResources || arguments.elementsEqual(["--check-syntax-queries"]) {
    do {
        let timings = try validateBundledSyntaxQueries()
        print("Go, Swift, Rust, TypeScript (TS and TSX) and Python queries compiled.")
        for (grammar, nanoseconds) in timings {
            print(String(format: "%@ LZFSE decode %.3f ms", grammar, Double(nanoseconds) / 1_000_000))
        }
    } catch {
        FileHandle.standardError.write(Data("Lidelle: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
    if !checkResources { exit(EXIT_SUCCESS) }
}

if checkResources || arguments.elementsEqual(["--check-localizations"]) {
    let english = L10n.Catalog(mode: .english)
    let chinese = L10n.Catalog(mode: .simplifiedChinese)
    guard english.keys.contains("Open Source"), english.keys == chinese.keys,
          english.text("Open Source") == "Open Source",
          chinese.text("Open Source") == "打开源代码" else {
        FileHandle.standardError.write(Data("Lidelle: localizations are missing or have different keys.\n".utf8))
        exit(EXIT_FAILURE)
    }
    print("English and 简体中文 localizations loaded (\(english.keys.count) keys each).")
    exit(EXIT_SUCCESS)
}

PreferencesMigration.migrateIfNeeded()

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.applicationIconImage = NSImage(named: "AppIcon")

    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
