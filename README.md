<p align="center">
  <img src="Resources/DiffyIcon-512.png" width="128" alt="Diffy icon">
</p>

# Diffy

A small native macOS menu bar app that shows live working-tree diff stats for your local git repositories. Local-only and read-only: no accounts, no cloud, no GitHub/GitLab.

![Diffy's menu-bar badges](assets/readme/menu-bar-status.png)

![Diffy's popover for a group of repositories](assets/readme/menu-bar-breakdown.png)

## Features

- **Groups**: each group of repositories gets its own menu-bar badge with its combined `+added / −removed` lines, its own colour and an optional label. `±` means everything is clean.
- **Popover**: click a badge to see what changed. Clean repositories take one line; changed ones list their files with status (new, deleted, renamed, conflict) and counts. Click a file to open it in your editor.
- **Worktrees**: linked worktrees are discovered automatically and shown under their repository. Clean ones at the end of the list fold away. You can track a worktree separately, stop tracking it, or remove it.
- **History**: recent commits per repository, with unpushed commits marked and the upstream shown as a divider. Diffy never fetches.
- **Your order**: drag repositories and worktrees to reorder them, in the popover or the Diffy window.
- **Diffy window** (⌘O): manage groups, colours, labels, editors and repositories. Right-click a badge to add a repository, open Settings or hide the badge.
- **`diffy` command**: everything the window does, from a terminal or a coding agent. See below.

## Install

```bash
brew tap tiliakoos/diffy
brew install --cask diffy
xattr -dr com.apple.quarantine /Applications/Diffy.app
```

Requires macOS 26. Diffy is ad-hoc signed, not notarized, so the `xattr` step is needed after every install or upgrade (`brew upgrade --cask diffy`). After an upgrade, quit Diffy and open it again: a copy left running from before the upgrade doesn't answer the `diffy` command.

## Command line and agents

The Homebrew install also puts a `diffy` command on your `PATH`. It talks to the running app (and starts it if it isn't running), so anything it changes shows up in the menu bar at once. Set Diffy up by hand, with `diffy`, or by asking a coding agent to do it; all three edit the same setup.

```bash
diffy status                          # this repository's group: counts, branches, errors
diffy status --all --files --json     # everything, with changed files, as JSON
diffy repo add                        # track the repository you're in (worktrees are found)
diffy repo add ~/code/api --group Work
diffy group set --color purple --label 🔥   # the group of the repository you're in
diffy worktree track --new-group Hotfix
diffy history --limit 20              # recent commits, unpushed ones marked
diffy export > setup.json             # the whole setup as a file…
diffy apply setup.json --dry-run      # …and back, after editing it (add --prune to remove)
diffy help --json                     # every command and option, for agents
```

Inside a repository (or any folder in it), commands that take a repository or group default to the one you're in, and paths such as `.` mean that repository's root. Every command takes `--json`; errors then come back as `{"error": {"code", "message"}}` with exit code 1 when Diffy refuses the change (the message says why), 2 for bad arguments and 3 when Diffy can't be reached. `diffy help COMMAND` shows one command with examples. To let an agent such as Claude Code drive it, tell it that `diffy` exists (for example in your `CLAUDE.md`) and that `diffy help --json` describes it.

## Read-only

Diffy only runs observational git commands (`status`, `diff`, `log`, `show`, `rev-list`, `rev-parse`, `worktree list`) with optional locks off. The one exception is **Remove Worktree…**, which you confirm in the app and which runs `git worktree remove` without `--force`; the `diffy` command can't run it. `diffy` changes only Diffy's own settings, never your repositories.

## Build from source

```bash
swift test
./script/build_and_run.sh                     # builds, signs and launches dist/Diffy.app
                                              # (the CLI is dist/Diffy.app/Contents/Helpers/diffy)
./script/build_and_run.sh --bundle-only       # builds the bundle without stopping or launching Diffy
./script/package_release.sh <version> <build> # release zip in dist/release/
```

To try a build without touching your real setup, point both the app and the CLI at a copy of the settings. `DIFFY_SUPPORT_DIR` moves `repositories.json` and the socket; `DIFFY_SOCKET` moves only the socket (keep its path under 104 bytes). With either set, `diffy` never starts an app on its own.

```bash
mkdir -p /tmp/diffy-test && cp ~/Library/Application\ Support/Diffy/repositories.json /tmp/diffy-test/
DIFFY_SUPPORT_DIR=/tmp/diffy-test dist/Diffy.app/Contents/MacOS/Diffy &
DIFFY_SUPPORT_DIR=/tmp/diffy-test dist/Diffy.app/Contents/Helpers/diffy status --all
```

Interface and appearance settings live in UserDefaults and are shared with your installed Diffy, so put back anything `diffy settings` changes while testing.

## License

MIT © 2026 Nick Tiliakos. See [LICENSE](LICENSE).
