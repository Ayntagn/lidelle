import AppKit
import LiteEditSyntax

if CommandLine.arguments.dropFirst().elementsEqual(["--check-syntax-queries"]) {
    do {
        try validateBundledSyntaxQueries()
        print("Go, Swift, Rust, TypeScript and Python queries compiled.")
        exit(EXIT_SUCCESS)
    } catch {
        FileHandle.standardError.write(Data("LiteEdit: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }
}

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
