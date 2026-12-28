import DiffyCore
import Foundation

/// Other machines: the same rows and refreshes as this Mac's, with git running at the far end of
/// a `MachineLink`. While a machine is away its rows keep their last counts.
extension DiffyStore {
    func machine(for repository: RepositoryConfig) -> Machine? {
        repository.machineID.flatMap { id in machines.first { $0.id == id } }
    }

    func isOffline(_ repository: RepositoryConfig) -> Bool {
        repository.machineID.map { machineStates[$0]?.status == .offline } ?? false
    }

    func machineInfo(_ machine: Machine) -> MachineInfo {
        let state = machineStates[machine.id] ?? MachineState()
        return MachineInfo(
            machine: machine,
            status: state.status,
            live: state.isLive,
            error: state.problem?.message,
            lastSeen: state.lastSeen,
            repositoryCount: repositories.filter { $0.machineID == machine.id && !$0.isAutoManaged }.count
        )
    }

    /// Add a machine and wait for the first answer. One that can't be reached is not kept.
    @discardableResult
    func addMachine(address rawAddress: String, name rawName: String?) async throws -> Machine {
        let address = try MachineSpec.address(rawAddress)
        let name = try MachineSpec.name(rawName ?? MachineSpec.defaultName(for: address))
        try requireFreeName(name)
        let machine = Machine(name: name, address: address)
        let link = makeLink(machine)
        link.connect()
        await waitUntilSettled(link)
        if Task.isCancelled {
            link.disconnect()
            throw CancellationError()
        }
        guard link.state.status == .connected else {
            link.disconnect()
            throw StoreError("Couldn't connect to \(address): \(link.state.problem?.message ?? "It didn't answer in time.")")
        }
        do {
            try requireFreeName(name) // it may have been taken meanwhile
        } catch {
            link.disconnect()
            throw error
        }
        adopt(link)
        save()
        return link.machine
    }

    func updateMachine(_ id: UUID, name rawName: String?, address rawAddress: String?) throws {
        guard let index = machines.firstIndex(where: { $0.id == id }) else { return }
        var machine = machines[index]
        if let rawName {
            machine.name = try MachineSpec.name(rawName)
            try requireFreeName(machine.name, except: id)
        }
        if let rawAddress { machine.address = try MachineSpec.address(rawAddress) }
        if machine.address != machines[index].address { machine.home = nil }
        guard machine != machines[index] else { return }
        machines[index] = machine
        links[id]?.update(machine)
        save()
    }

    /// Forget a machine and the rows on it. Nothing there changes.
    func removeMachine(_ id: UUID) {
        for row in repositories where row.machineID == id && row.parentRepositoryID == nil {
            removeRepository(row)
        }
        links.removeValue(forKey: id)?.disconnect()
        machines.removeAll { $0.id == id }
        machineStates.removeValue(forKey: id)
        save()
    }

    /// Repositories on a machine, with whether Diffy already shows each.
    func findRepositories(on id: UUID) async throws -> [(path: String, isTracked: Bool)] {
        let paths = try await onMachine(id) { try $0.findRepositories() }
        let tracked = Set(repositories.filter { $0.machineID == id && !$0.isAutoManaged }.map(\.path))
        return paths.map { ($0, tracked.contains($0)) }
    }

    /// The root of the working tree at `path` on a machine.
    func resolve(_ path: String, on id: UUID) async throws -> String {
        try await onMachine(id) { try $0.resolve(path) }
    }

    private func onMachine<T: Sendable>(_ id: UUID, _ work: @escaping @Sendable (RemoteConnection) throws -> T) async throws -> T {
        guard let link = links[id] else { throw StoreError("That machine isn't in Diffy any more.") }
        await waitUntilSettled(link)
        _ = try link.gitClient()
        guard let connection = link.connection else { throw StoreError("\(link.machine.name) isn't connected.") }
        return try await offload(link.queue) { try work(connection) }
    }

    private func requireFreeName(_ name: String, except id: UUID? = nil) throws {
        if machines.contains(where: { $0.id != id && ControlSelection.folded($0.name) == ControlSelection.folded(name) }) {
            throw StoreError("A machine named \(name) already exists.")
        }
    }

    // MARK: - Links

    func makeLink(_ machine: Machine) -> MachineLink {
        let link = MachineLink(machine: machine, command: machineCommand)
        // Only the link the store is using for a machine may speak for it.
        link.onStateChange = { [weak self, weak link] in
            guard let self, let link, self.links[link.machine.id] === link,
                  self.machineStates[link.machine.id] != link.state else { return }
            self.machineStates[link.machine.id] = link.state
        }
        link.onReady = { [weak self, weak link] hello in
            guard let self, let link, self.links[link.machine.id] === link else { return }
            if let index = self.machines.firstIndex(where: { $0.id == link.machine.id }), self.machines[index].home != hello.home {
                self.machines[index].home = hello.home
                self.save()
            }
            self.refreshRows(on: link.machine.id)
        }
        link.onChanged = { [weak self, weak link] paths in
            guard let self, let link, self.links[link.machine.id] === link else { return }
            self.refreshRows(on: link.machine.id, at: Set(paths))
        }
        return link
    }

    private func refreshRows(on machineID: UUID, at paths: Set<String>? = nil) {
        for row in repositories where row.machineID == machineID && paths?.contains(row.path) != false {
            refresh(repositoryID: row.id)
        }
    }

    /// Take over a link, connected or not, for a machine that is new here or replaces its old link.
    func adopt(_ link: MachineLink) {
        let machine = link.machine
        links[machine.id]?.disconnect()
        links[machine.id] = link
        machineStates[machine.id] = link.state
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[index] = machine
        } else {
            machines.append(machine)
        }
    }

    func startMachines() {
        for machine in machines {
            let link = makeLink(machine)
            adopt(link)
            link.connect()
        }
        syncWatches()
    }

    /// Tell each machine which checkouts to report on. Cheap when nothing changed.
    func syncWatches() {
        for (id, link) in links {
            link.watch(repositories.filter { $0.machineID == id }.map(\.path).sorted())
        }
    }

    /// Try unreachable machines again: the popover opened, or the Mac woke up.
    func retryMachines(groupID: UUID? = nil) {
        let wanted = Set(repositories.filter { groupID == nil || $0.groupID == groupID }.compactMap(\.machineID))
        for id in wanted { links[id]?.retrySoon() }
    }

    func waitUntilSettled(_ link: MachineLink) async {
        let deadline = Date().addingTimeInterval(30)
        while link.state.status == .connecting, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }
}

/// Where a row's git runs: this Mac's client on the calling task, or a machine's on its queue.
struct GitAccess: Sendable {
    let client: Result<GitClient, Error>
    let queue: OperationQueue?

    func run<T: Sendable>(_ work: @escaping @Sendable (GitClient) throws -> T) async throws -> T {
        let client = try client.get()
        return try await offload(queue) { try work(client) }
    }
}

func offload<T: Sendable>(_ queue: OperationQueue?, _ work: @escaping @Sendable () throws -> T) async throws -> T {
    guard let queue else { return try work() }
    return try await withCheckedThrowingContinuation { continuation in
        queue.addOperation { continuation.resume(with: Result { try work() }) }
    }
}
