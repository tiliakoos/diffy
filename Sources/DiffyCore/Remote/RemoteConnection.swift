import Foundation

/// The machine can't be reached right now. Never a repository's own error: its last counts stay.
public struct MachineUnavailable: LocalizedError, Equatable, Sendable {
    public var message: String
    /// True when trying again soon can't help (sign-in refused, unknown identity).
    public var needsAttention: Bool

    public init(_ message: String, needsAttention: Bool = false) {
        self.message = message
        self.needsAttention = needsAttention
    }

    public var errorDescription: String? { message }
}

/// One SSH session to one machine, carrying everything: a single login however many
/// repositories it has. Requests may overlap and block their caller, so call them off the main
/// thread. `onEvent` runs on a private queue.
public final class RemoteConnection: GitProcessRunning, @unchecked Sendable {
    public struct Hello: Decodable, Sendable {
        public var home: String
        public var git: Bool
        public var live: Bool
    }

    public enum Event: Sendable {
        case ready(Hello)
        case changed([String])
        /// Change reports stopped (the machine ran out of inotify watches); poll instead.
        case notLive
        case closed(MachineUnavailable)
    }

    private struct Request: Encodable {
        var id: Int?
        var git: [String]?
        var count: [String]?
        var limit: UInt64?
        var resolve: String?
        var scan: Bool?
        var watch: [String]?
    }

    private struct Reply: Decodable {
        var id: Int?
        var code: Int32?
        var out: String?
        var err: String?
        var counts: [Count]?
        var paths: [String]?
        var hello: Hello?
        var changed: [String]?
        var live: Bool?
    }

    private struct Count: Decodable {
        var stat: FileLineStat

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            stat = FileLineStat(
                addedLines: try values.decode(Int.self),
                removedLines: 0,
                isBinary: try values.decode(Bool.self),
                isTooLarge: try values.decode(Bool.self)
            )
        }
    }

    private final class Waiter {
        let done = DispatchSemaphore(value: 0)
        var reply: Reply?
    }

    private let address: String
    private let process = Process()
    private let input = Pipe()
    private let writes = DispatchQueue(label: "com.nickt.diffy.remote.write")
    private let events = DispatchQueue(label: "com.nickt.diffy.remote.events")
    private let onEvent: @Sendable (Event) -> Void
    private let timeout: TimeInterval

    /// The start of a line still arriving; touched only by the output's read handler.
    private var partialLine = Data()

    private let lock = NSLock()
    private var waiters: [Int: Waiter] = [:]
    private var nextID = 0
    private var isReady = false
    private var failure: MachineUnavailable?
    private var heard: Date?

    /// `command` replaces ssh in tests, which run the helper on this Mac.
    public init(
        address: String,
        command: (executable: String, arguments: [String])? = nil,
        timeout: TimeInterval = 40,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.address = address
        self.timeout = timeout
        self.onEvent = onEvent
        let command = command ?? (executable: "/usr/bin/ssh", arguments: Self.sshArguments(address: address))
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
    }

    /// Never prompts, never forwards anything, and ignores connection sharing and forwards the
    /// user's SSH config may set for the host.
    static func sshArguments(address: String) -> [String] {
        let options = [
            "BatchMode=yes", "ConnectTimeout=10", "ServerAliveInterval=15", "ServerAliveCountMax=2",
            "ControlMaster=no", "ControlPath=none", "ClearAllForwardings=yes", "ForwardAgent=no",
            "ForwardX11=no", "PermitLocalCommand=no", "RemoteCommand=none", "RequestTTY=no", "LogLevel=ERROR",
        ]
        return options.flatMap { ["-o", $0] } + ["--", address, helperCommand]
    }

    /// Base64 keeps the program out of reach of whatever login shell the machine uses.
    static var helperCommand: String {
        let encoded = Data(RemoteHelper.source.utf8).base64EncodedString()
        return #"exec python3 -I -c "import base64,sys;exec(base64.b64decode(sys.argv[1]))" "# + encoded
    }

    // MARK: - Lifecycle

    public func start() {
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Writing after ssh died must fail, not kill Diffy.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let errorText = LockedText()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { errorText.append(data) }
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self.split(data)
        }
        process.terminationHandler = { [weak self] process in
            // Give the last stderr bytes a moment to arrive; they say why ssh gave up.
            let status = process.terminationStatus
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.close(Self.explain(errorText.value, status: status, address: self.address))
            }
        }
        do {
            try process.run()
        } catch {
            close(MachineUnavailable(error.localizedDescription))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !self.lock.withLock({ self.isReady }) else { return }
            self.close(MachineUnavailable("It didn't answer in time."))
        }
    }

    /// When the machine last said anything, which can be long before a lost connection is noticed.
    public var lastHeard: Date? { lock.withLock { heard } }

    public func stop() {
        close(MachineUnavailable("Disconnected."))
    }

    private func close(_ reason: MachineUnavailable) {
        let released: [Waiter]? = lock.withLock {
            guard failure == nil else { return nil }
            failure = reason
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        guard let released else { return }
        released.forEach { $0.done.signal() }
        if process.isRunning { process.terminate() }
        // On the write queue, so the descriptor never closes under a write in progress.
        writes.async { [input] in try? input.fileHandleForWriting.close() }
        events.async { [onEvent] in onEvent(.closed(reason)) }
    }

    /// ssh's own words for the usual problems, turned into what to do about them.
    static func explain(_ text: String, status: Int32, address: String) -> MachineUnavailable {
        let lowered = text.lowercased()
        if lowered.contains("identification has changed") {
            return MachineUnavailable("Its SSH identity has changed since you last connected. Find out why before trusting it again.", needsAttention: true)
        }
        if lowered.contains("host key verification failed") {
            return MachineUnavailable("This Mac hasn't confirmed its identity yet. Run `ssh \(address)` in Terminal once, accept it, then try again.", needsAttention: true)
        }
        if lowered.contains("permission denied") || lowered.contains("too many authentication failures") {
            return MachineUnavailable("It refused the sign-in. Diffy uses your SSH keys and never asks for a password; `ssh \(address)` must work without one.", needsAttention: true)
        }
        if status == 127 || lowered.contains("python3: ") {
            return MachineUnavailable("Python 3 isn't available there. Diffy needs python3 and git on the machine.", needsAttention: true)
        }
        if lowered.contains("could not resolve") {
            return MachineUnavailable("No machine was found at \(address).")
        }
        let last = text.split(whereSeparator: \.isNewline).last.map(String.init)
        return MachineUnavailable(last ?? "The connection closed.")
    }

    // MARK: - Messages

    private func split(_ data: Data) {
        // Only the new bytes can hold a line end; a long reply arrives in many pieces.
        var rest = data[...]
        while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
            partialLine.append(rest[..<end])
            receive(partialLine)
            partialLine = Data()
            rest = rest[rest.index(after: end)...]
        }
        partialLine.append(rest)
    }

    private func receive(_ line: Data) {
        // A login script may print text of its own; only the helper speaks JSON.
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { return }
        lock.withLock { heard = Date() }
        if let id = reply.id {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.reply = reply
            waiter?.done.signal()
        } else if let hello = reply.hello {
            guard hello.git else {
                close(MachineUnavailable("Git isn't available there. Diffy needs python3 and git on the machine.", needsAttention: true))
                return
            }
            lock.withLock { isReady = true }
            events.async { [onEvent] in onEvent(.ready(hello)) }
        } else if let changed = reply.changed {
            events.async { [onEvent] in onEvent(.changed(changed)) }
        } else if reply.live == false {
            events.async { [onEvent] in onEvent(.notLive) }
        }
    }

    private func write(_ request: Request) {
        guard let line = try? JSONEncoder().encode(request) else { return }
        let data = line + [UInt8(ascii: "\n")]
        writes.async { [input] in
            try? input.fileHandleForWriting.write(contentsOf: data)
        }
    }

    private func ask(_ request: Request) throws -> Reply {
        let waiter = Waiter()
        let id: Int = try lock.withLock {
            if let failure { throw failure }
            nextID += 1
            waiters[nextID] = waiter
            return nextID
        }
        var request = request
        request.id = id
        write(request)
        if waiter.done.wait(timeout: .now() + timeout) == .timedOut {
            // The helper gives each git command 30 s, so silence means the connection is dead.
            close(MachineUnavailable("It stopped answering."))
        }
        guard let reply = waiter.reply else {
            throw lock.withLock { failure } ?? MachineUnavailable("The connection closed.")
        }
        return reply
    }

    // MARK: - Requests

    public func run(_ command: GitCommand) throws -> String {
        let reply = try ask(Request(git: command.arguments))
        guard reply.code == 0 else {
            throw GitClientError.commandFailed((reply.err ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return reply.out ?? ""
    }

    public func lineCounts(of paths: [String], limit: UInt64) throws -> [FileLineStat] {
        try ask(Request(count: paths, limit: limit)).counts?.map(\.stat) ?? []
    }

    /// The root of the working tree at `path` (which may start with `~`).
    public func resolve(_ path: String) throws -> String {
        let reply = try ask(Request(resolve: path))
        guard reply.code == 0, let root = reply.out, root.hasPrefix("/") else {
            throw GitClientError.invalidRepository(path)
        }
        return root
    }

    /// Repositories in the usual places: up to four folders below the home folder.
    public func findRepositories() throws -> [String] {
        try ask(Request(scan: true)).paths ?? []
    }

    /// Replace the checkouts whose changes are reported. An empty list doubles as "still here".
    public func watch(_ paths: [String]) {
        write(Request(watch: paths))
    }
}

private final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock { data = (data + chunk).suffix(4096) }
    }

    var value: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
