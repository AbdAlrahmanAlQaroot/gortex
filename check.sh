#!/bin/bash
# Counts the links of bare Go names that lead to a method, or to a function of another package, in a new index of
# this whole repository: part 1 before the change "a bare Go name never binds to a method", part 2 with it.
set -euo pipefail
before=a702d005ba99a51fcf404e3f1d6393925a0f2b5c
after=0d3ad23da05f0013286b75e2c95e0eed5594de7a
work=${RUNNER_TEMP:-/tmp}/names
mkdir -p "$work/files" "$work/index"
cat > "$work/names.py" <<'NAMES'
"""Counts, in a new index of a Go repository, the links that a bare name cannot mean.

names.py <files> <folder> <binary> <port>

In Go a bare name is never a method, and it is a function of another package only with a dot import. A link counts
when its target has the name, the name stands bare on the line, and no selector `x.name` is on that line or the next five.
"""
import collections, os, pathlib, re, shutil, signal, sqlite3, subprocess, sys, time, urllib.request

P = pathlib.Path
C = collections.Counter
say = lambda *a, **k: print(*a, flush=True, **k)


def cpu(pid):
    """CPU seconds of a process and whether it has running children."""
    if os.path.isdir('/proc/self'):
        ticks, kids = 0, False
        for d in os.listdir('/proc'):
            if d.isdigit():
                try:
                    s = open(f'/proc/{d}/stat').read().rsplit(')', 1)[1].split()
                except OSError:
                    continue
                if int(d) == pid:
                    ticks = int(s[11]) + int(s[12])
                elif int(s[1]) == pid and s[0] != 'Z':
                    kids = True
        return ticks / os.sysconf('SC_CLK_TCK'), kids
    t = subprocess.run(['ps', '-o', 'time=', '-p', str(pid)], capture_output=True, text=True).stdout.strip().split(':')
    kids = subprocess.run(['pgrep', '-P', str(pid)], capture_output=True).returncode == 0
    return (sum(float(x) * 60 ** n for n, x in enumerate(reversed(t))) if t != [''] else 0), kids


class Daemon:
    def __init__(self, root, binary, port, trees):
        self.root, self.binary, self.port, self.store, self.repo = root, binary, port, root / 'store.sqlite', root / 'repo'
        for d in ('home', 'tmp', 'repo'):
            (root / d).mkdir(parents=True)
        home, drop = str(root / 'home'), ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        self.env.update({k: home for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'),
                        GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'), GORTEX_POTION_DOWNLOAD='0')
        self.git('init', '-q', '-b', 'start', '.')
        for branch, tree in reversed(trees):  # the first one stays checked out
            for x in self.repo.iterdir():
                if x.name != '.git':
                    shutil.rmtree(x) if x.is_dir() else x.unlink()
            shutil.copytree(tree, self.repo, dirs_exist_ok=True)
            self.git('checkout', '-q', '-B', branch)
            self.git('add', '-A', '-f', '.')
            self.git('commit', '-qm', branch)
        self.log = open(root / 'stdout.txt', 'w')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{port}'],
                                  cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: urllib.request.urlopen(f'http://127.0.0.1:{port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.wait(lambda: subprocess.run([binary, 'track', '--loading-wait', '30m', str(self.repo)], cwd=self.repo, env=self.env,
                                         stdout=subprocess.DEVNULL, stderr=self.log).returncode == 0, 'the repository could not be tracked')
        self.settle(15)

    def fail(self, why):
        self.log.flush()
        say(why, '\n'.join((self.root / 'stdout.txt').read_text(errors='replace').split('\n')[-25:]))
        self.p.poll() is None and self.p.kill()
        sys.exit(1)

    def wait(self, ready, failed, limit=600):
        start = time.time()
        while time.time() - start < limit and self.p.poll() is None:
            try:
                if ready():
                    return
            except OSError:
                pass
            time.sleep(1)
        self.fail(failed)

    def git(self, *a):
        own = ['-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'core.autocrlf=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false']
        subprocess.run(['git', *own, *a], cwd=self.repo, env=self.env, check=True, stdout=subprocess.DEVNULL)

    def settle(self, seconds, limit=5400):
        """Waits until the daemon has no child process and uses less than a fifth of one CPU for that long."""
        time.sleep(4)
        start = began = time.time()
        used, _ = cpu(self.p.pid)
        while time.time() - began < seconds:
            time.sleep(1)
            now, kids = cpu(self.p.pid)
            if now - used > .2 or kids:
                began = time.time()
            used = now
            if self.p.poll() is not None or time.time() - start > limit:
                self.fail('the daemon stopped or never went idle')

    def stop(self):
        if self.p.poll() is None:
            subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.repo, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.p.wait(300)
            except subprocess.TimeoutExpired:
                self.p.kill()
        self.log.close()


BUILTINS = set('append cap clear close complex copy delete imag len make max min new panic print println real recover'.split())
NOT_NAMED = ('member_of', 'param_of', 'defines', 'contains', 'overrides', 'implements', 'tests', 'similar_to')
folder_of = lambda f: f.rsplit('/', 1)[0]


def count(store, files):
    d = sqlite3.connect(f'{store.resolve().as_uri()}?mode=ro', uri=True)
    nodes = {i: (k, n, f) for i, k, n, f in d.execute("SELECT id, kind, name, file_path FROM nodes WHERE view_gen = 0 AND kind IN ('method', 'function')")}
    text, total, wrong, shown = {}, C(), C(), collections.defaultdict(list)

    def lines(f):
        if f not in text:
            p = files / f.split('/', 1)[1]
            text[f] = p.read_text(errors='replace').split('\n') if p.exists() else []
        return text[f]

    for a, b, k, f, l, by in d.execute("SELECT from_id, to_id, kind, file_path, line, coalesce(nullif(semantic_source, ''), nullif(origin, ''), 'no origin') FROM edges WHERE view_gen = 0 AND file_path LIKE '%.go'"):
        total[k] += 1
        if k in NOT_NAMED:
            continue
        ends = {a if k == 'returns_to' else b.split('#param:')[0]}
        if k == 'value_flow' and '#' not in a:
            ends.add(a)  # the value is the result of this function
        for end in ends:
            kind, name, home = nodes.get(end, ('', '', ''))
            if not kind or kind == 'function' and folder_of(home) == folder_of(f):
                continue
            if '#param:' in b and end == a.split('#')[0]:
                continue  # a method's own parameter
            rows = lines(f)[l - 1:l + 5]
            if not rows or not re.search(r'(?<![\w.])' + re.escape(name) + r'\b', rows[0]) or any(re.search(r'\.\s*' + re.escape(name) + r'\b', x) for x in rows):
                continue
            if re.search(r'\bfunc\b[^{]*\b' + re.escape(name) + r'\s*\(', rows[0]):
                continue  # the declaration itself
            what = 'a method'
            if kind == 'function':
                what = 'a function of another package' + (', the file has a dot import' if any(re.match(r'\s*(import\s+)?\.\s+"', x) for x in lines(f)[:120]) else '')
            key = what, k, 'builtin name' if name in BUILTINS else 'other name', 'Go type check' if by.startswith('go-types') else by
            wrong[key] += 1
            shown[key].append(f'{f.split("/", 1)[1]}:{l} {a.split("/")[-1][:60]} -> {b.split("/")[-1][:70]} | {rows[0].strip()[:110]}')
    say(sum(total.values()), 'links in Go files:', dict(total.most_common(25)))
    for what in sorted({key[0] for key in wrong}):
        by = C()
        for key, n in wrong.items():
            if key[0] == what:
                by[key[1]] += n
        say(f'\nbare name, but the link leads to {what}: {sum(by.values())}', {k: f'{n} of {total[k]}' for k, n in by.most_common()})
        for key, n in sorted(wrong.items(), key=lambda x: (x[0][1], -x[1])):
            if key[0] == what:
                step = max(1, n // (3 if what == 'a method' else 25))
                say(f'   {n:6}', *key[1:], sep=' | ')
                say(*[f'             {x}' for x in sorted(shown[key])[::step]], sep='\n')
    kinds = d.execute("SELECT count(*) FROM edges WHERE view_gen = 0 AND kind = 'arg_of' AND file_path LIKE '%.go' AND to_id LIKE '%builtin::go::%'").fetchone()[0]
    say(f'\narg_of links that end at a builtin: {kinds}')


files, folder = P(sys.argv[1]).resolve(), P(sys.argv[2]).resolve()
d = Daemon(folder / 'run', str(P(sys.argv[3]).resolve()), int(sys.argv[4]), [('start', files)])
say(f'{(folder / "run/store.sqlite").stat().st_size >> 20} MB')
d.stop()
count(d.store, files)
NAMES
version=$([ "${PART:?}" = 1 ] && echo $before || echo $after)
git worktree add -q --detach "$work/source" $version
(cd "$work/source" && go mod download && time go build -o "$work/gortex" ./cmd/gortex)
"$work/gortex" version | head -1
git archive $before | tar -x -C "$work/files"
(cd "$work/files" && go mod download)
free -g | head -2
time python3 "$work/names.py" "$work/files" "$work/index" "$work/gortex" 7701
