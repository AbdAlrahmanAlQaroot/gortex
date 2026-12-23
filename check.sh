#!/bin/bash
# Checks a change of the resolver: a bare name in a Go file never means a method.
#   part 1     build, vet and lint, the resolver's tests, and whether they notice each part of the change going missing
#   part 2, 3  the two halves of the indexer's tests, and the same question for the new ones
#   part 4     a new index of two packages before and after the change, compared with the Go type checker's answers
#   part 5, 6  links in the store after several changed files, before and after the change, against a new index
set -uo pipefail
before=a702d005ba99a51fcf404e3f1d6393925a0f2b5c
work=${RUNNER_TEMP:-/tmp}/bare
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=()

step() { # <name> <command...>: runs it, shows the end of its output, or the failures
  local name=$1 from=$SECONDS
  shift
  echo "===== $name"
  if "$@" > "$work/step.log" 2>&1; then
    tail -n 25 "$work/step.log"
    echo "RESULT ok: $name ($((SECONDS - from)) s)"
  else
    failed+=("$name")
    grep -nE -- '--- FAIL|^FAIL|^panic|DATA RACE|\.go:[0-9]+:[0-9]+: ' "$work/step.log" | head -80
    tail -n 250 "$work/step.log"
    echo "RESULT FAILED: $name ($((SECONDS - from)) s)"
  fi
}

without() { # <file> <text> <replacement> <package> <tests>: the tests must fail when this part of the change is gone
  local from=$SECONDS
  cp "$1" "$work/kept"
  python3 - "$1" "$2" "$3" <<'PY' || { failed+=("change $1"); return; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, old, text.count(old))
open(path, 'w').write(text.replace(old, new))
PY
  if go test -count=1 -run "$5" "$4" > "$work/without.log" 2>&1; then
    failed+=("without: $2")
    echo "RESULT NOT NOTICED: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
  elif grep -q -- '--- FAIL' "$work/without.log"; then
    echo "RESULT noticed: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
    grep -- '--- FAIL' "$work/without.log" | head -12
    grep -A12 'Error Trace' "$work/without.log" | head -14
  else
    failed+=("without: $2")
    echo "RESULT did not run: $1: \"$2\" -> \"$3\""
    tail -n 30 "$work/without.log"
  fi
  cp "$work/kept" "$1"
}

binaries() { # builds both versions where the sources are, so that the build cache fits
  local after
  after=$(git rev-parse HEAD)
  for v in after before; do
    git checkout -q --detach "$([ $v = before ] && echo $before || echo "$after")" || return 1
    go build -o "$work/gortex-$v" ./cmd/gortex || return 1
    "$work/gortex-$v" version | head -1
  done
  git checkout -q --detach "$after"
}

cat > "$work/links.py" <<'LINKS'
"""Compares the links in a store after several changed files with a new index of the same files.

links.py prepare <folder>                         extracts the files of both commits of each pair
links.py run <folder> <name> <binary> <port>      indexes them and changes them in three ways, keeps all links
links.py report <folder> <name> <name>            compares two versions, each with its own new index

The three ways: "checkout" switches the branch with git, "first" writes the named files alone and then
switches, "single" writes one file at a time in a fixed order. Each goes to the second commit and back.
"""
import base64, collections, gzip, io, json, os, pathlib, pickle, re, shutil, signal, sqlite3, subprocess, sys, tarfile, time, urllib.request

P = pathlib.Path
C = collections.Counter
PATHS = ['internal/resolver', 'internal/reach', 'go.mod', 'go.sum']
# Files with methods that other files launch with "go", and the name of a method declared elsewhere.
# The second state of this pair adds a type with a method of that name to each file.
LAUNCHED = {
    'watcher.go': 'run', 'checkout_coordinator.go': 'loop', 'contract_stuck_repair.go': 'healRacyIndex', 'git_watcher.go': 'cycle',
    'checkout_watch.go': 'notifyLoop', 'poller.go': 'WarmCheckoutCompiler', 'edit_delta_stack_prewarm.go': 'Release',
    'shadow_admission.go': 'PrewarmEditDeltaStack', 'parse_admission.go': 'contend', 'builder_generation.go': 'invoke',
    'multi_watcher.go': 'compact', 'checkout_racy_index.go': 'watch', 'repository_cleanup.go': 'drain', 'lane_contention_seam.go': 'runRepositoryCleanup',
}
LAUNCHERS = ['base_advancement_fanout_shared', 'checkout_coordinator_failure_backoff', 'checkout_lane_holder_identity', 'checkout_lifecycle_head_signal',
             'checkout_poll_schedule_shared', 'checkout_refresh', 'edit_delta_prewarm_stand_down', 'edit_delta_stack_prewarm', 'multi_watcher_topology_family', 'shadow_admission']
PAIRS = {
    'launch': ('a702d005ba99a51fcf404e3f1d6393925a0f2b5c', None, ['internal/indexer/watcher.go', 'internal/indexer/checkout_coordinator.go']),
    'six': ('d1f3b6675702248d8fb77a1659fbd429d31a76fb', '6a9e2e8b3cb7dba5cad8921f3b7c0e46ae6aec41', ['internal/resolver/resolver.go']),
    'many': ('10f4c8f4f64fcdf6b72290d8281cb5a351c772de', 'fd0c86c4efa294eba85dc69a34d0266152eb02c7', ['internal/reach/topology_repo_test.go', 'internal/resolver/version.go']),
}
PAIRS = {k: PAIRS[k] for k in os.environ.get('PAIRS', 'six many').split()}
WAYS = ['checkout', 'first', 'single']
say = lambda *a: print(*a, flush=True)


def prepare(folder):
    for pair, (one, two, _) in PAIRS.items():
        paths = PATHS if two else ['internal/indexer', 'go.mod', 'go.sum']
        for name, rev in (('one', one), ('two', two or one)):
            data = subprocess.run(['git', 'archive', rev, *paths], capture_output=True, check=True).stdout
            tarfile.open(fileobj=io.BytesIO(data)).extractall(folder / pair / name, filter='data')
            if not two:
                for p in (folder / pair / name / 'internal/indexer').rglob('*_test.go'):
                    if p.name[:-8] not in LAUNCHERS:
                        p.unlink()
        if not two:
            for i, (name, method) in enumerate(LAUNCHED.items(), 1):
                p = folder / pair / 'two/internal/indexer' / name
                p.write_text(p.read_text() + f'\ntype added{i} struct{{}}\n\nfunc (added{i}) {method}() {{}}\n')


def changed(folder, pair):
    """Changed files in a fixed order: the named ones, then by name, go.mod and go.sum last."""
    one, two, first = folder / pair / 'one', folder / pair / 'two', PAIRS[pair][2]
    files = {str(p.relative_to(t)) for t in (one, two) for p in t.rglob('*') if p.is_file()}
    read = lambda p: p.read_bytes() if p.exists() else None
    diff = {f for f in files if read(one / f) != read(two / f)}
    return first + sorted(f for f in diff if f not in first and not f.startswith('go.')) + sorted(f for f in diff if f.startswith('go.'))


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

    def settle(self, seconds, limit=1800):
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

    def put(self, tree, name):
        """Writes one file of a tree in one step, or removes it."""
        source, target = tree / name, self.repo / name
        if source.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, self.root / 'tmp' / 'next')
            os.replace(self.root / 'tmp' / 'next', target)
        elif target.exists():
            target.unlink()

    def links(self):
        """{(source, target, kind, file, line): the step that made it}"""
        d = sqlite3.connect(f'{self.store.resolve().as_uri()}?mode=ro', uri=True)
        pool = {}
        one = lambda x: pool.setdefault(x, x)
        rows = d.execute("SELECT from_id, to_id, kind, file_path, line, coalesce(nullif(semantic_source, ''), nullif(origin, ''), '') FROM edges WHERE view_gen = 0")
        found = {(one(a), one(b), one(k), one(f), l): one(m) for a, b, k, f, l, m in rows}
        d.close()
        return found

    def stop(self):
        if self.p.poll() is None:
            subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.repo, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.p.wait(300)
            except subprocess.TimeoutExpired:
                self.p.kill()
        self.log.close()

    def taken(self, since):
        """The files the daemon took one by one, and the groups it took together, in this order."""
        out = []
        for line in open(self.root / 'stdout.txt', errors='replace'):
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if j.get('ts', 0) < since:
                continue
            if j.get('msg') == 'graph patch complete':
                out.append(str(j.get('file', '')).split('/repo/')[-1].rsplit('/', 1)[-1])
            elif j.get('msg') == 'git-watcher: reconciled ref change':
                out.append(f"[branch switch, {j.get('paths')} files]")
        return out


def run(folder, name, binary, port):
    out = folder / 'links' / name
    out.mkdir(parents=True)

    def keep(label, d, since=None):
        with open(out / f'{label}.pickle', 'wb') as f:
            pickle.dump((d.links(), d.taken(since) if since else []), f, protocol=4)
        say(time.strftime('%H:%M:%S'), name, label)

    for pair in PAIRS:
        tree = {n: folder / pair / n for n in ('one', 'two')}
        files, first = changed(folder, pair), PAIRS[pair][2]
        for n, other in (('one', 'two'), ('two', 'one')):
            d = Daemon(folder / name / f'{pair}-new-{n}', binary, port, [(n, tree[n]), (other, tree[other])])
            keep(f'{pair}-new-{n}', d)
            d.stop()
            shutil.rmtree(d.root)
        for way in WAYS:
            d = Daemon(folder / name / f'{pair}-{way}', binary, port, [('one', tree['one']), ('two', tree['two'])])
            keep(f'{pair}-{way}-before', d)
            for n in ('two', 'one'):
                since = time.time()
                for f in first if way == 'first' else files if way == 'single' else []:
                    d.put(tree[n], f)
                    d.settle(6)
                if way != 'single':
                    d.git('checkout', '-q', '-f', n)
                d.settle(15)
                keep(f'{pair}-{way}-{n}', d, since)
            d.stop()
            shutil.rmtree(d.root)


open_name = lambda x: 'unresolved::' in x
own = lambda x: x.startswith('repo/') and '::' in x and not open_name(x)
plain = lambda x: x[6:] if x.startswith('repo::') else x
short = lambda x: x.split('::', 1)[-1] if x.startswith('repo/') else x


def arguments(links, new, files):
    """Argument links whose argument is declared in another file: how many are as in the new index."""
    t, x = C(), C()
    now, then = collections.defaultdict(set), collections.defaultdict(set)
    for into, rows in ((now, links), (then, new)):
        for a, b, k, f, l in rows:
            if k == 'arg_of' and f in files and own(a) and a.split('::', 1)[0] != f:
                into[a, f, l].add(b)
    for key, wanted in then.items():
        for b in wanted:
            if open_name(b) or 'builtin::' in b or 'stdlib::' in b:
                continue
            h = now.get(key, set())
            t['right' if b in h else 'function instead of its parameter' if b.split('#param:')[0] in h else 'unresolved' if any(map(open_name, h - wanted)) else 'missing'] += 1
            if b in h and any(map(open_name, h - wanted)):
                x['right, with an unresolved copy next to it'] += 1
    x['extra'] = sum(len(h - then.get(key, set())) for key, h in now.items())
    return t, x


def report(folder, a, b):
    load = lambda name, label: pickle.load(open(folder / 'links' / name / f'{label}.pickle', 'rb'))
    compiler = lambda rows, by: sum(by[r].startswith('go-types') for r in rows)
    dump = {}
    for pair in PAIRS:
        files = {'repo/' + f for f in changed(folder, pair)}
        new = {(v, n): load(v, f'{pair}-new-{n}')[0] for v in (a, b) for n in ('one', 'two')}
        for v in (a, b):
            for n in ('one', 'two'):
                say(f'{pair}: new index of {n} with {v}: {len(new[v, n])} links')
        for way in WAYS:
            for v in (a, b):
                before = load(v, f'{pair}-{way}-before')[0]
                say(f'{pair} {way} {v} before the change: {len(new[v, "one"].keys() - before.keys())} missing, {len(before.keys() - new[v, "one"].keys())} extra')
            for n in ('two', 'one'):
                say(f'\n===== {pair}, {way}, to {n}')
                now = {}
                for v in (a, b):
                    now[v], taken = load(v, f'{pair}-{way}-{n}')
                    fresh = new[v, n]
                    miss, extra = fresh.keys() - now[v].keys(), now[v].keys() - fresh.keys()
                    t, x = arguments(now[v], fresh, files)
                    say(f'{v}: files taken: {taken}')
                    say(f'{v}: argument links from other files: {t["right"]} of {sum(t.values())} right; {dict(sorted(t.items()))}; {dict(sorted(x.items()))}')
                    say(f'{v}: all links: {len(miss)} missing ({compiler(miss, fresh)} made by the Go type check), {len(extra)} extra; in the changed files {sum(r[3] in files for r in miss)} and {sum(r[3] in files for r in extra)}')
                    fields = sorted(r for r in miss if r[2] == 'accesses_field')
                    say(f'{v}: missing accesses_field links: {len(fields)}', *[f'\n      {r[3].rsplit("/", 1)[-1]}:{r[4]} {short(r[0])} -> {short(r[1])}' for r in fields[:25]])
                    kinds = lambda rows, by: dict(C(r[2] for r in rows if not by[r].startswith('go-types')).most_common())
                    say(f'{v}: by kind, without the Go type check: missing {kinds(miss, fresh)}; extra {kinds(extra, now[v])}')
                    for kind in ('spawns', 'writes'):
                        rows = sorted((r[3], r[4], r[0], r[1], side) for side, s in (('missing', miss), ('extra', extra)) for r in s if r[2] == kind)
                        say(f'{v}: {kind}: {sum(r[2] == kind for r in fresh)} in the new index, {sum(r[4] == "missing" for r in rows)} missing, {sum(r[4] == "extra" for r in rows)} extra',
                            *[f'\n      {side}: {f.rsplit("/", 1)[-1]}:{l} {short(x)} -> {short(y)}' for f, l, x, y, side in rows[:40]])
                    at = collections.defaultdict(set)
                    for r in fresh:
                        if r[2] in ('calls', 'arg_of', 'returns_to'):
                            at[r[0], r[2], r[3], r[4]].add(r[1])
                    guess = [r for r in extra if own(r[1]) and any(map(open_name, at.get((r[0], r[2], r[3], r[4]), ())))]
                    say(f'{v}: links to an own symbol where a new index leaves the name open: {dict(C(r[2] for r in guess))}')
                    dump[f'{pair} {way} {n} {v}'] = [[*r, side] for side, rows, by in (('missing', miss, fresh), ('extra', extra, now[v])) for r in sorted(rows) if r[3] in files and not by[r].startswith('go-types')]
                for v, w in ((a, b), (b, a)):
                    lost = [r for r in now[v].keys() & new[v, n].keys() & new[w, n].keys() if r not in now[w]]
                    at, line = collections.defaultdict(list), collections.defaultdict(list)
                    for r in now[w].keys() - new[w, n].keys():
                        at[r[0], r[2], r[3], r[4]].append(r[1])
                        line[r[2], r[3], r[4], r[1]].append(r[0])
                    kinds, shown = C(), []
                    for r in sorted(lost, key=lambda r: (r[3] not in files, r[2], r[3], r[4])):
                        there = at.get((r[0], r[2], r[3], r[4]), [])
                        others = line.get((r[2], r[3], r[4], r[1]), [])
                        what = ('same target, other id' if any(plain(x) == plain(r[1]) for x in there) else 'external target instead' if any(x.startswith(('ext::', 'stdlib::', 'dep::', 'builtin::', 'repo::')) for x in there)
                                else 'own symbol instead' if any(map(own, there)) else 'left open instead' if there else 'other source' if others else 'missing')
                        kinds['changed files' if r[3] in files else 'other files', r[2], what] += 1
                        shown.append(f'      {what}: {r[2]} {r[3].rsplit("/", 1)[-1]}:{r[4]} {short(r[0])} -> {short(r[1])}' + (f' | now {short((there or others)[0])}' if there or others else ''))
                    say(f'right with {v}, not with {w}: {len(lost)}', *[f'\n   {c} {k}' for k, c in kinds.most_common()])
                    if v == a:
                        say('\n'.join(x for x in shown if 'same target' not in x and 'external target' not in x)[:9000])
    say('\n===== rows, for a closer look (base64 of gzip of JSON)')
    data = base64.b64encode(gzip.compress(json.dumps(dump, separators=(',', ':')).encode(), 9)).decode()
    for i in range(0, len(data), 3000):
        say('ROWS ' + data[i:i + 3000])


if __name__ == '__main__':
    folder = P(sys.argv[2]).resolve()
    if sys.argv[1] == 'prepare':
        prepare(folder)
    elif sys.argv[1] == 'run':
        run(folder, sys.argv[3], str(P(sys.argv[4]).resolve()), int(sys.argv[5]))
    else:
        report(folder, sys.argv[3], sys.argv[4])
LINKS
cat > "$work/bare.py" <<'BARE'
"""Compares a new index of the same files made by two versions, link by link, with the Go type checker's answers.

bare.py index <files> <folder> <name> <binary> <port>              indexes the files, keeps the links and symbols
bare.py report <files> <folder> <before> <after> <answers.tsv>     what became of each link that changed
"""
import bisect, collections, pathlib, pickle, re, shutil, sqlite3, sys
from links import Daemon, say

P, C = pathlib.Path, collections.Counter


def index(files, folder, name, binary, port):
    d = Daemon(folder / f'run-{name}', binary, port, [('start', files)])
    db = sqlite3.connect(f'{d.store.resolve().as_uri()}?mode=ro', uri=True)
    nodes = {i: (k, n) for i, k, n in db.execute('SELECT id, kind, name FROM nodes WHERE view_gen = 0')}
    db.close()
    with open(folder / f'{name}.pickle', 'wb') as f:
        pickle.dump((d.links(), nodes), f, protocol=4)
    d.stop()
    shutil.rmtree(d.root)
    say(name, 'indexed')


class Answers:
    """What the type checker says a name is: at the line of a link, else on the next lines of the same expression."""

    def __init__(self, path):
        self.at, self.files = collections.defaultdict(lambda: collections.defaultdict(set)), set()
        for row in open(path):
            f, line, name, what, member = row.rstrip('\n').split('\t')
            self.files.add('repo/' + f)
            self.at['repo/' + f, name][int(line)].add((what, member == 'true'))
        self.lines = {k: sorted(v) for k, v in self.at.items()}

    def ask(self, f, line, name):
        if f not in self.files:
            return 'file not compiled on this system', True
        rows = self.lines.get((f, name), [])
        i = bisect.bisect_left(rows, line)
        if i == len(rows) or rows[i] > line + 12:
            return 'name not used there', True
        found = self.at[f, name][rows[i]]
        kinds = {w for w, _ in found}
        later = ' (on a later line)' if rows[i] > line else ''
        if 'method' in kinds and len(kinds) > 1:
            return 'a method and ' + ' and '.join(sorted(kinds - {'method'})) + later, True
        return ' or '.join(('.' if member else '') + what for what, member in sorted(found)) + later, 'method' in kinds


def report(files, folder, before, after, answers):
    (a, nodes_a), (b, nodes_b) = (pickle.load(open(folder / f'{v}.pickle', 'rb')) for v in (before, after))
    answers = Answers(answers)
    in_go = lambda rows: C(r[2] for r in rows if r[3].endswith('.go'))
    total = {before: in_go(a), after: in_go(b)}
    say(f'{before}: {len(a)} links, {sum(total[before].values())} in Go files; {after}: {len(b)}, {sum(total[after].values())}')

    # A link is recorded at a caller and names something there. Only returns_to starts at what it names.
    named = lambda r: r[0] if r[2] == 'returns_to' else r[1].split('#param:')[0] if r[2] in ('arg_of', 'value_flow') else r[1]
    caller = lambda r: r[1] if r[2] == 'returns_to' else r[0]

    def method(r, nodes):
        """The name of the method a link leads to, itself or through one of its parameters."""
        kind, name = nodes.get(named(r), ('', ''))
        return name if kind == 'method' else ''

    say('\nlinks of Go files that end at a method, by what the type checker says the name is there')
    count = collections.defaultdict(dict)
    wrong = {before: set(), after: set()}
    for v, rows, nodes in ((before, a, nodes_a), (after, b, nodes_b)):
        c = C()
        for r in rows:
            name = r[3].endswith('.go') and r[2] in ('calls', 'arg_of', 'references', 'reads', 'writes', 'captures', 'value_flow', 'spawns', 'returns_to') and method(r, nodes)
            if name:
                what, fits = answers.ask(r[3], r[4], name)
                c[r[2], what] += 1
                if not fits:
                    wrong[v].add(r)
        for k, n in c.items():
            count[k][v] = n
    for k in sorted(count, key=lambda k: (k[0], -count[k].get(before, 0))):
        say(f'   {k[0]:11} {k[1]:45} {count[k].get(before, 0):7} {count[k].get(after, 0):7}')
    for v in (before, after):
        bare = [r for r in wrong[v] if '.' not in answers.ask(r[3], r[4], method(r, nodes_a if v == before else nodes_b))[0]]
        say(f'{v}: {len(wrong[v])} of them are wrong, {len(bare)} of these at a bare name: {dict(C(r[2] for r in bare).most_common())}')

    gone, new = a.keys() - b.keys(), b.keys() - a.keys()
    into = [r for r in gone if method(r, nodes_a)]
    say(f'\n{len(gone)} links of {before} are gone, {len(into)} of them ended at a method; {len(new)} links are new')
    say('what the type checker says at the links that are gone:', *[f'\n   {k[0]}: {k[1]} {n}' for k, n in C((r[2], answers.ask(r[3], r[4], method(r, nodes_a))[0]) for r in into).most_common()])
    text = {}

    def line_of(path, line):
        if path not in text:
            p = files / path.split('/', 1)[1]
            text[path] = p.read_text(errors='replace').split('\n') if p.exists() else []
        return (text[path][line - 1:line] or [''])[0].strip()[:120]

    show = lambda r, m: f'      {r[3].rsplit("/", 1)[-1]}:{r[4]} {r[2]} {r[0].split("::", 1)[-1]} -> {r[1].split("::", 1)[-1]} [{m}] | {line_of(r[3], r[4])}'
    doubt = sorted(r for r in into if answers.ask(r[3], r[4], method(r, nodes_a))[1])
    say(f'to look at, because the name is a method there or was not found: {len(doubt)}', *['\n' + show(r, a[r]) for r in doubt[:80]])

    at = collections.defaultdict(list)
    for r in new:
        at[caller(r), r[3], r[4]].append(r)
    became, shown, used = C(), collections.defaultdict(list), set()
    for r in sorted(into):
        name = method(r, nodes_a)
        there = [x for x in at[caller(r), r[3], r[4]] if x[2] == r[2] or {x[2], r[2]} == {'reads', 'references'}]
        exact = [x for x in there if nodes_b.get(named(x), ('', re.split(r'::|[*]\.|#param:', named(x))[-1]))[1] == name]
        x = (exact or [None])[0]
        used.update(exact)
        what = 'no link' if x is None else 'left open' if 'unresolved::' in named(x) else nodes_b.get(named(x), ('outside', ''))[0]
        became[r[2], what, answers.ask(r[3], r[4], name)[0]] += 1
        key = r[2], what
        if len(shown[key]) < 4:
            shown[key].append('\n' + show(r, a[r]) + (f' -> {x[2]} {named(x).split("::", 1)[-1]}' if x else ''))
    say('\nwhat became of them, and what the type checker says:', *[f'\n   {k[0]}: {k[1]} ({k[2]}) {n}' for k, n in became.most_common()])
    for key in sorted(shown):
        say('  ', *key, *shown[key])
    # The same for the new links: their target and the answer must be the same kind of thing.
    same = {'builtin': 'builtin', 'local': 'variable', 'param': 'variable', 'function': 'function', 'method': 'method', 'variable': 'package variable', 'constant': 'constant', 'type': 'type', 'field': 'field'}
    c = C()
    odd = []
    for r in new:
        kind, name = nodes_b.get(named(r), ('left open' if 'unresolved::' in named(r) else 'outside', ''))
        if not name or not r[3].endswith('.go') or r[2] not in ('calls', 'arg_of', 'references', 'reads', 'captures', 'value_flow', 'returns_to'):
            c[r[2], kind, 'not compared'] += 1
            continue
        what = answers.ask(r[3], r[4], name)[0]
        fits = same.get(kind, '?') in re.split(' or | and |a method', what.replace('.', '').replace(' (on a later line)', '')) or kind == 'method' and 'method' in what
        c[r[2], kind, 'as the type checker says' if fits else f'type checker: {what}'] += 1
        if not fits:
            odd.append(r)
    say('\nnew links by target:', *[f'\n   {k[0]} -> {k[1]}: {k[2]} {n}' for k, n in c.most_common()])
    say('new links to look at:', *['\n' + show(r, b[r]) for r in sorted(odd)[:60]])

    rest = sorted(r for r in gone if not method(r, nodes_a))
    say(f'\nother links that are gone: {len(rest)}', dict(C(r[2] for r in rest).most_common()), *['\n' + show(r, a[r]) for r in rest[:60]])
    rest = sorted(r for r in new if r not in used)
    say(f'other new links: {len(rest)}', dict(C(r[2] for r in rest).most_common()), *['\n' + show(r, b[r]) for r in rest[:60]])
    step = C((r[2], a[r], b[r]) for r in a.keys() & b.keys() if a[r] != b[r])
    say('\nsame link, other step:', *[f'\n   {k}: {n}' for k, n in step.most_common(20)])
    checked = lambda rows: dict(C(r[2] for r, m in rows.items() if m.startswith('go-types')).most_common())
    say(f'made or confirmed by the Go type check: {before} {checked(a)}\n   {after} {checked(b)}')


if __name__ == '__main__':
    files, folder = P(sys.argv[2]).resolve(), P(sys.argv[3]).resolve()
    if sys.argv[1] == 'index':
        index(files, folder, sys.argv[4], str(P(sys.argv[5]).resolve()), int(sys.argv[6]))
    else:
        report(files, folder, sys.argv[4], sys.argv[5], sys.argv[6])
BARE
cat > "$work/answers.go" <<'ANSWERS'
// Command answers prints what the Go type checker makes of every name used in some packages:
// file, line, name, what it is, and whether it follows a dot.
package main

import (
	"bufio"
	"fmt"
	"go/ast"
	"go/types"
	"os"
	"path/filepath"

	"golang.org/x/tools/go/packages"
)

func what(o types.Object) string {
	switch o := o.(type) {
	case *types.Builtin:
		return "builtin"
	case *types.Func:
		if o.Signature().Recv() != nil {
			return "method"
		}
		return "function"
	case *types.Var:
		if o.IsField() {
			return "field"
		}
		if o.Pkg() != nil && o.Parent() == o.Pkg().Scope() {
			return "package variable"
		}
		return "variable"
	case *types.TypeName:
		return "type"
	case *types.Const:
		return "constant"
	}
	return "other"
}

func main() {
	root, err := os.Getwd()
	if err != nil {
		panic(err)
	}
	pkgs, err := packages.Load(&packages.Config{
		Mode: packages.NeedName | packages.NeedFiles | packages.NeedCompiledGoFiles | packages.NeedImports |
			packages.NeedTypes | packages.NeedSyntax | packages.NeedTypesInfo,
		Dir: root, Tests: true,
	}, os.Args[1:]...)
	if err != nil {
		panic(err)
	}
	seen := map[string]bool{}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	for _, p := range pkgs {
		for _, e := range p.Errors {
			fmt.Fprintln(os.Stderr, p.ID, e)
		}
		if p.TypesInfo == nil {
			continue
		}
		for _, file := range p.Syntax {
			name, err := filepath.Rel(root, p.Fset.Position(file.Package).Filename)
			if err != nil {
				continue
			}
			member := map[*ast.Ident]bool{}
			ast.Inspect(file, func(n ast.Node) bool {
				if s, ok := n.(*ast.SelectorExpr); ok {
					member[s.Sel] = true
				}
				id, ok := n.(*ast.Ident)
				if !ok {
					return true
				}
				if o := p.TypesInfo.Uses[id]; o != nil {
					row := fmt.Sprintf("%s\t%d\t%s\t%s\t%t", name, p.Fset.Position(id.Pos()).Line, id.Name, what(o), member[id])
					if !seen[row] {
						seen[row] = true
						fmt.Fprintln(out, row)
					}
				}
				return true
			})
		}
	}
}
ANSWERS

halves() { # <number>: one half of the indexer's tests, as CI runs it
  TEST_RACE=true go run ./scripts/ci-test --partition "indexer:$1/2"
}

own_file() { # the test also saves a file that has such methods itself
  python3 - <<'PY'
path = 'internal/indexer/save_ambiguous_call_test.go'
text = open(path).read()
old = '{"use/use.go": use + "\\nfunc Added() {}\\n"},'
assert text.count(old) == 1
open(path, 'w').write(text.replace(old, '{"use/use.go": use + strings.TrimPrefix(methods("use", "own"), "package use\\n")},'))
PY
  gofmt -l internal/indexer/save_ambiguous_call_test.go
}

vet() {
  go build ./... || return 1
  for n in 1 2; do
    go vet -tags "gortex_indexer_sharded gortex_indexer_shard$n" ./internal/resolver/... ./internal/indexer/... || return 1
  done
}

lint() {
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || return 1
  "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/resolver/... ./internal/indexer/...
}

compare() { # <pairs>: both versions side by side on this machine
  export PAIRS=$1
  python3 "$work/links.py" prepare "$work/files" || return 1
  for t in "$work"/files/*/*/; do (cd "$t" && go mod download) || true; done
  python3 "$work/links.py" run "$work/files" before "$work/gortex-before" 7701 > "$work/first.log" 2>&1 &
  local a=$!
  python3 "$work/links.py" run "$work/files" after "$work/gortex-after" 7702 > "$work/second.log" 2>&1 &
  local b=$! bad=0
  wait $a || bad=1
  wait $b || bad=1
  cat "$work/first.log" "$work/second.log"
  [ $bad = 0 ] && python3 "$work/links.py" report "$work/files" before after
}

answers() { # what the Go type checker says every name in the two packages is
  git worktree add -q --detach "$work/checked" "$1" || return 1
  mkdir -p "$work/checked/answers"
  cp "$work/answers.go" "$work/checked/answers/main.go"
  (cd "$work/checked" && go run ./answers ./internal/resolver/... ./internal/reach/... > "$work/answers.tsv" 2> "$work/answers.log")
  local status=$?
  tail -n 20 "$work/answers.log"
  wc -l "$work/answers.tsv"
  return $status
}

run() {
  local resolver=internal/resolver indexer=internal/indexer
  case "${PART:?}" in
    1)
      step "build, and vet with each half's tag" vet
      step "the new and changed tests" go test "${race[@]}" -count=1 -v -run 'TestGoBareNameNeverMeansAMethod|TestCrossRepoGoBareNameTakesNoMethod|TestGoBareNameLookupSkipsIgnoredKindsWithSameEdges|TestResolveFunctionCall_UniqueBareCallTier' ./internal/resolver/
      step "all resolver tests, with the race detector" go test "${race[@]}" -count=1 -timeout 60m ./internal/resolver/...
      without $resolver/resolver.go 'if bareGoName(e, funcName) {' 'if false && bareGoName(e, funcName) {' ./internal/resolver/ 'TestGoBareNameNeverMeansAMethod|TestGoBareNameLookupSkipsIgnoredKindsWithSameEdges'
      without $resolver/cross_repo.go 'if bareGo && c.Kind == graph.KindMethod {' 'if false && bareGo && c.Kind == graph.KindMethod {' ./internal/resolver/ TestCrossRepoGoBareNameTakesNoMethod
      without $resolver/cross_repo.go '(bareGo || c.Kind != graph.KindMethod)' 'c.Kind != graph.KindMethod' ./internal/resolver/ TestCrossRepoGoBareNameTakesNoMethod
      without $resolver/dataflow_callee_bind.go 'graph.CallableBindingNodesSeq(r.graph, graph.KindFunction)' 'graph.CallableBindingNodesSeq(r.graph, graph.KindFunction, graph.KindMethod)' ./internal/resolver/ TestGoBareNameNeverMeansAMethod
      step "lint of the changed packages" lint
      ;;
    2)
      step "the new tests" go test "${race[@]}" -count=1 -v -run 'TestSavesKeepBareNamesOffMethods|TestSaveMovesTheLaunchOfAMethod|TestParkedMemberCallStaysMemberCall|TestSaveKeepsAmbiguousMethodCallsUnresolved' ./internal/indexer/
      step "the save test with such methods in the saved file" own_file
      step "the new tests again" go test "${race[@]}" -count=1 -v -run 'TestSavesKeepBareNamesOffMethods|TestSaveMovesTheLaunchOfAMethod' ./internal/indexer/
      without $indexer/incremental_batch.go 'graph.EdgeCalls, graph.EdgeSpawns, graph.EdgeWrites' 'graph.EdgeCalls, graph.EdgeWrites' ./internal/indexer/ TestSaveMovesTheLaunchOfAMethod
      without $indexer/incremental_batch.go 'graph.EdgeCalls, graph.EdgeSpawns, graph.EdgeWrites' 'graph.EdgeCalls, graph.EdgeSpawns' ./internal/indexer/ TestSaveMovesTheLaunchOfAMethod
      without $resolver/resolver.go 'if bareGoName(e, funcName) {' 'if false && bareGoName(e, funcName) {' ./internal/indexer/ TestSavesKeepBareNamesOffMethods
      without $resolver/dataflow_callee_bind.go 'n.Kind == graph.KindFunction && n.Name' '(n.Kind == graph.KindFunction || n.Kind == graph.KindMethod) && n.Name' ./internal/indexer/ TestSavesKeepBareNamesOffMethods
      step "first half of the indexer's tests, with the race detector" halves 1
      ;;
    3)
      step "second half of the indexer's tests, with the race detector" halves 2
      ;;
    4)
      local files=10f4c8f4f64fcdf6b72290d8281cb5a351c772de
      step "both versions" binaries
      step "the type checker's answers" answers $files
      mkdir -p "$work/tree" "$work/index"
      git archive $files internal/resolver internal/reach go.mod go.sum | tar -x -C "$work/tree"
      (cd "$work/tree" && go mod download)
      step "index before" python3 "$work/bare.py" index "$work/tree" "$work/index" before "$work/gortex-before" 7701
      step "index after" python3 "$work/bare.py" index "$work/tree" "$work/index" after "$work/gortex-after" 7702
      echo "===== comparison"
      python3 "$work/bare.py" report "$work/tree" "$work/index" before after "$work/answers.tsv" || failed+=("comparison")
      ;;
    5 | 6)
      step "both versions" binaries
      echo "===== comparison"
      compare "$([ "$PART" = 5 ] && echo 'six many' || echo launch)" || failed+=("comparison")
      ;;
    *) return 2 ;;
  esac
  echo "FAILED: ${#failed[@]}" "${failed[@]}"
  [ ${#failed[@]} = 0 ]
}

run
exit
