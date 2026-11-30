import Foundation

/// One connection owns its descriptor. One reader and one writer can use it
/// concurrently. Shutdown interrupts a blocked read without reusing its fd.
package final class CLISocket: @unchecked Sendable {
    package let descriptor: Int32

    package init(adopting descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    package func interrupt() { _ = shutdown(descriptor, SHUT_RDWR) }

    package func setTimeout(seconds: Int) throws {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            guard setsockopt(descriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw Self.systemError("Cannot configure the CLI socket")
            }
        }
    }

    package func send(_ frame: CLIFrame) throws {
        let payload = try CLIFrame.encode(frame)
        var length = UInt32(payload.count).bigEndian
        try withUnsafeBytes(of: &length) { try writeAll($0) }
        try payload.withUnsafeBytes { try writeAll($0) }
    }

    package func receive(for id: UUID) throws -> CLIFrame {
        var length: UInt32 = 0
        try withUnsafeMutableBytes(of: &length) { try readAll($0) }
        let count = Int(UInt32(bigEndian: length))
        guard (1...CLIFrame.maxFrameBytes).contains(count) else { throw CLIError("Invalid CLI frame length.") }
        var payload = Data(count: count)
        try payload.withUnsafeMutableBytes { try readAll($0) }
        let frame = try CLIFrame.decode(payload)
        guard frame.id == id else { throw CLIError("CLI invocation identifier does not match.") }
        return frame
    }

    package func receiveAsync(for id: UUID) async throws -> CLIFrame {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.receive(for: id) })
            }
        }
    }

    package func waitForInput(milliseconds: Int32) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var descriptor = pollfd(fd: self.descriptor, events: Int16(POLLIN), revents: 0)
                let result = poll(&descriptor, 1, milliseconds)
                if result < 0, errno != EINTR {
                    continuation.resume(throwing: Self.systemError("Could not wait for CLI input"))
                } else {
                    continuation.resume(returning: result > 0)
                }
            }
        }
    }

    private func writeAll(_ bytes: UnsafeRawBufferPointer) throws {
        var position = 0
        while position < bytes.count {
            let written = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: position), bytes.count - position, 0)
            if written > 0 { position += written }
            else if written == 0 || errno != EINTR { throw Self.systemError("Could not send to the CLI peer") }
        }
    }

    private func readAll(_ bytes: UnsafeMutableRawBufferPointer) throws {
        var position = 0
        while position < bytes.count {
            let count = recv(descriptor, bytes.baseAddress!.advanced(by: position), bytes.count - position, 0)
            if count > 0 { position += count }
            else if count == 0 { throw CLIError("The CLI peer disconnected.") }
            else if errno != EINTR { throw Self.systemError("Could not read from the CLI peer") }
        }
    }

    fileprivate func validatePeer() throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid() else {
            throw CLIError("The CLI peer belongs to a different user.")
        }
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw Self.systemError("Cannot configure the CLI peer")
        }
        try setTimeout(seconds: 10)
    }

    fileprivate static func make() throws -> CLISocket {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw systemError("Cannot create the CLI socket") }
        let result = CLISocket(adopting: fd)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else { throw systemError("Cannot configure close-on-exec") }
        return result
    }

    package static func systemError(_ operation: String) -> CLIError {
        CLIError("\(operation): \(String(cString: strerror(errno))).")
    }
}

package struct CLIRendezvous: Sendable {
    package static let fileExtension = "litehandoff"
    private static let pathPrefix = "/private/tmp/lite-"
    package let id: UUID
    package let marker: URL

    private var directory: URL { marker.deletingLastPathComponent() }
    package var socketPath: String { directory.appendingPathComponent("peer").path }

    private init(id: UUID, marker: URL) {
        self.id = id
        self.marker = marker
    }

    package static func create() throws -> (CLIRendezvous, CLISocket) {
        var name = (pathPrefix + "XXXXXX").utf8CString
        guard let path = name.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
            throw CLISocket.systemError("Cannot create a private CLI directory")
        }
        let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let id = UUID()
        let marker = directory.appendingPathComponent(id.uuidString).appendingPathExtension(fileExtension)
        let rendezvous = Self(id: id, marker: marker)
        do {
            guard chmod(directory.path, 0o700) == 0 else {
                throw CLISocket.systemError("Cannot set CLI directory permissions")
            }
            let socket = try CLISocket.make()
            guard try rendezvous.withAddress({ bind(socket.descriptor, $0, $1) }) == 0,
                  chmod(rendezvous.socketPath, 0o600) == 0, listen(socket.descriptor, 4) == 0 else {
                throw CLISocket.systemError("Cannot listen for LiteEdit")
            }
            let fd = open(marker.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CLISocket.systemError("Cannot create the CLI handoff file") }
            let permissions = fchmod(fd, 0o600)
            close(fd)
            guard permissions == 0 else { throw CLISocket.systemError("Cannot set CLI handoff permissions") }
            return (rendezvous, socket)
        } catch {
            rendezvous.cleanup()
            throw error
        }
    }

    package static func verify(marker original: URL) throws -> Self {
        let path = original.standardizedFileURL.path
        let canonical = path.hasPrefix("/tmp/") ? "/private" + path : path
        let marker = URL(fileURLWithPath: canonical)
        let directory = marker.deletingLastPathComponent().path
        guard original.isFileURL, directory.hasPrefix(pathPrefix),
              directory.utf8.count == pathPrefix.utf8.count + 6,
              !directory.dropFirst(pathPrefix.count).contains("/"),
              marker.pathExtension == fileExtension,
              let id = UUID(uuidString: marker.deletingPathExtension().lastPathComponent),
              marker.lastPathComponent == id.uuidString + "." + fileExtension else {
            throw CLIError("Invalid CLI rendezvous path.")
        }
        let rendezvous = Self(id: id, marker: marker)
        guard isOwned(directory, type: S_IFDIR, mode: 0o700),
              isOwned(canonical, type: S_IFREG, mode: 0o600),
              isOwned(rendezvous.socketPath, type: S_IFSOCK, mode: 0o600) else {
            throw CLIError("The CLI rendezvous must belong to the current user and be private.")
        }
        return rendezvous
    }

    private static func isOwned(_ path: String, type: mode_t, mode: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == geteuid()
            && info.st_mode & S_IFMT == type && info.st_mode & 0o777 == mode
    }

    package func cleanup() {
        _ = unlink(marker.path)
        _ = unlink(socketPath)
        _ = rmdir(directory.path)
    }

    package func connect() throws -> CLISocket {
        _ = try Self.verify(marker: marker)
        let socket = try CLISocket.make()
        guard try withAddress({ Darwin.connect(socket.descriptor, $0, $1) }) == 0 else {
            throw CLISocket.systemError("Cannot connect to the lite command")
        }
        try socket.validatePeer()
        return socket
    }

    package func accept(on listener: CLISocket, timeout: Duration = .seconds(15)) throws -> CLISocket {
        let deadline = ContinuousClock.now + timeout
        var pending = pollfd(fd: listener.descriptor, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < deadline {
            let ready = poll(&pending, 1, 250)
            guard ready >= 0 || errno == EINTR else { throw CLISocket.systemError("Cannot wait for LiteEdit") }
            if ready <= 0 { continue }
            let fd = Darwin.accept(listener.descriptor, nil, nil)
            if fd < 0, errno == EINTR { continue }
            guard fd >= 0 else { throw CLISocket.systemError("Cannot accept the LiteEdit connection") }
            let connection = CLISocket(adopting: fd)
            try connection.validatePeer()
            return connection
        }
        throw CLIError("LiteEdit did not answer the handoff. Open the installed app and reinstall lite from its menu.")
    }

    private func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let path = socketPath.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw CLIError("CLI rendezvous path is too long.")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            path.withUnsafeBytes { bytes.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
