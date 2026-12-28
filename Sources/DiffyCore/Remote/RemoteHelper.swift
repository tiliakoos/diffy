/// The program Diffy runs on a connected machine, over SSH and in memory: nothing is installed
/// or written there. It runs the git commands Diffy sends (all from `GitCommandFactory`),
/// counts lines of untracked files the way `GitClient` does, and reports which checkouts
/// changed (Linux inotify). It ends when the connection does.
///
/// Both directions are one JSON object per line. Python 3.6 or later, standard library only.
enum RemoteHelper {
    static let source = #"""
    import ctypes, json, os, select, stat, struct, subprocess, sys, threading, time

    ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", LC_ALL="C")
    output = threading.Lock()

    def send(message):
        data = (json.dumps(message) + "\n").encode()
        with output:
            try:
                while data:
                    data = data[os.write(1, data):]
            except OSError:
                os._exit(0)

    def git(args, given=b""):
        try:
            done = subprocess.run(["git"] + args, input=given, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=ENV, timeout=30)
            return done.returncode, done.stdout, done.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            return 124, b"", "git command timed out after 30s"
        except OSError as error:
            return 127, b"", str(error)

    def count(path, limit):
        """[lines, is binary, is too large], as GitClient.statForUntrackedFile."""
        try:
            info = os.lstat(path)
        except OSError:
            return [0, True, False]
        if stat.S_ISLNK(info.st_mode):
            return [1, False, False]
        if not stat.S_ISREG(info.st_mode):
            return [0, True, False]
        if info.st_size > limit:
            return [0, False, True]
        try:
            with open(path, "rb") as file:
                data = file.read()
        except OSError:
            return [0, False, False]
        if b"\0" in data:
            return [0, True, False]
        return [data.count(b"\n") + (1 if data and not data.endswith(b"\n") else 0), False, False]

    def repositories():
        """Main working trees up to four folders below the home folder, hidden folders skipped."""
        home, found, deadline = os.path.expanduser("~"), [], time.time() + 15
        for folder, names, _ in os.walk(home):
            if ".git" in names:
                found.append(folder)
            deep = folder[len(home):].count(os.sep) >= 4
            if ".git" in names or deep or time.time() > deadline:
                names[:] = []
            else:
                names[:] = sorted(n for n in names if not n.startswith(".") and n != "node_modules")
        return found

    def answer(request):
        reply = {"id": request["id"]}
        if "git" in request:
            code, out, err = git(request["git"])
            reply.update(code=code, out=out.decode("utf-8", "replace"), err=err)
        elif "count" in request:
            reply["counts"] = [count(path, request["limit"]) for path in request["count"]]
        elif "resolve" in request:
            path = os.path.expanduser(request["resolve"])
            code, out, err = git(["-C", path, "rev-parse", "--show-toplevel"])
            reply.update(code=code, out=out.decode("utf-8", "replace").rstrip("\n"), err=err)
        elif "scan" in request:
            reply["paths"] = repositories()
        send(reply)

    class Watcher:
        """Watches every folder git doesn't ignore, plus each checkout's git folder."""
        MASK = 0x2 | 0x4 | 0x40 | 0x80 | 0x100 | 0x200  # modify, attrib, moved from/to, create, delete
        FOLDER, IGNORED, OVERFLOW = 0x40000000, 0x8000, 0x4000

        def __init__(self):
            self.libc = ctypes.CDLL(None, use_errno=True)
            self.fd = self.libc.inotify_init1(os.O_NONBLOCK)
            self.folders, self.owners = {}, {}  # watch -> folder, watch -> checkouts
            self.git_folders, self.roots = {}, set()
            self.due, self.sent, self.grown = {}, {}, {}

        def add(self, folder, root):
            watch = self.libc.inotify_add_watch(self.fd, os.fsencode(folder), self.MASK)
            if watch >= 0:
                self.folders[watch] = folder
                self.owners.setdefault(watch, set()).add(root)
            elif ctypes.get_errno() == 28:  # ENOSPC: the user's inotify watches are used up
                raise OSError("inotify watch limit reached")

        def grow(self, folders, root):
            while folders:
                _, out, _ = git(["-C", root, "check-ignore", "-z", "--stdin"], b"\0".join(map(os.fsencode, folders)))
                ignored, below = set(out.split(b"\0")), []
                for folder in folders:
                    if os.fsencode(folder) in ignored:
                        continue
                    self.add(folder, root)
                    # A nested checkout is a repository of its own.
                    if folder != root and os.path.lexists(os.path.join(folder, ".git")):
                        continue
                    try:
                        with os.scandir(folder) as entries:
                            below += [e.path for e in entries if e.name != ".git" and e.is_dir(follow_symlinks=False)]
                    except OSError:
                        pass
                folders = below

        def add_git_folder(self, root):
            code, out, _ = git(["-C", root, "rev-parse", "--absolute-git-dir"])
            if code == 0:
                folder = os.fsdecode(out.rstrip(b"\n"))
                self.git_folders[root] = folder
                self.add(folder, root)
                # The main checkout also hears about branch switches in its linked worktrees.
                linked = os.path.join(folder, "worktrees")
                if os.path.isdir(linked):
                    for path in [linked] + [e.path for e in os.scandir(linked)]:
                        self.add(path, root)

        def set_roots(self, roots):
            for watch in [w for w, owners in self.owners.items() if not (owners & roots)]:
                self.libc.inotify_rm_watch(self.fd, watch)
                self.forget(watch)
            for owners in self.owners.values():
                owners &= roots
            new, self.roots = roots - self.roots, roots
            for root in sorted(new):
                self.add_git_folder(root)
                self.grow([root], root)
                # Anything that changed while the watches went in would otherwise be missed.
                self.due[root] = 0

        def forget(self, watch):
            self.folders.pop(watch, None)
            self.owners.pop(watch, None)

        def read(self):
            try:
                data = os.read(self.fd, 1 << 16)
            except OSError:
                return
            position = 0
            while position < len(data):
                watch, mask, _, length = struct.unpack_from("iIII", data, position)
                name = os.fsdecode(data[position + 16:position + 16 + length].rstrip(b"\0"))
                position += 16 + length
                roots = self.roots if mask & self.OVERFLOW else self.owners.get(watch, ())
                for root in list(roots):
                    # Group a burst of edits, and report one checkout at most once a second.
                    self.due.setdefault(root, max(time.time() + 0.3, self.sent.get(root, 0) + 1))
                    if mask & self.FOLDER and mask & (0x80 | 0x100) and watch in self.folders:
                        self.grown.setdefault(root, []).append(os.path.join(self.folders[watch], name))
                if mask & self.IGNORED:
                    self.forget(watch)

        def flush(self):
            now = time.time()
            ready = [root for root, due in self.due.items() if due <= now]
            for root in ready:
                del self.due[root]
                self.sent[root] = now
                git_folder = self.git_folders.get(root, root + "/.git")
                for folder in self.grown.pop(root, []):
                    if folder == git_folder:
                        continue
                    if folder.startswith(git_folder + os.sep):
                        if folder.startswith(os.path.join(git_folder, "worktrees")):
                            self.add_git_folder(root)
                    else:
                        self.grow([folder], root)
            if ready:
                send({"changed": ready})

    def main():
        try:
            watcher = Watcher()
        except (AttributeError, OSError):
            watcher = None  # not Linux: Diffy polls instead
        code, version, _ = git(["--version"])
        send({"hello": {"home": os.path.expanduser("~"), "git": code == 0, "live": watcher is not None}})
        pending, heard = b"", time.time()
        while True:
            wait = 60
            if watcher and watcher.due:
                wait = max(0, min(watcher.due.values()) - time.time())
            readable, _, _ = select.select([0] + ([watcher.fd] if watcher else []), [], [], min(wait, 60))
            if 0 in readable:
                data = os.read(0, 1 << 16)
                if not data:
                    return
                heard, pending = time.time(), pending + data
                lines = pending.split(b"\n")
                pending = lines.pop()
                for line in lines:
                    request = json.loads(line.decode())
                    if "id" in request:
                        threading.Thread(target=answer, args=(request,), daemon=True).start()
                    elif watcher and "watch" in request:
                        try:
                            watcher.set_roots(set(request["watch"]))
                        except OSError:
                            watcher = None
                            send({"live": False})
            # A Mac that went to sleep may never close the connection; it speaks every minute.
            if time.time() - heard > 200:
                return
            if watcher and watcher.fd in readable:
                watcher.read()
            if watcher:
                try:
                    watcher.flush()
                except OSError:
                    watcher = None
                    send({"live": False})

    main()
    os._exit(0)
    """#
}
