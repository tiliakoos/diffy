import AppKit
import DiffyCore
import SwiftUI

/// One card per project, in Changes and History alike. Checkouts with something to show are
/// listed in it; the quiet ones fold into one line.
struct PopoverView: View {
    @ObservedObject var store: DiffyStore
    let groupID: UUID
    let onOpenWindow: () -> Void
    let onClose: () -> Void

    private enum Segment: Equatable {
        case changes
        case history
        case commits(UUID)
        case files(UUID, RecentCommitSummary)
    }

    /// A card's top row, which is also where to grab the card, or a checkout listed inside it.
    /// A project's id is its first checkout's, so the two need telling apart.
    private enum Row: Equatable {
        case card(UUID)
        case checkout(UUID)
    }

    @State private var segment: Segment = .changes
    @State private var shownFileLimits: [UUID: Int] = [:]
    /// Projects showing their quiet checkouts too, keyed by segment and project.
    @State private var openFolds: Set<String> = []
    @State private var copiedKey: String?
    @State private var pendingWorktreeRemoval: UUID?
    @State private var hoveredRow: Row?

    // Drag to reorder (see `PlatterReorder`).
    @State private var reorder: PlatterReorder?
    @State private var reorderCancelled = false
    @State private var platterFrames: [UUID: CGRect] = [:]
    @State private var scrollMetrics = ScrollMetrics()
    @State private var scrollPosition = ScrollPosition()
    @State private var autoScroll = 0

    nonisolated private static let plattersSpace = "popoverPlatters"
    private static let viewportSpace = "popoverViewport"
    /// How close to the top or bottom edge a drag starts scrolling the list.
    private static let autoScrollEdge: CGFloat = 28

    private static let previewFileCount = 4
    /// Rows added per "Show more". Every row on screen is laid out at once on the main thread
    /// when the popover opens or resizes, so this cap is what keeps a change with thousands of
    /// files from freezing the app.
    private static let pageSize = 50

    var body: some View {
        VStack(spacing: 0) {
            header
            if let editorError = store.lastEditorError {
                editorErrorBanner(editorError)
            }
            content
            MenuRow(title: "Open Diffy", shortcut: "⌘O", action: onOpenWindow)
                .keyboardShortcut("o", modifiers: .command)
                .padding(.top, 6)
        }
        .padding(.bottom, 6)
        .frame(width: 356)
        .font(.system(size: 12))
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: segment) {
            scrollPosition.scrollTo(edge: .top)
            copiedKey = nil
        }
        .onChange(of: repositories.map(\.id)) { _, ids in
            switch segment {
            case .commits(let id), .files(let id, _):
                if !ids.contains(id) { segment = ids.count > 1 ? .history : .changes }
            case .history:
                if ids.count < 2 { segment = .changes }
            case .changes: break
            }
        }
        .onExitCommand {
            if reorder != nil {
                cancelReorder()
            } else {
                goBack()
            }
        }
        .task(id: copiedKey) {
            guard let copiedKey else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, self.copiedKey == copiedKey else { return }
            withAnimation(.easeOut(duration: 0.15)) {
                self.copiedKey = nil
            }
        }
        .confirmationDialog(
            "Remove worktree?",
            isPresented: worktreeRemovalPresented,
            titleVisibility: .visible
        ) {
            Button("Remove Worktree", role: .destructive) {
                if let id = pendingWorktreeRemoval {
                    store.clearWorktreeRemovalError()
                    store.removeWorktree(repositoryID: id)
                }
                pendingWorktreeRemoval = nil
            }
            Button("Cancel", role: .cancel) {
                pendingWorktreeRemoval = nil
            }
        } message: {
            Text(pendingWorktreeRemoval.map(store.worktreeRemovalMessage(for:)) ?? "")
        }
    }

    // MARK: - Data

    private var group: RepositoryGroup? {
        store.groups.first { $0.id == groupID }
    }

    private var repositories: [RepositoryConfig] {
        store.orderedRepositories(in: groupID, includeHidden: false)
    }

    private var projects: [Project] {
        store.projects(in: groupID, includeHidden: false)
    }

    private var singleRepository: RepositoryConfig? {
        repositories.count == 1 ? repositories[0] : nil
    }

    private var colors: DiffColors {
        group?.diffColors ?? .default
    }

    /// A repository's files split for display. A conflicted file shows up as both staged and
    /// unstaged in git's output; it is listed once, under Conflicts.
    private struct FileSplit {
        var conflicts: [ChangedFileSummary] = []
        var staged: [ChangedFileSummary] = []
        var unstaged: [ChangedFileSummary] = []

        var all: [ChangedFileSummary] { conflicts + staged + unstaged }
        var count: Int { conflicts.count + staged.count + unstaged.count }
    }

    private func split(_ summary: RepoDiffSummary) -> FileSplit {
        var result = FileSplit()
        for file in summary.stagedFiles + summary.unstagedFiles where file.displayStatus == "!" {
            if let index = result.conflicts.firstIndex(where: { $0.path == file.path }) {
                let existing = result.conflicts[index]
                if file.addedLines + file.removedLines > existing.addedLines + existing.removedLines {
                    result.conflicts[index] = file
                }
            } else {
                result.conflicts.append(file)
            }
        }
        result.staged = summary.stagedFiles.filter { $0.displayStatus != "!" }
        result.unstaged = summary.unstagedFiles.filter { $0.displayStatus != "!" }
        return result
    }

    private func isClean(_ repository: RepositoryConfig) -> Bool {
        guard let summary = store.summaries[repository.id], summary.errorMessage == nil else { return false }
        return !summary.stagedFiles.contains(where: \.isVisibleInMenu)
            && !summary.unstagedFiles.contains(where: \.isVisibleInMenu)
    }

    /// Whether History has something to say about a checkout: commits to push, or a failure.
    private func needsPush(_ repository: RepositoryConfig) -> Bool {
        let history = store.commitHistories[repository.id]
        return store.summaries[repository.id]?.errorMessage != nil
            || history?.errorMessage != nil
            || history?.commits.contains(where: isLocalOnly) == true
    }

    private func isLocalOnly(_ commit: RecentCommitSummary) -> Bool {
        if case .localOnly = commit.publicationStatus { true } else { false }
    }

    private func foldKey(_ project: Project) -> String {
        "\(segment == .changes ? "changes" : "history"):\(project.id.uuidString)"
    }

    // MARK: - Header

    private func goBack() {
        switch segment {
        case .changes: onClose()
        case .history: segment = .changes
        case .commits: segment = singleRepository == nil ? .history : .changes
        case .files(let id, _): segment = .commits(id)
        }
    }

    private var header: some View {
        let name = singleRepository?.displayName ?? group?.name ?? ""
        let title = name.isEmpty ? "Diffy" : name
        return HStack(spacing: 12) {
            switch segment {
            case .changes:
                Text(title).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                Button("History →") {
                    segment = singleRepository.map { .commits($0.id) } ?? .history
                }
                .opacity(repositories.isEmpty ? 0 : 1)
                .disabled(repositories.isEmpty)
                .fixedSize()
            case .history:
                backHeader("Changes", title: "History", context: title)
            case .commits:
                backHeader(singleRepository == nil ? "Repositories" : "Changes", title: "Commits", context: title)
            case .files(let id, _):
                backHeader("Commits", title: "Files", context: repositories.first { $0.id == id }?.displayName ?? title)
            }
        }
        .buttonStyle(.link)
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    @ViewBuilder
    private func backHeader(_ destination: String, title: String, context: String) -> some View {
        Button("← \(destination)", action: goBack)
            .frame(maxWidth: .infinity, alignment: .leading)
        Text(title).fontWeight(.semibold).fixedSize()
        Text(context).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func editorErrorBanner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button("Dismiss", action: store.clearEditorError)
                .buttonStyle(.borderless)
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .padding(.horizontal, 8)
        .padding(.top, 4)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if group == nil {
            unavailable("Group Not Found", symbol: "questionmark.folder",
                        message: "This menu-bar item is no longer associated with a group.")
        } else if repositories.isEmpty {
            if store.repositories.contains(where: { $0.groupID == groupID }) {
                unavailable("Nothing Counted", symbol: "eye.slash",
                            message: "Every repository in this group is excluded from its totals. Turn one back on in Diffy.") {
                    Button("Open Diffy", action: onOpenWindow)
                }
            } else {
                unavailable("No Repositories", symbol: "folder.badge.plus",
                            message: "Add a repository to start tracking its changes.") {
                    Button("Add Repository…", action: addRepository)
                }
            }
        } else {
            let fades = scrollMetrics.content - scrollMetrics.offset - scrollMetrics.viewport > 4
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    offlineNotice
                    switch segment {
                    case .changes: changes
                    case .history: history
                    case .commits(let id): commitList(id)
                    case .files(let id, let commit): commitList(id, selected: commit)
                    }
                }
                .coordinateSpace(.named(Self.plattersSpace))
                .padding(.horizontal, 8)
            }
            .scrollIndicators(.never)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                ScrollMetrics(
                    offset: geometry.contentOffset.y,
                    viewport: geometry.containerSize.height,
                    content: geometry.contentSize.height
                )
            } action: { _, metrics in
                scrollMetrics = metrics
            }
            .coordinateSpace(.named(Self.viewportSpace))
            .frame(maxHeight: 520)
            .fixedSize(horizontal: false, vertical: true)
            // A list that runs past the bottom fades out there, so it reads as "more below".
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, fades ? .clear : .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                }
            }
            .task(id: autoScroll) {
                await runAutoScroll()
            }
        }
    }

    // MARK: - Changes

    @ViewBuilder
    private var changes: some View {
        if let single = singleRepository {
            let branch = branchLabel(store.summaries[single.id]?.branch)
            let mark = MachineMark(single, in: store)
            if branch != nil || mark != nil {
                HStack(spacing: 8) {
                    if let branch { BranchLabel(text: branch) }
                    if let mark {
                        MachineTag(name: mark.name)
                        if mark.isOffline {
                            LastSeenText(date: mark.lastSeen).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            }
            if let summary = store.summaries[single.id]?.menuSummary {
                if let error = summary.errorMessage {
                    errorBox(error, in: single)
                } else if summary.stagedFiles.isEmpty, summary.unstagedFiles.isEmpty {
                    cleanLine(for: single)
                } else {
                    let files = split(summary)
                    Group {
                        fileSections(files, limit: shownLimit(for: single), in: single)
                        pagingRow(for: single, total: files.count)
                    }
                    .environment(\.countLanes, projects.first.map(lanes(for:)) ?? CountLanes())
                    .opacity(store.isOffline(single) ? 0.55 : 1)
                }
            } else if let mark, mark.isOffline {
                Text("\(mark.name) hasn\u{2019}t answered yet.")
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .help(single.machineID.flatMap { store.machineStates[$0]?.problem?.message } ?? "")
            } else {
                checking
            }
        } else {
            ForEach(projects) { project in
                reorderable(project.id) {
                    card(project)
                }
            }
        }
    }

    /// Keep the gap inside the measured drag frame so reordering moves the whole card.
    private struct RepositoryCard: ViewModifier {
        func body(content: Content) -> some View {
            content
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                .padding(.bottom, 5)
        }
    }

    @ViewBuilder
    private func card(_ project: Project) -> some View {
        Group {
            if project.checkouts.count == 1 {
                VStack(alignment: .leading, spacing: 0) {
                    checkout(project.checkouts[0], in: project)
                }
                .padding(.bottom, isClean(project.checkouts[0]) ? 0 : 6)
            } else {
                checkouts(of: project)
            }
        }
        .environment(\.countLanes, lanes(for: project))
        .modifier(RepositoryCard())
    }

    /// A project with several checkouts: its totals, then the checkouts that have changes. The
    /// rest are one line, or nothing at all when the whole project is clean.
    private func checkouts(of project: Project) -> some View {
        let unread = project.checkouts.filter { store.summaries[$0.id] == nil }
        let clean = project.checkouts.filter(isClean)
        let changed = project.checkouts.filter { store.summaries[$0.id] != nil && !isClean($0) }
        let isOpen = openFolds.contains(foldKey(project))
        let quiet = clean.count + unread.count
        let quietTitle = [
            clean.isEmpty ? nil : "\(clean.count) clean checkout\(clean.count == 1 ? "" : "s")",
            unread.isEmpty ? nil : "\(unread.count) not read yet",
        ].compactMap { $0 }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 0) {
            projectRow(project, changed: changed, unread: unread, quietTitle: quietTitle)
            if !changed.isEmpty || isOpen {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(isOpen ? project.checkouts : changed) { repository in
                        checkout(repository, in: project)
                    }
                    if quiet > 0 {
                        DisclosureRow(title: isOpen ? "Hide \(quietTitle)" : quietTitle, isExpanded: isOpen) {
                            toggleFold(foldKey(project))
                        }
                    }
                }
                .modifier(WorktreeGuide(expanded: true))
            }
        }
    }

    private func projectRow(_ project: Project, changed: [RepositoryConfig], unread: [RepositoryConfig], quietTitle: String) -> some View {
        let summaries = changed.compactMap { store.summaries[$0.id]?.menuSummary }
        let added = summaries.reduce(0) { $0 + $1.addedLines }
        let removed = summaries.reduce(0) { $0 + $1.removedLines }
        let folds = changed.isEmpty
        let row = Row.card(project.id)
        return handle(row, on: HStack(spacing: 6) {
            Button {
                toggleFold(foldKey(project))
            } label: {
                Text(project.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsActions(row) {
                if canReorder { dragGrip }
                actionsMenu(for: project.name) { projectMenuItems(project, quietTitle: folds ? quietTitle : nil) }
            }
            if added + removed > 0 {
                FileCounts(added: added, removed: removed, isBinary: false, hidesZero: true, colors: colors)
                    .fontWeight(.medium)
            } else if changed.isEmpty {
                if let waiting = unread.first(where: { !store.isOffline($0) }) ?? unread.first {
                    unreadMark(for: waiting)
                } else {
                    cleanMark
                }
            }
        }
        .padding(.horizontal, 8)
        .help(folds ? "\(quietTitle). Click to \(openFolds.contains(foldKey(project)) ? "hide" : "show")." : "")
        .contextMenu { projectMenuItems(project, quietTitle: folds ? quietTitle : nil) })
    }

    @ViewBuilder
    private func projectMenuItems(_ project: Project, quietTitle: String?) -> some View {
        if let quietTitle {
            Button((openFolds.contains(foldKey(project)) ? "Hide " : "Show ") + quietTitle) { toggleFold(foldKey(project)) }
            Divider()
        }
        ForEach(project.checkouts) { repository in
            Menu(menuTitle(repository)) { repositoryMenuItems(repository) }
        }
    }

    private func menuTitle(_ repository: RepositoryConfig) -> String {
        let branch = branchLabel(distinctBranch(store.summaries[repository.id]?.branch, for: repository))
        let place = store.machine(for: repository).map { " on \($0.name)" } ?? ""
        return repository.displayName + (branch.map { " (\($0))" } ?? "") + place
    }

    private func showsActions(_ row: Row) -> Bool {
        guard let reorder else { return hoveredRow == row }
        return row == .card(reorder.id)
    }

    /// Hover tracking and, for a card's top row, dragging the card.
    private func handle(_ row: Row, on content: some View) -> some View {
        var id: UUID?
        if case .card(let card) = row { id = card }
        return content
            .onHover { hovering in
                if hovering {
                    hoveredRow = row
                } else if hoveredRow == row {
                    hoveredRow = nil
                }
            }
            .modifier(ReorderHandle(
                isEnabled: id != nil && canReorder,
                isDragging: id != nil && reorder?.id == id,
                gesture: reorderGesture(for: id ?? groupID),
                onHover: { _ in }
            ))
    }

    /// One pair of count columns for a card: the widest total or file count in it.
    private func lanes(for project: Project) -> CountLanes {
        var counts: [(added: Int, removed: Int)] = []
        var total = (added: 0, removed: 0)
        for repository in project.checkouts {
            guard let summary = store.summaries[repository.id]?.menuSummary, summary.errorMessage == nil else { continue }
            total.added += summary.addedLines
            total.removed += summary.removedLines
            for file in summary.stagedFiles + summary.unstagedFiles {
                counts.append((file.addedLines, file.removedLines))
            }
        }
        return CountLanes(counts + [total])
    }

    @ViewBuilder
    private func checkout(_ repository: RepositoryConfig, in project: Project) -> some View {
        let summary = store.summaries[repository.id]?.menuSummary
        repositoryRow(repository, summary: summary, in: project)
        if let summary, summary.errorMessage == nil {
            repositoryFiles(repository, summary: summary)
                .opacity(store.isOffline(repository) ? 0.55 : 1)
        }
    }

    private func repositoryRow(_ repository: RepositoryConfig, summary: RepoDiffSummary?, in project: Project) -> some View {
        let error = summary?.errorMessage
        let row = project.checkouts.count == 1 ? Row.card(repository.id) : .checkout(repository.id)
        return handle(row, on: HStack(spacing: 6) {
            CheckoutLabel(
                repository: repository,
                branch: error == nil ? summary?.branch : nil,
                machine: MachineMark(repository, in: store),
                project: project
            )
            if showsActions(row) {
                if canReorder, project.checkouts.count == 1 { dragGrip }
                actionsMenu(for: repository.displayName) { repositoryMenuItems(repository) }
            }
            repositoryTrailing(repository, summary: summary)
                .opacity(store.isOffline(repository) ? 0.55 : 1)
        }
        .padding(.horizontal, 8)
        .help(error ?? "")
        .contextMenu { repositoryMenuItems(repository) })
    }

    private var dragGrip: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 20)
            .help("Drag to reorder")
            .accessibilityHidden(true)
    }

    private var cleanMark: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .accessibilityLabel("No changes")
    }

    @ViewBuilder
    private func unreadMark(for repository: RepositoryConfig) -> some View {
        if store.isOffline(repository) {
            Text("\u{2013}").foregroundStyle(.secondary).accessibilityLabel("Not read yet")
        } else {
            ProgressView().controlSize(.mini)
        }
    }

    @ViewBuilder
    private func repositoryTrailing(_ repository: RepositoryConfig, summary: RepoDiffSummary?) -> some View {
        if let error = summary?.errorMessage {
            Label(errorTitle(for: error, in: repository), systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize()
        } else if let summary {
            if summary.stagedFiles.isEmpty && summary.unstagedFiles.isEmpty {
                cleanMark
            } else if summary.addedLines + summary.removedLines > 0 {
                FileCounts(
                    added: summary.addedLines,
                    removed: summary.removedLines,
                    isBinary: false,
                    hidesZero: true,
                    colors: colors
                )
                .fontWeight(.medium)
            }
        } else {
            unreadMark(for: repository)
        }
    }

    /// Files under a repository in a group: the four that matter most (conflicts first, then the
    /// largest) until asked for more, then pages of 50 in Conflicts / Staged / Unstaged.
    @ViewBuilder
    private func repositoryFiles(_ repository: RepositoryConfig, summary: RepoDiffSummary) -> some View {
        let files = split(summary)
        if files.count > 0 {
            VStack(alignment: .leading, spacing: 0) {
                if let limit = shownFileLimits[repository.id] {
                    fileSections(files, limit: limit, in: repository)
                    pagingRow(for: repository, total: files.count)
                } else {
                    let largest = (files.staged + files.unstaged)
                        .sorted { $0.addedLines + $0.removedLines > $1.addedLines + $1.removedLines }
                    ForEach(Array((files.conflicts + largest).prefix(Self.previewFileCount))) { file in
                        fileRow(file, in: repository)
                    }
                    if files.count > Self.previewFileCount {
                        let more = files.count - Self.previewFileCount
                        DisclosureRow(title: more == 1 ? "1 more file" : "\(more.formatted(.number)) more files", isExpanded: false) {
                            shownFileLimits[repository.id] = Self.pageSize
                        }
                    }
                }
            }
            .padding(.leading, 12)
        }
    }

    /// Conflicts, Staged and Unstaged, never more rows in total than `limit`.
    @ViewBuilder
    private func fileSections(_ files: FileSplit, limit: Int, in repository: RepositoryConfig) -> some View {
        let sections = [("Conflicts", files.conflicts, true), ("Staged", files.staged, false), ("Unstaged", files.unstaged, false)]
        let shown = sections.reduce(into: (left: limit, out: [(String, [ChangedFileSummary], Bool)]())) { state, section in
            guard !section.1.isEmpty, state.left > 0 else { return }
            state.out.append((section.0, Array(section.1.prefix(state.left)), section.2))
            state.left -= section.1.count
        }.out
        ForEach(shown, id: \.0) { title, rows, isWarning in
            SectionTitle(title: title, isWarning: isWarning)
            ForEach(rows) { file in
                fileRow(file, in: repository)
            }
        }
    }

    /// A single repository shows a page of 50; a group's repositories start with four.
    private func shownLimit(for repository: RepositoryConfig) -> Int {
        shownFileLimits[repository.id] ?? (singleRepository == nil ? Self.previewFileCount : Self.pageSize)
    }

    @ViewBuilder
    private func pagingRow(for repository: RepositoryConfig, total: Int) -> some View {
        let shown = min(shownLimit(for: repository), total)
        let remaining = total - shown
        let isPaged = shownFileLimits[repository.id] != nil
        if remaining > 0 || isPaged {
            HStack(spacing: 0) {
                if remaining > 0 {
                    let page = min(Self.pageSize, remaining)
                    DisclosureRow(
                        title: remaining > page ? "Show \(page) more of \(remaining.formatted(.number)) files" : "Show \(page) more files",
                        isExpanded: false
                    ) {
                        shownFileLimits[repository.id] = shown + Self.pageSize
                    }
                }
                if isPaged {
                    DisclosureRow(title: "Show fewer", isExpanded: true) {
                        shownFileLimits[repository.id] = nil
                    }
                }
            }
        }
    }

    private func fileRow(_ file: ChangedFileSummary, in repository: RepositoryConfig) -> some View {
        FileRow(
            file: file,
            colors: colors,
            showsCopied: copiedKey == fileCopiedKey(file.path, in: repository),
            onOpen: { EditorLauncher.open(file: file, in: repository, on: store.machine(for: repository), onError: store.reportEditorError) },
            onReveal: repository.machineID == nil ? { reveal(fileURL(file.path, in: repository)) } : nil,
            onCopyPath: { copyPath(file.path, repository) }
        )
    }

    /// A clean single repository: one line, plus the last commit and whether it's pushed.
    private func cleanLine(for repository: RepositoryConfig) -> some View {
        let last = store.commitHistories[repository.id]?.commits.first
        return HStack(spacing: 9) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("No visible changes.")
                    .font(.callout)
                if let last {
                    let age = compactAge(since: last.committedAt)
                    HStack(spacing: 0) {
                        Text("\u{201C}\(last.subject)\u{201D}")
                            .lineLimit(1)
                            .truncationMode(.tail)
                        let when = age == "now" ? "just now" : "\(age) ago"
                        Text("  ·  \(when)  ·  \(publicationText(last.publicationStatus))")
                            .fixedSize()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .onAppear {
            store.loadRecentCommits(repositoryID: repository.id)
        }
    }

    private func publicationText(_ status: CommitPublicationStatus) -> Text {
        switch status {
        case .localOnly: Text("not pushed").foregroundStyle(.orange)
        case .noUpstream: Text("no upstream")
        case .onUpstream: Text("pushed")
        }
    }

    private var checking: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Checking…").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    // MARK: - History

    @ViewBuilder
    private var history: some View {
        ForEach(projects) { project in
            Group {
                if project.checkouts.count == 1 {
                    historyEntry(project.checkouts[0], in: project)
                } else {
                    historyCheckouts(of: project)
                }
            }
            .onAppear {
                project.checkouts.forEach { store.loadRecentCommits(repositoryID: $0.id) }
            }
            .modifier(RepositoryCard())
        }
    }

    /// A project with several checkouts: the ones with something to push, the rest behind a click.
    private func historyCheckouts(of project: Project) -> some View {
        let shown = project.checkouts.filter(needsPush)
        let quiet = project.checkouts.filter { !needsPush($0) }
        let noUpstream = quiet.filter { store.commitHistories[$0.id]?.commits.first?.publicationStatus == .noUpstream }.count
        let quietTitle = [
            quiet.count > noUpstream ? "\(quiet.count - noUpstream) pushed" : nil,
            noUpstream > 0 ? "\(noUpstream) without upstream" : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        let isOpen = openFolds.contains(foldKey(project))
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                toggleFold(foldKey(project))
            } label: {
                HStack(spacing: 6) {
                    Text(project.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    if shown.isEmpty {
                        Group {
                            Text(quietTitle).fixedSize()
                            Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0))
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen || !shown.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(isOpen ? project.checkouts : shown) { historyEntry($0, in: project) }
                    if !shown.isEmpty, !quiet.isEmpty {
                        DisclosureRow(title: isOpen ? "Hide \(quietTitle)" : quietTitle, isExpanded: isOpen) {
                            toggleFold(foldKey(project))
                        }
                    }
                }
                .modifier(WorktreeGuide(expanded: true))
            }
        }
    }

    private func historyEntry(_ repository: RepositoryConfig, in project: Project) -> some View {
        HistoryRow(
            repository: repository,
            branch: store.summaries[repository.id]?.branch,
            machine: MachineMark(repository, in: store),
            project: project,
            history: store.commitHistories[repository.id],
            errorTitle: store.summaries[repository.id]?.errorMessage.map { errorTitle(for: $0, in: repository) },
            onOpen: { segment = .commits(repository.id) }
        )
        .contextMenu { repositoryMenuItems(repository) }
    }

    @ViewBuilder
    private func commitList(_ id: UUID, selected: RecentCommitSummary? = nil) -> some View {
        if let repository = repositories.first(where: { $0.id == id }) {
            if let error = store.summaries[id]?.errorMessage {
                errorBox(error, in: repository)
            } else {
                if selected == nil {
                    HistoryRow(repository: repository, branch: store.summaries[id]?.branch,
                               machine: MachineMark(repository, in: store), project: nil,
                               history: store.commitHistories[id], errorTitle: nil, onOpen: nil)
                        .contextMenu { repositoryMenuItems(repository) }
                }
                CommitList(
                    store: store,
                    repository: repository,
                    colors: colors,
                    copiedKey: copiedKey,
                    onCopy: copyToPasteboard,
                    onCopyPath: copyPath,
                    selected: selected,
                    onSelect: { segment = .files(id, $0) }
                )
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: - Reordering

    /// A card that can be dragged among the others. Cards only move by offset while dragging;
    /// the store's order changes once, on drop.
    private func reorderable<Content: View>(_ id: UUID, @ViewBuilder content: () -> Content) -> some View {
        let isMoving = reorder?.id == id
        let offset = reorder?.offset(for: id, scrollOffset: scrollMetrics.offset) ?? 0
        let tracksPointer = isMoving && reorder?.settledTranslation == nil
        return content()
            .background {
                if isMoving {
                    // Lifted: opaque so the rows sliding beneath don't show through, with a shadow.
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                }
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(Self.plattersSpace))
            } action: { frame in
                // Frames are snapshotted when a drag starts; offsets mustn't feed back into them.
                if reorder == nil {
                    platterFrames[id] = frame
                }
            }
            .offset(y: offset)
            .animation(tracksPointer ? nil : .snappy(duration: 0.2), value: offset)
            .zIndex(isMoving ? 1 : 0)
            .accessibilityAction(named: "Move Up") {
                store.moveProject(id, in: groupID, by: -1, includeHidden: false)
            }
            .accessibilityAction(named: "Move Down") {
                store.moveProject(id, in: groupID, by: 1, includeHidden: false)
            }
    }

    private var canReorder: Bool {
        segment == .changes && projects.count > 1
    }

    private func reorderGesture(for id: UUID) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.viewportSpace))
            .onChanged { value in
                guard !reorderCancelled else { return }
                if reorder == nil {
                    reorder = PlatterReorder(
                        id: id,
                        siblings: projects.map(\.id),
                        frames: platterFrames,
                        spacing: 0,
                        scrollOffset: scrollMetrics.offset
                    )
                }
                guard reorder != nil else { return }
                reorder?.pointerTranslation = value.translation.height
                let y = value.location.y
                autoScroll = y < Self.autoScrollEdge ? -1 : (y > scrollMetrics.viewport - Self.autoScrollEdge ? 1 : 0)
            }
            .onEnded { _ in
                autoScroll = 0
                if reorderCancelled {
                    reorderCancelled = false
                } else {
                    finishReorder()
                }
            }
    }

    /// Glide the grabbed card into its slot, then commit the order with no animation, so the
    /// cards already drawn in their new places don't move again.
    private func finishReorder() {
        guard var drag = reorder else { return }
        let target = drag.targetIndex(scrollOffset: scrollMetrics.offset)
        let order = target == drag.originalIndex ? nil : drag.order(droppingAt: target)
        drag.settledTranslation = drag.restingTranslation(for: target)
        withAnimation(.snappy(duration: 0.18)) {
            reorder = drag
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if let order {
                    let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    store.reorderProjects(order.compactMap { byID[$0] })
                }
                reorder = nil
            }
        }
    }

    /// Esc while dragging: everything slides home and the order doesn't change.
    private func cancelReorder() {
        guard var drag = reorder else { return }
        reorderCancelled = true
        autoScroll = 0
        drag.settledTranslation = 0
        withAnimation(.snappy(duration: 0.18)) {
            reorder = drag
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                reorder = nil
            }
        }
    }

    /// While a drag holds the pointer near the top or bottom edge, scroll that way.
    private func runAutoScroll() async {
        guard autoScroll != 0 else { return }
        while !Task.isCancelled, reorder != nil {
            let maxOffset = max(scrollMetrics.content - scrollMetrics.viewport, 0)
            let next = min(max(scrollMetrics.offset + CGFloat(autoScroll) * 6, 0), maxOffset)
            if next != scrollMetrics.offset {
                scrollPosition.scrollTo(y: next)
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func toggleFold(_ key: String) {
        // Snaps, no animation: the popover sizes to its content.
        if openFolds.contains(key) {
            openFolds.remove(key)
        } else {
            openFolds.insert(key)
        }
    }

    // MARK: - Repository menu

    /// A new group rebuilds every status item, including the one hosting this popover, and
    /// `StatusItemManager` updates synchronously. Close first and move on the next main-queue
    /// turn so the teardown never runs inside this view's own button action.
    private func trackSeparately(_ repositoryID: UUID, destination: RepositoryDestination) {
        onClose()
        DispatchQueue.main.async { [store] in
            store.trackWorktreeSeparately(repositoryID: repositoryID, destination: destination)
        }
    }

    /// The same items behind ⋯ and on right-click.
    @ViewBuilder
    private func repositoryMenuItems(_ repository: RepositoryConfig) -> some View {
        let summary = store.summaries[repository.id]
        if repository.machineID == nil {
            Button("Reveal in Finder") { reveal(URL(fileURLWithPath: repository.path)) }
            Divider()
        }
        Button("Copy Path") { copySilent(repository.path) }
        if case .branch(let name)? = summary?.branch {
            Button("Copy Branch Name") { copySilent(name) }
        }
        if let error = summary?.errorMessage {
            Button("Copy Error") { copySilent(error) }
        }
        if repository.isAutoManaged {
            Divider()
            Menu("Track Separately") {
                ForEach(store.groups) { group in
                    Button(group.name.isEmpty ? "Unnamed group" : group.name) {
                        trackSeparately(repository.id, destination: .existingGroup(group.id))
                    }
                }
                Divider()
                Button("New Group") {
                    trackSeparately(repository.id, destination: .newGroup)
                }
            }
            Button("Stop Tracking") {
                store.dismissWorktree(repositoryID: repository.id)
            }
            if repository.machineID == nil, !store.isGitMainWorktree(repositoryID: repository.id) {
                Button("Remove Worktree…", role: .destructive) {
                    pendingWorktreeRemoval = repository.id
                }
            }
        }
    }

    private func actionsMenu<Items: View>(for name: String, @ViewBuilder items: () -> Items) -> some View {
        Menu {
            items()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
        .accessibilityLabel("More actions for \(name)")
    }

    // MARK: - States

    /// One line per machine that doesn't answer, instead of one on each of its checkouts.
    @ViewBuilder
    private var offlineNotice: some View {
        if singleRepository == nil {
            let away = Set(repositories.filter(store.isOffline).compactMap(\.machineID))
            ForEach(store.machines.filter { away.contains($0.id) }) { machine in
                HStack(spacing: 6) {
                    Image(systemName: "wifi.slash")
                    Text(machine.name).lineLimit(1)
                    LastSeenText(date: store.machineStates[machine.id]?.lastSeen).fixedSize()
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
                .help(store.machineStates[machine.id]?.problem?.message ?? "Its counts are the last known ones.")
            }
        }
    }

    /// A single repository that can't be read: a plain title, git's own text underneath.
    private func errorBox(_ message: String, in repository: RepositoryConfig) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(errorTitle(for: message, in: repository), systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    /// A plain-language title for git's most common failures; git's own text goes in the
    /// tooltip and the Copy Error menu item.
    private func errorTitle(for message: String, in repository: RepositoryConfig) -> String {
        if repository.machineID == nil, !FileManager.default.fileExists(atPath: repository.path) {
            return "Folder not found"
        }
        let lowered = message.lowercased()
        if lowered.contains("no such file") || lowered.contains("cannot change to") {
            return "Folder not found"
        }
        if lowered.contains("not a git repository") {
            return "Not a Git repository"
        }
        if lowered.contains("timed out") {
            return "Git timed out"
        }
        return "Can\u{2019}t read repository"
    }

    private func unavailable<Actions: View>(
        _ title: String,
        symbol: String,
        message: String,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        } actions: {
            actions()
        }
        .padding(.vertical, 6)
    }

    // MARK: - Actions

    private var worktreeRemovalPresented: Binding<Bool> {
        Binding {
            pendingWorktreeRemoval != nil
        } set: { newValue in
            if !newValue { pendingWorktreeRemoval = nil }
        }
    }

    private func addRepository() {
        RepositoryPicker.chooseRepository(groups: store.groups, preselectedGroupID: groupID) { url, destination in
            store.addRepository(path: url.path, destination: destination)
        }
    }

    private func fileURL(_ relativePath: String, in repository: RepositoryConfig) -> URL {
        URL(fileURLWithPath: repository.path).appendingPathComponent(relativePath)
    }

    private func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func copyPath(_ relativePath: String, _ repository: RepositoryConfig) {
        copyToPasteboard(fileURL(relativePath, in: repository).path, key: fileCopiedKey(relativePath, in: repository))
    }

    private func copyToPasteboard(_ text: String, key: String) {
        copySilent(text)
        withAnimation(.easeOut(duration: 0.15)) {
            copiedKey = key
        }
    }

    private func copySilent(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
