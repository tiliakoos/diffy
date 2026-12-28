import DiffyCore
import SwiftUI

/// Which machine a row is on, as drawn next to its name. Rows on this Mac have none.
struct MachineMark: Equatable {
    let name: String
    let isOffline: Bool
    let lastSeen: Date?

    @MainActor
    init?(_ repository: RepositoryConfig, in store: DiffyStore) {
        guard let machine = store.machine(for: repository) else { return nil }
        let state = store.machineStates[machine.id]
        name = machine.name
        isOffline = state?.status == .offline
        lastSeen = state?.lastSeen
    }
}

struct MachineTag: View {
    let name: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "server.rack").font(.system(size: 8))
            Text(name).font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(.primary.opacity(0.07), in: Capsule())
        .help("On \(name)")
        .accessibilityLabel("On \(name)")
    }
}

/// "Last seen 12 min ago", kept current while on screen.
struct LastSeenText: View {
    let date: Date?

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(Self.text(date, now: context.date)).lineLimit(1)
        }
    }

    static func text(_ date: Date?, now: Date) -> String {
        guard let date else { return "Offline" }
        let age = compactAge(since: date, now: now)
        return age == "now" ? "Last seen just now" : "Last seen \(age) ago"
    }
}

struct MachineRow: View {
    let machine: Machine
    let state: MachineState?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack").frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(machine.name).lineLimit(1)
                MachineStatusText(state: state).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if state?.status == .offline {
                Image(systemName: "wifi.slash").foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct MachineStatusText: View {
    let state: MachineState?

    var body: some View {
        switch state?.status {
        case .connected?: Text("Connected")
        case .offline?: LastSeenText(date: state?.lastSeen)
        default: Text("Connecting…")
        }
    }
}

/// One machine in the manager window: whether it answers, its name and address, and the
/// repositories on it, ticked and added to a group in one go.
struct MachineInspector: View {
    @ObservedObject var store: DiffyStore
    let machineID: UUID
    let onRemoveRequested: () -> Void

    private enum Field: Hashable {
        case name, address
    }

    @State private var nameDraft = ""
    @State private var addressDraft = ""
    @State private var problem: String?
    @State private var found: [(path: String, isTracked: Bool)] = []
    @State private var isScanning = false
    @State private var scanProblem: String?
    @State private var chosen: Set<String> = []
    @State private var destination: UUID?
    @State private var pathDraft = ""
    @FocusState private var focus: Field?

    var body: some View {
        if let machine = store.machines.first(where: { $0.id == machineID }) {
            let state = store.machineStates[machineID]
            Form {
                Section("Machine") {
                    LabeledContent("Status") {
                        HStack(spacing: 8) {
                            MachineStatusText(state: state)
                            if state?.status == .offline {
                                Button("Try Again") { store.links[machineID]?.connect(announcing: true) }
                            }
                        }
                    }
                    if let message = state?.problem?.message {
                        Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    TextField("Name", text: $nameDraft)
                        .focused($focus, equals: .name)
                        .onSubmit(commit)
                    TextField("Address", text: $addressDraft)
                        .focused($focus, equals: .address)
                        .onSubmit(commit)
                    if let problem { MachineProblem(text: problem) }
                }

                Section {
                    repositoryList(on: machine)
                } header: {
                    HStack {
                        Text("Repositories on \(machine.name)")
                        Spacer()
                        Button("Search Again") { Task { await scan() } }
                            .disabled(isScanning || state?.status != .connected)
                    }
                } footer: {
                    Text("Found within four folders of the home folder. Worktrees are found automatically.")
                }

                Section {
                    Button("Remove Machine…", role: .destructive, action: onRemoveRequested)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(machine.name)
            .onAppear {
                nameDraft = machine.name
                addressDraft = machine.address
            }
            .onChange(of: machine.name) { nameDraft = machine.name }
            .onChange(of: machine.address) { addressDraft = machine.address }
            .onChange(of: focus) { commit() }
            .task(id: state?.status) {
                if state?.status == .connected { await scan() }
            }
        }
    }

    @ViewBuilder
    private func repositoryList(on machine: Machine) -> some View {
        let tracked = Set(store.repositories.filter { $0.machineID == machineID && !$0.isAutoManaged }.map(\.path))
        ForEach(found, id: \.path) { item in
            Toggle(isOn: Binding {
                chosen.contains(item.path) || tracked.contains(item.path)
            } set: { isOn in
                if isOn { chosen.insert(item.path) } else { chosen.remove(item.path) }
            }) {
                Text((item.path as NSString).lastPathComponent)
                Text(machine.abbreviated(item.path)).lineLimit(1).truncationMode(.middle)
            }
            .toggleStyle(.checkbox)
            .disabled(tracked.contains(item.path))
        }
        if isScanning {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
        TextField("Another path", text: $pathDraft, prompt: Text("~/code/app"))
        if let scanProblem { MachineProblem(text: scanProblem) }
        HStack {
            Picker("Add to", selection: $destination) {
                Text("New Group").tag(UUID?.none)
                ForEach(store.groups) { group in
                    Text(group.name.isEmpty ? "Unnamed group" : group.name).tag(UUID?.some(group.id))
                }
            }
            .fixedSize()
            Spacer()
            Button("Add") { Task { await add() } }
                .disabled(isScanning || (chosen.isEmpty && pathDraft.isEmpty))
        }
    }

    private func commit() {
        do {
            try store.updateMachine(machineID, name: nameDraft, address: addressDraft)
            problem = nil
        } catch {
            problem = machineProblem(error)
        }
    }

    private func scan() async {
        isScanning = true
        defer { isScanning = false }
        do {
            found = try await store.findRepositories(on: machineID)
            scanProblem = nil
        } catch {
            scanProblem = machineProblem(error)
        }
    }

    private func add() async {
        var paths = found.map(\.path).filter(chosen.contains)
        do {
            if !pathDraft.isEmpty {
                paths.append(try await store.resolve(pathDraft, on: machineID))
            }
            for path in paths {
                try store.insertRepository(
                    path: path, on: machineID,
                    destination: destination.map(RepositoryDestination.existingGroup) ?? .newGroup,
                    validated: true
                )
                chosen.remove(path)
            }
            pathDraft = ""
            scanProblem = nil
        } catch {
            scanProblem = machineProblem(error)
        }
    }
}

/// Address and name of a new machine. It is only kept once it has answered.
struct AddMachineSheet: View {
    let store: DiffyStore
    let onDone: (UUID?) -> Void

    @State private var address = ""
    @State private var name = ""
    @State private var problem: String?
    @State private var connecting: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Address", text: $address, prompt: Text("me@build-box"))
                    TextField("Name", text: $name, prompt: Text(address.isEmpty ? "build-box" : MachineSpec.defaultName(for: address)))
                    if let problem { MachineProblem(text: problem) }
                } header: {
                    Text("Add Machine")
                } footer: {
                    Text("What you would type after ssh. Signing in must work without a password prompt, and the machine needs git and Python 3. Diffy installs nothing there and only reads.")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                if connecting != nil {
                    ProgressView().controlSize(.small)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    connecting?.cancel()
                    onDone(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button("Connect", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.isEmpty || connecting != nil)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connect() {
        problem = nil
        connecting = Task {
            defer { connecting = nil }
            do {
                let machine = try await store.addMachine(address: address, name: name.isEmpty ? nil : name)
                onDone(machine.id)
            } catch is CancellationError {
                return
            } catch {
                problem = machineProblem(error)
            }
        }
    }
}

private struct MachineProblem: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
            .textSelection(.enabled)
    }
}

private func machineProblem(_ error: Error) -> String {
    switch error {
    case let error as StoreError: error.message
    case let error as ControlError: error.message
    case let error as MachineUnavailable: error.message
    default: error.localizedDescription
    }
}
