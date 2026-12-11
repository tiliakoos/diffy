import Darwin
import Foundation

public enum ControlTransportError: Error, LocalizedError, Equatable, Sendable {
    /// Nothing listens on the socket (no file, or a stale one).
    case noServer
    /// Another process already answers on the socket.
    case alreadyServing(String)
    /// `sun_path` holds 103 bytes on macOS.
    case pathTooLong(String)
    case timedOut
    case tooLarge
    case closedWithoutReply
    case system(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .noServer:
            "Diffy isn't running."
        case .alreadyServing(let path):
            "Another Diffy already answers on \(path)."
        case .pathTooLong(let path):
            "The socket path is too long for macOS (\(path.utf8.count) bytes, 103 at most): \(path)"
        case .timedOut:
            "Diffy didn't answer in time."
        case .tooLarge:
            "The message is larger than \(ControlProtocol.maxMessageBytes / 1024 / 1024) MB."
        case .closedWithoutReply:
            "Diffy closed the connection without answering."
        case .system(let call, let code):
            "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// Small wrappers over the BSD socket calls both ends use.
enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { throw ControlTransportError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return address
    }

    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ControlTransportError.system("socket", errno) }
        configure(fd)
        return fd
    }

    /// Close-on-exec, and no SIGPIPE when the other end goes away mid-write: a client killed
    /// with Ctrl-C must not take the menu-bar app down with it.
    static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setTimeouts(_ fd: Int32, receive: TimeInterval, send: TimeInterval) {
        for (option, seconds) in [(SO_RCVTIMEO, receive), (SO_SNDTIMEO, send)] {
            var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
            _ = setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    static func connect(_ fd: Int32, to address: sockaddr_un) -> Int32 {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// Read until the other end closes its write side.
    static func readToEnd(_ fd: Int32, limit: Int = ControlProtocol.maxMessageBytes) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw ControlTransportError.timedOut }
                throw ControlTransportError.system("read", errno)
            }
            data.append(contentsOf: buffer[0..<count])
            if data.count > limit { throw ControlTransportError.tooLarge }
        }
    }

    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { throw ControlTransportError.timedOut }
                    throw ControlTransportError.system("write", errno)
                }
                offset += count
            }
        }
    }
}

/// The app's end: accepts connections on a Unix domain socket, reads one request per
/// connection and writes back what `handler` returns. Only the user who runs the app can
/// connect (0600 socket, peer uid checked).
public final class ControlServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async -> Data

    public let socketPath: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.nickt.diffy.control", attributes: .concurrent)
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    private var socketInode: ino_t?

    public init(socketPath: String, handler: @escaping Handler) {
        self.socketPath = socketPath
        self.handler = handler
    }

    /// Bind and start accepting. Throws `.alreadyServing` when another process answers on the
    /// path; a leftover socket file from a crash is replaced.
    public func start() throws {
        let address = try UnixSocket.address(socketPath)
        if ControlClient.isServing(socketPath: socketPath) {
            throw ControlTransportError.alreadyServing(socketPath)
        }
        try FileManager.default.createDirectory(
            atPath: (socketPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        unlink(socketPath)

        let fd = try UnixSocket.makeSocket()
        var bindAddress = address
        let bound = withUnsafePointer(to: &bindAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw ControlTransportError.system("bind", code)
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(socketPath)
            throw ControlTransportError.system("listen", code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        var info = stat()
        let inode: ino_t? = stat(socketPath, &info) == 0 ? info.st_ino : nil

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { close(fd) }

        lock.withLock {
            self.source = source
            self.socketInode = inode
        }
        source.resume()
    }

    /// Stop accepting and remove the socket file, unless another process has replaced it.
    public func stop() {
        let (source, inode) = lock.withLock { () -> (DispatchSourceRead?, ino_t?) in
            defer {
                self.source = nil
                self.socketInode = nil
            }
            return (self.source, self.socketInode)
        }
        source?.cancel()
        var info = stat()
        if let inode, stat(socketPath, &info) == 0, info.st_ino == inode {
            unlink(socketPath)
        }
    }

    private func acceptPending(on listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { return }
            UnixSocket.configure(client)
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)

            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            UnixSocket.setTimeouts(client, receive: 10, send: 30)
            serve(client)
        }
    }

    private func serve(_ client: Int32) {
        let handler = self.handler
        let queue = self.queue
        queue.async {
            // An empty request is a liveness probe (`isServing`); nothing to answer.
            guard let request = try? UnixSocket.readToEnd(client), !request.isEmpty else {
                close(client)
                return
            }
            Task {
                let response = await handler(request)
                queue.async {
                    try? UnixSocket.writeAll(client, response)
                    close(client)
                }
            }
        }
    }
}

/// The CLI's end.
public enum ControlClient {
    /// Send one request and wait for the reply.
    public static func send(_ request: Data, socketPath: String, timeout: TimeInterval = 120) throws -> Data {
        let address = try UnixSocket.address(socketPath)
        let fd = try UnixSocket.makeSocket()
        defer { close(fd) }
        UnixSocket.setTimeouts(fd, receive: timeout, send: 30)

        guard UnixSocket.connect(fd, to: address) == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED || code == ENOTSOCK {
                throw ControlTransportError.noServer
            }
            throw ControlTransportError.system("connect", code)
        }
        try UnixSocket.writeAll(fd, request)
        shutdown(fd, SHUT_WR)
        let reply = try UnixSocket.readToEnd(fd)
        guard !reply.isEmpty else { throw ControlTransportError.closedWithoutReply }
        return reply
    }

    /// True when something accepts connections on the socket.
    public static func isServing(socketPath: String) -> Bool {
        guard let address = try? UnixSocket.address(socketPath),
              let fd = try? UnixSocket.makeSocket()
        else { return false }
        defer { close(fd) }
        return UnixSocket.connect(fd, to: address) == 0
    }
}
