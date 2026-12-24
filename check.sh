#!/bin/bash
# Which folders count as imported when a call by name is linked, in a new index, after a save and after an upgrade:
# zap 1.28.0 in a folder with another name than its module, and in a folder "zap", and caddy 2.8.4.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/trace
mkdir -p "$work"
failed=()
git worktree add -q --detach "$work/older" 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
(cd "$work/older" && go build -o "$work/gortex-older" ./cmd/gortex) || exit 1
cat > internal/resolver/trace_calls.go <<'GO'
package resolver

import (
	"fmt"
	"os"
	"slices"
	"strings"

	"github.com/zzet/gortex/internal/graph"
)

var traceFiles = []string{
	"zapcore/entry_ext_test.go", "exp/zapslog/handler.go", "exp/zapslog/handler_test.go",
	"caddyconfig/httpcaddyfile/builtins.go", "caddyhttp/reverseproxy/caddyfile.go", "caddyhttp/caddyauth/caddyauth.go",
}

var traceNames = []string{"Core", "Bool", "Int64", "Duration", "Set"}

func traced(file string) bool {
	return slices.ContainsFunc(traceFiles, func(end string) bool { return strings.HasSuffix(file, end) })
}

func traceIDs(nodes []*graph.Node) (out []string) {
	for _, n := range nodes {
		out = append(out, string(n.Kind)+" "+n.ID)
	}
	return out
}

func traceKeys(set map[string]struct{}) (out []string) {
	for k := range set {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

func (r *Resolver) traceCandidates(e *graph.Edge, name string, raw, left []*graph.Node) {
	if traced(e.FilePath) && slices.Contains(traceNames, name) {
		fmt.Fprintf(os.Stderr, "TRACE choose %s:%d %s | from the folders %v | all %v | left %v\n", e.FilePath, e.Line, name, traceKeys(r.reachableDirsByFile[e.FilePath]), traceIDs(raw), traceIDs(left))
	}
}

func traceImports(how, file string, targets []string, reachable map[string]struct{}) {
	if traced(file) {
		fmt.Fprintf(os.Stderr, "TRACE folders %s %s | imports %v | folders %v\n", how, file, targets, traceKeys(reachable))
	}
}

func (r *Resolver) traceGuard(file string, j *reindexJob, target *graph.Node, reachable, lone bool, closure map[string]map[string]struct{}) {
	if traced(file) && slices.ContainsFunc(traceNames, func(n string) bool { return strings.HasSuffix(j.oldTo, "::*."+n) || strings.HasSuffix(j.oldTo, "::"+n) }) {
		fmt.Fprintf(os.Stderr, "TRACE check %s:%d %s -> %s | folder imported %v | only method of the name %v | folders %v\n", file, j.edge.Line, j.oldTo, target.ID, reachable, lone, traceKeys(closure[file]))
	}
}
GO
cat > "$work/patch.py" <<'PY'
import sys
def change(path, *pairs):
    text = open(path).read()
    for old, new in pairs:
        if text.count(old) != 1:
            sys.exit(f'{path}: {text.count(old)} times {old!r}')
        text = text.replace(old, new)
    open(path, 'w').write(text)
change('internal/resolver/resolver.go',
       ('\tcandidates := r.filterByReachability(e.FilePath, rawCandidates)\n', '\tcandidates := r.filterByReachability(e.FilePath, rawCandidates)\n\tr.traceCandidates(e, methodName, rawCandidates, candidates)\n'),
       ('\t\tif stable {\n\t\t\tstableByFile[filePath] = reachable[filePath]\n', '\t\ttraceImports("page", filePath, importsByFile[filePath], reachable[filePath])\n\t\tif stable {\n\t\t\tstableByFile[filePath] = reachable[filePath]\n'),
       ('\tr.reachableDirsByFile = idx\n', '\tfor file, dirs := range idx {\n\t\ttraceImports("whole", file, nil, dirs)\n\t}\n\tr.reachableDirsByFile = idx\n'))
change('internal/resolver/cross_pkg_guard.go',
       ('\t\tif r.targetImportReachable(callerFile, callerNode, target, closure) {\n', '\t\tr.traceGuard(callerFile, j, target, r.targetImportReachable(callerFile, callerNode, target, closure), r.loneMemberDefnKeep(target, j.edge, j.oldTo, callerFile), closure)\n\t\tif r.targetImportReachable(callerFile, callerNode, target, closure) {\n'))
PY
cat > "$work/links.py" <<'PY'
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
LARGE = ('10f4c8f4f64fcdf6b72290d8281cb5a351c772de', 'a702d005ba99a51fcf404e3f1d6393925a0f2b5c', [])  # with internal/indexer, about 160 Go files
PAIRS = {
    'six': ('d1f3b6675702248d8fb77a1659fbd429d31a76fb', '6a9e2e8b3cb7dba5cad8921f3b7c0e46ae6aec41', ['internal/resolver/resolver.go']),
    'many': ('10f4c8f4f64fcdf6b72290d8281cb5a351c772de', 'fd0c86c4efa294eba85dc69a34d0266152eb02c7', ['internal/reach/topology_repo_test.go', 'internal/resolver/version.go']),
}
WAYS = ['checkout', 'first', 'single']
if os.environ.get('PAIR') == 'large':
    PAIRS, PATHS = {'large': LARGE}, PATHS + ['internal/indexer']
PAIRS = {k: v for k, v in PAIRS.items() if k in os.environ.get('PAIR', k).split(',')}
WAYS = [w for w in WAYS if w in os.environ.get('WAY', w).split(',')]
say = lambda *a: print(*a, flush=True)


def prepare(folder):
    for pair, (one, two, _) in PAIRS.items():
        for name, rev in (('one', one), ('two', two)):
            data = subprocess.run(['git', 'archive', rev, *PATHS], capture_output=True, check=True).stdout
            tarfile.open(fileobj=io.BytesIO(data)).extractall(folder / pair / name, filter='data')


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
        self.root, self.binary, self.port, self.store, self.repo = root, binary, port, root / 'store.sqlite', root / os.environ.get('FOLDER', 'repo')
        for d in ('home', 'tmp', self.repo.name):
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

    def steps(self, since):
        out = []
        for line in open(self.root / 'stdout.txt', errors='replace'):
            if '"dataflow: params materialized"' in line:
                j = json.loads(line)
                if j.get('ts', 0) >= since:
                    out.append(j)
        return out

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
        for n, other in (('one', 'two'), ('two', 'one')) if os.environ.get('NEW') != '0' else ():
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
                steps = d.steps(since)
                say(name, pair, way, 'to', n, 'argument steps:', len(steps), 'files each, most first:', sorted((s['files'] for s in steps), reverse=True)[:12])
                for s in sorted(steps, key=lambda s: -s['files'])[:2]:
                    say('     ', json.dumps({k: v for k, v in s.items() if v and k not in ('level', 'msg', 'caller', 'logger')})[:900])
                d.log.flush()
                for line in open(d.root / 'stdout.txt', errors='replace'):
                    if line.startswith('TRACE ') and float(line.split(' ', 2)[1]) >= since:
                        say(name, pair, way, 'to', n, '|', line.rstrip()[:3000])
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
                    at = collections.defaultdict(set)
                    for r in fresh:
                        if r[2] in ('calls', 'arg_of', 'returns_to'):
                            at[r[0], r[2], r[3], r[4]].add(r[1])
                    guess = [r for r in extra if own(r[1]) and any(map(open_name, at.get((r[0], r[2], r[3], r[4]), ())))]
                    say(f'{v}: links to an own symbol where a new index leaves the name open: {dict(C(r[2] for r in guess))}')
                for v, w in ((a, b), (b, a)):
                    lost = [r for r in now[v].keys() & new[v, n].keys() & new[w, n].keys() if r not in now[w]]
                    dump[f'{pair} {way} {n} right with {v}, not with {w}'] = kept = []
                    at, line = collections.defaultdict(list), collections.defaultdict(list)
                    for r in now[w].keys() - new[w, n].keys():
                        at[r[0], r[2], r[3], r[4]].append(r[1])
                        line[r[2], r[3], r[4], r[1]].append(r[0])
                    kinds, shown = C(), []
                    places = {(r[3], r[4]) for r in lost}
                    near = collections.defaultdict(list)
                    for r in now[w]:
                        if (r[3], r[4]) in places:
                            near[r[3], r[4]].append(r[:3])
                    for r in sorted(lost, key=lambda r: (r[3] not in files, r[2], r[3], r[4])):
                        there = at.get((r[0], r[2], r[3], r[4]), [])
                        others = line.get((r[2], r[3], r[4], r[1]), [])
                        kept.append([*r, new[v, n][r], now[v][r], there[:3], others[:3], [x for x in near[r[3], r[4]] if x[2] == r[2] or {x[2], r[2]} == {'reads', 'references'}][:20]])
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
PY
cat > "$work/trace.py" <<'PY'
"""Which folders count as imported when a call by name is linked: in a new index, after an upgrade and after a save.

trace.py <files> <folder> <binary> <older binary> <port> <saved files...>
"""
import collections, json, os, re, shutil, sqlite3, subprocess, sys, time
import links

say = links.say
top = os.environ.get('FOLDER', 'repo')


class Daemon(links.Daemon):
    def again(self, binary):
        self.stop()
        self.binary = binary
        self.log = open(self.root / 'stdout.txt', 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{self.port}'],
                                  cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: links.urllib.request.urlopen(f'http://127.0.0.1:{self.port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.settle(20)

    def links(self):
        d = sqlite3.connect(f'{self.store.resolve().as_uri()}?mode=ro', uri=True)
        found = {(a, b, k, f, l): f'{s or ""}|{o or ""}|{c:g}' for a, b, k, f, l, s, o, c in
                 d.execute("SELECT from_id, to_id, kind, file_path, line, semantic_source, origin, confidence FROM edges WHERE view_gen = 0 AND kind IN ('calls', 'imports')")}
        self.nodes = {i: (k, f) for i, k, f in d.execute('SELECT id, kind, file_path FROM nodes WHERE view_gen = 0')}
        d.close()
        return found

    def traces(self, since=0):
        self.log.flush()
        text = open(self.root / 'stdout.txt', errors='replace').read()
        seen = collections.OrderedDict()
        for line in text[since:].split('\n'):
            if line.startswith('TRACE '):
                seen[line] = seen.get(line, 0) + 1
        for line, n in list(seen.items())[:220]:
            say(f'      {n}x {line[6:1500]}')
        return len(text)


def last(x):
    return re.split(r'::|\.', re.sub(r'\[.*?\]', '', x.split('#', 1)[0]))[-1]


def compare(title, new, have, base):
    sites = collections.defaultdict(lambda: (set(), set()))
    for x in new.keys() ^ have.keys():
        if x[2] == 'calls':
            sites[x[3], x[4], x[0], last(x[1])][x not in new].add(x[1])
    say(f'\n--- {title}: {len(sites)} places with a different call')
    for (f, l, caller, n), (gone, came) in sorted(sites.items())[:80]:
        try:
            text = (base / f.split('/', 1)[1]).read_text(errors='replace').split('\n')[l - 1].strip()
        except (OSError, IndexError):
            text = '?'
        say(f'   {f}:{l}  {text[:110]} | new index {sorted(gone)} | now {sorted(came)}')


files, folder, binary, older, port, saves = links.P(sys.argv[1]).resolve(), links.P(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4], int(sys.argv[5]), sys.argv[6:]
folder.mkdir(parents=True)


def imports(d, have):
    for f in saves:
        say(f'   imports of {f}:')
        for x in sorted(x for x in have if x[2] == 'imports' and x[3] == f'{top}/{f}'):
            say(f'      {x[1]}  ({"the target is a %s of %s" % d.nodes[x[1]] if x[1] in d.nodes else "no such node"})')


say('##### a new index')
d = Daemon(folder / 'new', binary, port, [('one', files)])
new = d.links()
imports(d, new)
end = d.traces()
for name in saves:
    with open(d.repo / name, 'a') as f:
        f.write('\n// saved\n')
    d.settle(15)
compare('after a save of these files', new, d.links(), files)
d.traces(end)
d.stop()
shutil.rmtree(d.root)
say('\n##### an upgrade')
d = Daemon(folder / 'upgrade', older, port, [('one', files)])
end = d.traces()
d.again(binary)
have = d.links()
imports(d, have)
compare('after the upgrade', new, have, files)
d.traces(end)
for name in saves:
    with open(d.repo / name, 'a') as f:
        f.write('\n// saved\n')
    d.settle(15)
compare('after the upgrade and a save of these files', new, d.links(), files)
d.stop()
shutil.rmtree(d.root)
PY
python3 "$work/patch.py" && gofmt -l internal/resolver && go vet ./internal/resolver && go build -o "$work/gortex" ./cmd/gortex || exit 1
git clone -q --depth 1 --branch v1.28.0 https://github.com/uber-go/zap "$work/zap" && rm -rf "$work/zap/.git" || exit 1
git clone -q --depth 1 --branch v2.8.4 https://github.com/caddyserver/caddy "$work/caddy" && rm -rf "$work/caddy/.git" || exit 1
(cd "$work/zap" && go mod download); (cd "$work/caddy" && go mod download)
run() { # <title> <files> <folder name> <saved files...>
  echo "===== $1"
  FOLDER=$3 python3 "$work/trace.py" "$work/$2" "$work/run-$2-$3" "$work/gortex" "$work/gortex-older" 7701 "${@:4}" 2>&1 || failed+=("$1")
}
run 'zap in a folder "repo"' zap repo zapcore/entry_ext_test.go exp/zapslog/handler.go exp/zapslog/handler_test.go
run 'zap in a folder "zap"' zap zap zapcore/entry_ext_test.go exp/zapslog/handler.go exp/zapslog/handler_test.go
run 'caddy in a folder "caddy"' caddy caddy caddyconfig/httpcaddyfile/builtins.go modules/caddyhttp/reverseproxy/caddyfile.go modules/caddyhttp/caddyauth/caddyauth.go
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
