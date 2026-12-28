import AppKit
import DiffyCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings for one group in the manager window: a live menu-bar preview with the label,
/// colors and visibility edited inline, then the group's repositories.
struct GroupInspector: View {
    @ObservedObject var store: DiffyStore
    let groupID: UUID
    let onAddRepository: () -> Void
    let onRemoveRequested: () -> Void
    let onRepositorySettings: (UUID) -> Void

    private enum Field: Hashable {
        case name
        case label
    }

    @State private var nameDraft = ""
    @State private var labelDraft = ""
    @State private var openProjects: Set<UUID> = []
    @FocusState private var focusedField: Field?

    private var group: RepositoryGroup? {
        store.groups.first { $0.id == groupID }
    }

    private var groupIndex: Int {
        store.groups.firstIndex { $0.id == groupID } ?? 0
    }

    /// One line of the list: a project, or one of its checkouts while the project is open.
    /// A project with a single checkout is just that checkout.
    private struct Row: Identifiable {
        let project: Project
        let checkout: RepositoryConfig?

        var isNested: Bool { checkout != nil && project.checkouts.count > 1 }
        var id: String { (isNested ? "checkout:" : "project:") + (checkout?.id ?? project.id).uuidString }
    }

    private var rows: [Row] {
        store.projects(in: groupID, includeHidden: true).flatMap { project -> [Row] in
            if project.checkouts.count == 1 { return [Row(project: project, checkout: project.checkouts[0])] }
            let nested = openProjects.contains(project.id) ? project.checkouts : []
            return [Row(project: project, checkout: nil)] + nested.map { Row(project: project, checkout: $0) }
        }
    }

    var body: some View {
        if let group {
            Form {
                Section {
                    menuBarPreview(for: group)
                    Toggle("Show in menu bar", isOn: visibilityBinding(for: group))
                        .toggleStyle(.switch)
                    LabeledContent("Label") {
                        HStack(spacing: 8) {
                            TextField("", text: $labelDraft, prompt: Text("S"))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.center)
                                .frame(width: 56)
                                .focused($focusedField, equals: .label)
                                .onSubmit(commitLabel)
                                .onChange(of: labelDraft) { _, newValue in
                                    if newValue.count > 2 {
                                        labelDraft = String(newValue.prefix(2))
                                    }
                                }
                            Picker("", selection: labelPositionBinding(for: group)) {
                                Text("Before counts").tag(BadgeLabelPosition.leading)
                                Text("After counts").tag(BadgeLabelPosition.trailing)
                            }
                            .labelsHidden()
                            .fixedSize()
                            .disabled(group.badgeLabel == nil)
                        }
                    }
                    LabeledContent("Color") {
                        HStack(spacing: 8) {
                            GroupTile(group: group, index: groupIndex)
                            ColorPicker("Group color", selection: tileColorBinding(for: group))
                                .labelsHidden()
                            Button("Automatic") {
                                updateColors(of: group) { $0.badgeBackgroundHex = nil }
                            }
                            .disabled(group.diffColors.badgeBackgroundHex == nil)
                        }
                    }
                    LabeledContent("Diff colors") {
                        HStack(spacing: 8) {
                            ColorPicker("Additions", selection: diffColorBinding(for: group, keyPath: \.additionHex))
                                .labelsHidden()
                                .help("Addition color")
                            ColorPicker("Removals", selection: diffColorBinding(for: group, keyPath: \.removalHex))
                                .labelsHidden()
                                .help("Removal color")
                            Button("System") {
                                updateColors(of: group) {
                                    $0.additionHex = DiffColors.default.additionHex
                                    $0.removalHex = DiffColors.default.removalHex
                                }
                            }
                            .disabled(group.diffColors.hasSystemDiffColors)
                        }
                    }
                } header: {
                    Text("Menu Bar")
                } footer: {
                    Text("Up to two characters or one emoji for the label. The color draws a pill behind the counts; Automatic means no pill. System diff colors adapt to dark mode; custom ones don't.")
                }

                Section {
                    if rows.isEmpty {
                        Text("This group has no repositories yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(rows) { listRow($0, colors: group.diffColors) }
                            .onMove(perform: move)
                    }
                } header: {
                    HStack {
                        Text("Repositories")
                        Spacer()
                        Button("Add Repository", action: onAddRepository)
                    }
                }

                Section("Group") {
                    TextField("Name", text: $nameDraft)
                        .focused($focusedField, equals: .name)
                        .onSubmit(commitName)
                    Button("Remove Group…", role: .destructive, action: onRemoveRequested)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(group.name.isEmpty ? "New Group" : group.name)
            .onAppear {
                nameDraft = group.name
                labelDraft = group.badgeLabel?.text ?? ""
            }
            .onChange(of: group.name) { _, newValue in
                if nameDraft != newValue { nameDraft = newValue }
            }
            .onChange(of: group.badgeLabel?.text ?? "") { _, newValue in
                if labelDraft != newValue { labelDraft = newValue }
            }
            .onChange(of: focusedField) { previous, _ in
                switch previous {
                case .name: commitName()
                case .label: commitLabel()
                case nil: break
                }
            }
        } else {
            ContentUnavailableView("Group unavailable", systemImage: "questionmark.folder")
        }
    }

    @ViewBuilder
    private func listRow(_ row: Row, colors: DiffColors) -> some View {
        if let repository = row.checkout {
            RepositoryRow(
                repository: repository,
                isNested: row.isNested,
                summary: store.summaries[repository.id],
                machine: MachineMark(repository, in: store),
                path: store.machine(for: repository)?.abbreviated(repository.path)
                    ?? (repository.path as NSString).abbreviatingWithTildeInPath,
                colors: colors,
                isIncluded: inclusionBinding(for: repository),
                onSettings: { onRepositorySettings(repository.id) },
                onMove: { offset in
                    if !row.isNested {
                        store.moveProject(row.project.id, in: groupID, by: offset, includeHidden: true)
                    } else if let order = RepositoryOrdering.siblingOrder(moving: repository.id, by: offset, in: row.project.checkouts) {
                        store.reorderSiblings(order)
                    }
                }
            )
        } else {
            ProjectRow(
                project: row.project,
                summaries: row.project.checkouts.filter { !$0.isHidden }.compactMap { store.summaries[$0.id] },
                places: store.machines.compactMap { machine in
                    let count = row.project.checkouts.filter { $0.machineID == machine.id }.count
                    return count > 0 ? "\(count) on \(machine.name)" : nil
                },
                colors: colors,
                isOpen: openProjects.contains(row.project.id),
                onToggle: { openProjects.formSymmetricDifference([row.project.id]) },
                onMove: { store.moveProject(row.project.id, in: groupID, by: $0, includeHidden: true) }
            )
        }
    }

    /// Projects move among projects, checkouts within theirs. A drop anywhere else snaps to the
    /// nearest allowed place.
    private func move(from offsets: IndexSet, to destination: Int) {
        guard let source = offsets.first else { return }
        let rows = rows
        let moved = rows[source]
        if moved.isNested, let repository = moved.checkout {
            guard let start = rows.firstIndex(where: { $0.isNested && $0.project.id == moved.project.id }),
                  let order = RepositoryOrdering.siblingOrder(
                      moving: repository.id, toFlatIndex: destination - start, in: moved.project.checkouts
                  )
            else { return }
            store.reorderSiblings(order)
        } else {
            let others = rows.enumerated().filter { !$0.element.isNested && $0.element.id != moved.id }
            var projects = others.map(\.element.project)
            projects.insert(moved.project, at: others.filter { $0.offset < destination }.count)
            store.reorderProjects(projects)
        }
    }

    private func menuBarPreview(for group: RepositoryGroup) -> some View {
        let totals = store.aggregateVisibleTotals(groupID: groupID)
        let image = BadgeRenderer.image(
            added: totals.added,
            removed: totals.removed,
            colors: group.diffColors,
            badgeLabel: group.badgeLabel,
            interface: .modern
        )
        return Image(nsImage: image)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .accessibilityLabel("Menu bar preview")
    }

    // MARK: - Commits

    private func commitName() {
        store.renameGroup(groupID, to: nameDraft)
    }

    private func commitLabel() {
        guard let group else { return }
        let trimmed = labelDraft.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            store.updateGroupBadgeLabel(groupID, badgeLabel: nil)
        } else {
            let position = Self.modernPosition(group.badgeLabel?.position ?? .leading)
            store.updateGroupBadgeLabel(groupID, badgeLabel: BadgeLabel(text: String(trimmed.prefix(2)), position: position))
        }
    }

    /// The modern badge draws the label before or after the counts only; the classic
    /// above/below positions read as "before".
    private static func modernPosition(_ position: BadgeLabelPosition) -> BadgeLabelPosition {
        position == .trailing ? .trailing : .leading
    }

    // MARK: - Bindings

    private func visibilityBinding(for group: RepositoryGroup) -> Binding<Bool> {
        Binding {
            !group.isHidden
        } set: { isVisible in
            store.setGroupHidden(groupID, isHidden: !isVisible)
        }
    }

    private func labelPositionBinding(for group: RepositoryGroup) -> Binding<BadgeLabelPosition> {
        Binding {
            Self.modernPosition(group.badgeLabel?.position ?? .leading)
        } set: { position in
            guard let label = group.badgeLabel else { return }
            store.updateGroupBadgeLabel(groupID, badgeLabel: BadgeLabel(text: label.text, position: position))
        }
    }

    private func tileColorBinding(for group: RepositoryGroup) -> Binding<Color> {
        Binding {
            AppColor.swiftUIColor(hex: group.diffColors.badgeBackgroundHex ?? GroupTile.defaultColorHex(index: groupIndex))
        } set: { color in
            updateColors(of: group) { $0.badgeBackgroundHex = AppColor.hex(color) }
        }
    }

    private func diffColorBinding(for group: RepositoryGroup, keyPath: WritableKeyPath<DiffColors, String>) -> Binding<Color> {
        Binding {
            AppColor.swiftUIColor(hex: group.diffColors[keyPath: keyPath])
        } set: { color in
            updateColors(of: group) { $0[keyPath: keyPath] = AppColor.hex(color) }
        }
    }

    private func updateColors(of group: RepositoryGroup, _ change: (inout DiffColors) -> Void) {
        var colors = group.diffColors
        change(&colors)
        store.updateGroupColors(groupID, diffColors: colors)
    }

    private func inclusionBinding(for repository: RepositoryConfig) -> Binding<Bool> {
        Binding {
            !(store.repositories.first { $0.id == repository.id }?.isHidden ?? false)
        } set: { isIncluded in
            store.setHidden(repository.id, isHidden: !isIncluded)
        }
    }
}

private let folderIcon: NSImage = {
    let icon = NSWorkspace.shared.icon(for: .folder)
    icon.size = NSSize(width: 22, height: 22)
    return icon
}()

/// A project with several checkouts: click to list them.
private struct ProjectRow: View {
    let project: Project
    let summaries: [RepoDiffSummary]
    /// "2 on build-box", for each other machine with checkouts.
    let places: [String]
    let colors: DiffColors
    let isOpen: Bool
    let onToggle: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        let added = summaries.reduce(0) { $0 + $1.addedLines }
        let removed = summaries.reduce(0) { $0 + $1.removedLines }
        Button(action: onToggle) {
            HStack(spacing: 10) {
                Image(nsImage: folderIcon)
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).fontWeight(.medium).lineLimit(1)
                    Text((["\(project.checkouts.count) checkouts"] + places).joined(separator: ", "))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if summaries.contains(where: { $0.errorMessage != nil }) {
                    Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.orange)
                        .help("A checkout can\u{2019}t be read")
                }
                if added + removed > 0 {
                    FileCounts(added: added, removed: removed, isBinary: false, colors: colors)
                } else if !summaries.isEmpty {
                    Text("No changes").font(.caption).foregroundStyle(.tertiary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .contextMenu {
            Button(isOpen ? "Hide Checkouts" : "Show Checkouts", action: onToggle)
            Divider()
            Button("Move Up") { onMove(-1) }
            Button("Move Down") { onMove(1) }
        }
        .accessibilityAction(named: "Move Up") { onMove(-1) }
        .accessibilityAction(named: "Move Down") { onMove(1) }
    }
}

private struct RepositoryRow: View {
    let repository: RepositoryConfig
    let isNested: Bool
    let summary: RepoDiffSummary?
    let machine: MachineMark?
    let path: String
    let colors: DiffColors
    @Binding var isIncluded: Bool
    let onSettings: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        HStack(spacing: 10) {
            if isNested {
                Image(systemName: repository.parentRepositoryID == nil ? "folder" : "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                    .padding(.leading, 20)
            } else {
                Image(nsImage: folderIcon)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(repository.displayName)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if let machine { MachineTag(name: machine.name) }
                }
                HStack(spacing: 4) {
                    BranchSubtitle(branch: summary?.branch)
                    Text(path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            if machine?.isOffline == true {
                LastSeenText(date: machine?.lastSeen).font(.caption).foregroundStyle(.tertiary)
            } else {
                status
            }

            Button(action: onSettings) {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.borderless)
            .help("Repository settings")
            .accessibilityLabel("Settings for \(repository.displayName)")
        }
        .opacity(repository.isHidden ? 0.6 : 1)
        .contextMenu {
            Button("Settings…", action: onSettings)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(repository.path, forType: .string)
            }
            Toggle("Count in totals", isOn: $isIncluded)
            Divider()
            Button("Move Up") { onMove(-1) }
            Button("Move Down") { onMove(1) }
        }
        .accessibilityAction(named: "Move Up") { onMove(-1) }
        .accessibilityAction(named: "Move Down") { onMove(1) }
    }

    @ViewBuilder
    private var status: some View {
        if repository.isHidden {
            Text("Not counted").font(.caption).foregroundStyle(.tertiary)
        } else if let summary {
            if summary.errorMessage != nil {
                Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if summary.addedLines == 0, summary.removedLines == 0 {
                Text("No changes").font(.caption).foregroundStyle(.tertiary)
            } else {
                FileCounts(added: summary.addedLines, removed: summary.removedLines, isBinary: false, colors: colors)
            }
        }
    }
}
