<p align="center">
  <img src="Resources/DiffyIcon-512.png" width="128" alt="Diffy icon">
</p>

# Diffy

A small native macOS menu bar app that shows live git diff stats for your repositories, on this Mac and on machines you reach over SSH. Read-only: no accounts, no cloud, no GitHub/GitLab.

![Diffy's menu-bar badges](assets/readme/menu-bar-status.png)

<p>
  <img src="assets/readme/menu-bar-breakdown.png" width="49%" alt="Diffy's popover: changed files per repository and worktree">
  <img src="assets/readme/menu-bar-history.png" width="49%" alt="Diffy's History: a repository's recent commits, unpushed ones marked">
</p>

- **Groups**: each group of repositories is one coloured badge with its total `+added / −removed` lines, or `±` when clean.
- **Changes**: click a badge for the changed files of each project; click a file to open it in your editor. Worktrees are found automatically.
- **One entry per project**: clones, worktrees and copies on other machines with the same `origin` show together, and only the checkouts with changes are listed.
- **History**: recent commits and their files, with unpushed ones marked. Diffy never fetches.
- **Other machines**: repositories on a server or another Linux box join the same groups, tagged with the machine's name.
- **`diffy` command**: everything the window does, for terminals and coding agents.

## Install

```bash
brew install --cask tiliakoos/diffy/diffy
xattr -dr com.apple.quarantine /Applications/Diffy.app
```

Requires macOS 26. Diffy isn't notarized, so run the `xattr` line after every install or upgrade, then quit and reopen Diffy.

## Command line and agents

```bash
diffy status                                  # this repository's group
diffy repo add ~/code/api --group Work        # track a repository
diffy group set Work --color purple --label 🔥
diffy export > setup.json                     # the whole setup as a file
diffy apply setup.json --dry-run              # and back
diffy help --json                             # every command, for agents
```

Changes show up in the menu bar at once, and every command takes `--json`. To have an agent set Diffy up, tell it to run `diffy help --json`.

## Other machines

```bash
diffy machine add me@build-box                    # connects and lists the repositories it finds
diffy repo add build-box:~/code/api --group Work
```

Or use **Add Machine** in the Diffy window. Add as many as you like. The address is whatever you'd type after `ssh`; signing in must work without a password prompt, and the machine needs `git` and Python 3.

Diffy keeps one SSH connection open per machine and runs a small Python script through it, in memory: nothing is installed or written there. The script runs the same read-only git commands and reports changes, which show up usually within a second or two on Linux (every 10 seconds elsewhere). Only file names, line counts, branches, commit subjects and the address of `origin` come back, never file contents. While a machine is offline its last counts stay, dimmed, and Diffy reconnects by itself.

Files on another machine open in VS Code or Cursor over SSH, or with a custom command that uses `{host}` and `{path}`.

## Read-only

Diffy only runs git commands that read (`status`, `diff`, `log` and the like). The one exception is **Remove Worktree…**, on this Mac only: it asks first, and runs `git worktree remove` without `--force`.

## Build from source

```bash
swift test
./script/build_and_run.sh    # builds, signs and opens dist/Diffy.app
```

To try a build without touching your setup, set `DIFFY_SUPPORT_DIR` to a folder with a copy of `~/Library/Application Support/Diffy/repositories.json`, for both the app and `Contents/Helpers/diffy`. Releases: [docs/release.md](docs/release.md).

## License

MIT © 2026 Nick Tiliakos. See [LICENSE](LICENSE).
