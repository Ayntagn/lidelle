import Foundation
import LiteEditCLIProtocol
import MachO

private let appBundleIdentifier = "com.lidelle.app"
private let help = """
Usage: lite [--wait] [--literal] [--] <path>...
       command | lite [--wait] -
       lite --help | --version

Open a folder as a workspace, or open files in Lidelle.
Append :line[:column] for a 1-based UTF-16 location. Existing paths take precedence.
  -w, --wait       Wait until the opened tabs close.
  -l, --literal    Treat subsequent paths literally.
  --               End option parsing.
  -h, --help       Show this help.
  -v, --version    Show the version.
Standard input is limited to 16 MiB. Exit status 3 indicates truncation.
"""

private func installedBundle() -> URL? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return nil }
    var path = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
    let executable = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
    let helpers = executable.deletingLastPathComponent()
    let contents = helpers.deletingLastPathComponent()
    let bundle = contents.deletingLastPathComponent()
    guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
          Bundle(url: bundle)?.bundleIdentifier == appBundleIdentifier else { return nil }
    return bundle
}

private func launch(_ marker: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = (installedBundle().map { ["-a", $0.path] } ?? ["-b", appBundleIdentifier])
        + [marker.path]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    try process.run()
    guard done.wait(timeout: .now() + 10) == .success else {
        process.terminate()
        throw CLIError("LaunchServices timed out opening Lidelle.")
    }
    guard process.terminationStatus == 0 else {
        throw CLIError("Could not open Lidelle. Install Lidelle.app and reinstall its lite command.")
    }
}

private func handoff(_ request: CLIRequest) throws -> Int32 {
    let (rendezvous, listener) = try CLIRendezvous.create()
    defer { rendezvous.cleanup() }
    let signals = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            rendezvous.cleanup()
            _exit(128 + number)
        }
        source.resume()
        return source
    }
    defer { signals.forEach { $0.cancel() } }

    try launch(rendezvous.marker)
    let peer = try rendezvous.accept(on: listener)
    let truncated = try CLIShellClient.exchange(peer, id: rendezvous.id, request: request) {
        rendezvous.cleanup()
    }
    if truncated {
        printError("Standard input was truncated at 16 MiB.")
        return 3
    }
    return 0
}

private func printError(_ message: String) {
    FileHandle.standardError.write(Data("lite: \(message)\n".utf8))
}

let arguments = Array(CommandLine.arguments.dropFirst())
let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
do {
    switch try CLIParser.parse(arguments, cwd: cwd) {
    case .help: print(help)
    case .version: print("lite " + (installedBundle().flatMap { Bundle(url: $0) }?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"))
    case let .open(request):
        do { exit(try handoff(request)) }
        catch {
            printError(error.localizedDescription)
            exit(1)
        }
    }
} catch {
    printError(error.localizedDescription)
    exit(2)
}
