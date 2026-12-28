import DiffyCore
import Foundation

struct MachineState: Equatable {
    var status: MachineInfo.Status = .connecting
    /// Changes are reported as they happen; otherwise the store polls.
    var isLive = false
    var problem: MachineUnavailable?
    /// When it last answered, set on losing it.
    var lastSeen: Date?
}

/// Keeps one machine connected: retries less and less often while it is away, and rarely when
/// its SSH refuses us, so it never hammers a login.
@MainActor
final class MachineLink {
    private(set) var machine: Machine
    private(set) var state = MachineState()
    /// Git for this machine blocks here rather than on Swift's shared threads, so a slow
    /// machine can't hold up this Mac's repositories. The limit also keeps the load there low.
    let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .utility
        return queue
    }()

    var onStateChange: () -> Void = {}
    var onReady: (RemoteConnection.Hello) -> Void = { _ in }
    var onChanged: ([String]) -> Void = { _ in }

    private(set) var connection: RemoteConnection?
    private var watched: [String] = []
    private var retry: Task<Void, Never>?
    private var failures = 0
    private var lastAttempt = Date.distantPast
    /// Runs the helper some other way than over ssh (tests).
    private let command: (executable: String, arguments: [String])?

    init(machine: Machine, command: (executable: String, arguments: [String])? = nil) {
        self.machine = machine
        self.command = command
    }

    /// `announcing` shows it as connecting; retries in the background leave it offline until it answers.
    func connect(announcing: Bool = false) {
        disconnect()
        if announcing {
            failures = 0
            state.status = .connecting
            state.problem = nil
            onStateChange()
        }
        lastAttempt = Date()
        let attempt = UUID()
        currentAttempt = attempt
        let connection = RemoteConnection(address: machine.address, command: command) { [weak self] event in
            Task { @MainActor in
                guard let self, self.currentAttempt == attempt else { return }
                self.handle(event)
            }
        }
        self.connection = connection
        connection.start()
    }

    private var currentAttempt: UUID?

    func disconnect() {
        retry?.cancel()
        currentAttempt = nil
        state.lastSeen = connection?.lastHeard ?? state.lastSeen
        connection?.stop()
        connection = nil
    }

    func update(_ machine: Machine) {
        let moved = machine.address != self.machine.address
        let home = moved ? nil : self.machine.home
        self.machine = machine
        self.machine.home = machine.home ?? home
        if moved {
            failures = 0
            state = MachineState()
            onStateChange()
            connect()
        }
    }

    /// Someone is looking: try an unreachable machine now, but not over and over.
    func retrySoon() {
        guard state.status == .offline, state.problem?.needsAttention != true,
              Date().timeIntervalSince(lastAttempt) > 15 else { return }
        failures = 0
        connect()
    }

    func watch(_ paths: [String]) {
        guard paths != watched else { return }
        watched = paths
        if state.status == .connected { connection?.watch(paths) }
    }

    /// Tells the helper this Mac is still there; it leaves after 200 s of silence.
    func keepAlive() {
        if state.status == .connected { connection?.watch(watched) }
    }

    /// A git client for this machine, or why there is none.
    func gitClient() throws -> GitClient {
        guard state.status == .connected, let connection else {
            throw state.problem ?? MachineUnavailable("Still connecting to \(machine.name).")
        }
        return GitClient(remote: connection)
    }

    private func handle(_ event: RemoteConnection.Event) {
        switch event {
        case .ready(let hello):
            failures = 0
            machine.home = hello.home
            state = MachineState(status: .connected, isLive: hello.live)
            connection?.watch(watched)
            onStateChange()
            onReady(hello)
        case .changed(let paths):
            onChanged(paths)
        case .notLive:
            state.isLive = false
            onStateChange()
        case .closed(let problem):
            state = MachineState(
                status: .offline,
                problem: problem,
                lastSeen: connection?.lastHeard ?? state.lastSeen
            )
            connection = nil
            let delay = problem.needsAttention ? 600 : [5, 15, 30, 60, 120, 300][min(failures, 5)]
            failures += 1
            onStateChange()
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.connect()
            }
        }
    }
}
