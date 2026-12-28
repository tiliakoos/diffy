import DiffyCore
import SwiftUI

private func isLocalOnly(_ commit: RecentCommitSummary) -> Bool {
    if case .localOnly = commit.publicationStatus { true } else { false }
}

private func upstreamName(_ commits: [RecentCommitSummary]) -> String? {
    commits.lazy.compactMap { commit -> String? in
        switch commit.publicationStatus {
        case .onUpstream(let upstream), .localOnly(let upstream): upstream
        case .noUpstream: nil
        }
    }.first
}

/// Unpushed commits among those loaded, "5+" when every loaded commit is unpushed (the
/// upstream is further back than Diffy looked).
private func unpushedLabel(_ commits: [RecentCommitSummary]) -> String? {
    let count = commits.filter(isLocalOnly).count
    guard count > 0 else { return nil }
    return count == commits.count ? "\(count)+" : "\(count)"
}

struct HistoryRow: View {
    let repository: RepositoryConfig
    let branch: BranchInfo?
    let machine: MachineMark?
    let project: Project?
    let history: CommitHistoryState?
    let errorTitle: String?
    let onOpen: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        if let onOpen {
            Button(action: onOpen) { label }
                .buttonStyle(.plain)
                .background(.primary.opacity(isHovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
                .onHover { isHovering = $0 }
        } else {
            label
        }
    }

    private var label: some View {
        let commits = history?.commits ?? []
        return HStack(spacing: 6) {
            CheckoutLabel(repository: repository, branch: branch, machine: machine, project: project)
            Group {
                if let errorTitle {
                    Text(errorTitle).foregroundStyle(.orange)
                } else if let error = history?.errorMessage {
                    Text("History unavailable").foregroundStyle(.orange).help(error)
                } else if let unpushed = unpushedLabel(commits) {
                    Text("\(unpushed) not pushed").foregroundStyle(.orange)
                        .help("Compared with your local copy of \(upstreamName(commits) ?? "the upstream").")
                } else if commits.first?.publicationStatus == .noUpstream {
                    Text("No upstream").foregroundStyle(.secondary)
                } else if history?.isLoading == false && commits.isEmpty {
                    Text("No commits").foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11))
            .fixedSize()
            if onOpen != nil {
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .help(history?.commits.first?.subject ?? repository.displayName)
    }
}

/// One repository's recent commits. Each unpushed commit has an orange dot; when they're all
/// at the top, one line marks where the upstream starts. Loads lazily; the store decides whether
/// a reopen needs a refetch.
struct CommitList: View {
    @ObservedObject var store: DiffyStore
    let repository: RepositoryConfig
    let colors: DiffColors
    let copiedKey: String?
    let onCopy: (String, String) -> Void
    let onCopyPath: (String, RepositoryConfig) -> Void

    let selected: RecentCommitSummary?
    let onSelect: (RecentCommitSummary) -> Void

    /// A commit's file list is capped like the working tree's, so one huge merge can't freeze
    /// the popover.
    private static let detailLimit = 50

    private var history: CommitHistoryState? {
        store.commitHistories[repository.id]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected {
                let key = "commit:\(repository.id.uuidString):\(selected.sha)"
                VStack(alignment: .leading, spacing: 5) {
                    Text(selected.subject.isEmpty ? "(no message)" : selected.subject)
                        .lineLimit(3).textSelection(.enabled)
                        .help(selected.subject)
                    HStack {
                        Button { onCopy(selected.sha, key) } label: {
                            Label(copiedKey == key ? "Copied" : selected.shortSHA, systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.plain)
                        .help("Copy SHA")
                        Text(compactAge(since: selected.committedAt))
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(8)
                Divider()
                details(for: selected.sha)
            } else {
                content
            }
        }
        .onAppear {
            store.loadRecentCommits(repositoryID: repository.id)
            if let selected {
                store.loadCommitDetails(repositoryID: repository.id, sha: selected.sha)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        let commits = history?.commits ?? []
        if history?.isLoading != false, commits.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        } else if let error = history?.errorMessage, commits.isEmpty {
            note(error)
        } else if commits.isEmpty {
            note("No commits yet")
        } else {
            let upstream = upstreamName(commits)
            let noUpstream = commits.contains { $0.publicationStatus == .noUpstream }
            // After a merge, `git log`'s date order can put a pushed commit between unpushed
            // ones. The divider is only drawn when the unpushed commits are all at the top.
            let firstPushed = commits.firstIndex { !isLocalOnly($0) } ?? commits.count
            let isPrefix = !noUpstream && firstPushed > 0 && !commits[firstPushed...].contains(where: isLocalOnly)

            ForEach(Array(commits.enumerated()), id: \.element.sha) { index, commit in
                if isPrefix, index == firstPushed, let upstream {
                    UpstreamLine(title: "Pushed", help: "On the local copy of \(upstream)")
                }
                commitRow(commit)
            }
            if let error = history?.errorMessage {
                note(error)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    private func commitRow(_ commit: RecentCommitSummary) -> some View {
        let key = "commit:\(repository.id.uuidString):\(commit.sha)"
        return CommitRow(
            commit: commit,
            showsCopied: copiedKey == key,
            onOpen: { onSelect(commit) },
            onCopySHA: { onCopy(commit.sha, key) },
            onCopySubject: { onCopy(commit.subject, key) }
        )
    }

    @ViewBuilder
    private func details(for sha: String) -> some View {
        if let details = store.commitDetails[repository.id], details.sha == sha {
            let files = details.files.filter { MenuFiles.includes(path: $0.path, isBinary: $0.isBinary) }
            if details.isLoading {
                ProgressView().controlSize(.mini).frame(maxWidth: .infinity).padding(.vertical, 4)
            } else if let error = details.errorMessage {
                note(error)
            } else if files.isEmpty {
                note("No visible file changes")
            } else {
                ForEach(files.prefix(Self.detailLimit)) { file in
                    ChangeRowLabel(
                        path: file.path,
                        status: file.displayStatus,
                        added: file.addedLines,
                        removed: file.removedLines,
                        isBinary: file.isBinary,
                        colors: colors,
                        showsCopied: copiedKey == fileCopiedKey(file.path, in: repository)
                    ) {
                        EmptyView()
                    }
                    .frame(height: 26)
                    .padding(.horizontal, 8)
                    .contextMenu {
                        Button("Copy Full Path") { onCopyPath(file.path, repository) }
                        Button("Open Current Version") {
                            EditorLauncher.openCurrentVersion(path: file.path, in: repository, on: store.machine(for: repository), onError: store.reportEditorError)
                        }
                        .disabled(!EditorLauncher.currentVersionExists(path: file.path, in: repository))
                    }
                }
                .environment(\.countLanes, CountLanes(files.prefix(Self.detailLimit).map { ($0.addedLines, $0.removedLines) }))
                if files.count > Self.detailLimit {
                    let more = files.count - Self.detailLimit
                    note("and \(more.formatted(.number)) more \(more == 1 ? "file" : "files")")
                }
            }
        } else if history?.commits.contains(where: { $0.sha == sha }) == true {
            ProgressView().controlSize(.mini).frame(maxWidth: .infinity).padding(.vertical, 8)
        } else {
            note(history?.errorMessage ?? "Commit no longer in recent history")
        }
    }
}

/// Only clip and fade when the natural single-line width exceeds the available space.
private struct CommitSubject: View {
    let text: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(text).lineLimit(1)
            Text(" ")
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) { Text(text).lineLimit(1).fixedSize() }
                .clipped()
                .mask {
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 28)
                    }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(text)
    }
}

private struct CommitRow: View {
    let commit: RecentCommitSummary
    let showsCopied: Bool
    let onOpen: () -> Void
    let onCopySHA: () -> Void
    let onCopySubject: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 6) {
                CommitSubject(text: commit.subject.isEmpty ? "(no message)" : commit.subject)
                Text(showsCopied ? "Copied" : compactAge(since: commit.committedAt))
                    .font(.system(size: 11))
                    .foregroundStyle(showsCopied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: 40, alignment: .trailing)
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .frame(height: 34)
            .padding(.horizontal, 8)
            .overlay(alignment: .leading) {
                if isLocalOnly(commit) {
                    Circle().fill(Color.orange).frame(width: 5, height: 5)
                        .padding(.leading, 1)
                        .accessibilityLabel("Not pushed")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Copy SHA", action: onCopySHA)
            Button("Copy Subject", action: onCopySubject)
        }
        .help("\(commit.subject)\n\(help)")
    }

    private var help: String {
        switch commit.publicationStatus {
        case .onUpstream(let upstream):
            "On \(upstream), according to your local copy. Diffy does not fetch."
        case .localOnly(let upstream):
            "Not on \(upstream) yet, according to your local copy. Diffy does not fetch."
        case .noUpstream:
            "This branch has no configured upstream."
        }
    }
}
