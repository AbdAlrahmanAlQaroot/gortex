#!/bin/bash
# The calls of two Go repositories (caddy 2.8.4 and zap 1.28.0) after an upgrade, compared with a new index of the same
# files: from v0.64.13 to v0.64.14, and from v0.64.14 to the current state. Every call that differs is printed, with
# what the Go type checker says about it.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/calls
mkdir -p "$work"
failed=()
build() { # <name> [commit]: the checked out state, or that commit
  local from=.
  if [ -n "${2:-}" ]; then
    git worktree add -q --detach "$work/source-$1" "$2" && from="$work/source-$1"
  fi
  (cd "$from" && go build -o "$work/gortex-$1" ./cmd/gortex) 2> "$work/build.log" || { tail -20 "$work/build.log"; exit 1; }
}
mkdir -p internal/calltypes
cat > internal/calltypes/main.go <<'GO'
// Command calltypes prints what the Go type checker says about every call in the given modules, one JSON object per line.
package main

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/token"
	"go/types"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/tools/go/packages"
)

type call struct {
	File      string   `json:"file"`
	First     int      `json:"first"` // the line where the call starts
	Line      int      `json:"line"`  // the line of the called name
	Last      int      `json:"last"`
	Name      string   `json:"name"`
	Kind      string   `json:"kind"`
	Path      string   `json:"path"`
	Owner     string   `json:"owner"`
	Interface bool     `json:"interface,omitempty"`
	Needs     []string `json:"needs,omitempty"` // the methods of that interface
	At        string   `json:"at"`
	AtLine    int      `json:"at_line"`
}

type typeInfo struct {
	Type      string   `json:"type"`
	Interface bool     `json:"interface,omitempty"`
	Methods   []string `json:"methods"`
}

func methods(t types.Type) []string {
	set, names := types.NewMethodSet(t), []string{}
	for i := 0; i < set.Len(); i++ {
		names = append(names, set.At(i).Obj().Name())
	}
	return names
}

func main() {
	root, err := filepath.EvalSymlinks(os.Args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	seen := map[string]bool{}
	out := json.NewEncoder(os.Stdout)
	for _, dir := range os.Args[2:] {
		pkgs, err := packages.Load(&packages.Config{
			Dir:   filepath.Join(root, dir),
			Tests: true,
			Mode: packages.NeedName | packages.NeedFiles | packages.NeedCompiledGoFiles | packages.NeedImports |
				packages.NeedTypes | packages.NeedTypesSizes | packages.NeedSyntax | packages.NeedTypesInfo,
		}, "./...")
		if err != nil {
			fmt.Fprintln(os.Stderr, dir, err)
			continue
		}
		fmt.Fprintln(os.Stderr, dir, len(pkgs), "packages")
		for _, pkg := range pkgs {
			for _, e := range pkg.Errors {
				fmt.Fprintln(os.Stderr, dir, e)
			}
			if pkg.Types == nil || pkg.TypesInfo == nil {
				continue
			}
			relative := func(pos token.Pos) (string, int) {
				p := pkg.Fset.Position(pos)
				name, err := filepath.Rel(root, p.Filename)
				if err != nil || strings.HasPrefix(name, "..") {
					return "", p.Line
				}
				return filepath.ToSlash(name), p.Line
			}
			for _, name := range pkg.Types.Scope().Names() {
				obj, ok := pkg.Types.Scope().Lookup(name).(*types.TypeName)
				if !ok || obj.IsAlias() {
					continue
				}
				info := typeInfo{Type: pkg.Types.Path() + "::" + name, Interface: types.IsInterface(obj.Type())}
				if info.Interface {
					info.Methods = methods(obj.Type())
				} else {
					info.Methods = methods(types.NewPointer(obj.Type()))
				}
				_ = out.Encode(info)
			}
			for _, file := range pkg.Syntax {
				ast.Inspect(file, func(n ast.Node) bool {
					c, ok := n.(*ast.CallExpr)
					if !ok {
						return true
					}
					fun := ast.Unparen(c.Fun)
					switch x := fun.(type) {
					case *ast.IndexExpr:
						fun = x.X
					case *ast.IndexListExpr:
						fun = x.X
					}
					var id *ast.Ident
					switch x := fun.(type) {
					case *ast.Ident:
						id = x
					case *ast.SelectorExpr:
						id = x.Sel
					default:
						return true
					}
					where := pkg.Fset.Position(id.Pos()).String()
					if seen[where] {
						return true
					}
					seen[where] = true
					var r call
					r.File, r.Line = relative(id.Pos())
					_, r.First = relative(c.Pos())
					_, r.Last = relative(c.End())
					r.Name, r.Kind = id.Name, "unknown"
					obj := pkg.TypesInfo.Uses[id]
					switch o := obj.(type) {
					case *types.Func:
						o = o.Origin()
						obj, r.Kind = o, "function"
						if recv := o.Type().(*types.Signature).Recv(); recv != nil {
							r.Kind = "method"
							t := types.Unalias(recv.Type())
							if p, ok := t.(*types.Pointer); ok {
								t = types.Unalias(p.Elem())
							}
							if n, ok := t.(*types.Named); ok {
								r.Owner = n.Obj().Name()
							}
							if types.IsInterface(t) {
								r.Interface, r.Needs = true, methods(t)
							}
						}
					case *types.TypeName:
						r.Kind = "conversion"
					case *types.Builtin:
						r.Kind = "builtin"
					case *types.Var:
						r.Kind = "variable"
					}
					if obj != nil {
						if obj.Pkg() != nil {
							r.Path = obj.Pkg().Path()
						}
						if obj.Pos().IsValid() {
							r.At, r.AtLine = relative(obj.Pos())
						}
					}
					_ = out.Encode(r)
					return true
				})
			}
		}
	}
}
GO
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
cat > "$work/calls.py" <<'PY'
"""Every call whose link differs from a new index after an upgrade.

calls.py <files> <folder> <binary> <older binary> <port> <type check output> [file to save ...]

Indexes the files with the older version, starts with the newer one, which reads every file again, starts once more,
saves the named files with one more comment line at the end, and starts with a forced Go check. Prints every call
that differs from a new index of the newer version, and the links on those lines after each step.
"""
import base64, collections, json, lzma, re, shutil, sqlite3, subprocess, sys, time
import links

say, C = links.say, links.C
NOTED = ('exceed the exact-pass bound', 'warmup delta frontier', 'whole-graph pass complete', 'enrichment complete', 'enrichment failed', 'skipping unloadable')


class Daemon(links.Daemon):
    def again(self, binary, **env):
        self.stop()
        self.binary, since = binary, time.time()
        self.log = open(self.root / 'stdout.txt', 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{self.port}'],
                                  cwd=self.root, env=self.env | env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: links.urllib.request.urlopen(f'http://127.0.0.1:{self.port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.settle(25)
        self.log.flush()
        for line in open(self.root / 'stdout.txt', errors='replace'):
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if j.get('ts', 0) >= since and any(x in j.get('msg', '') for x in NOTED):
                say('     ', round(j['ts'] - since, 1), 's', j['msg'], {k: v for k, v in j.items() if k in ('files', 'elapsed', 'edges', 'provider', 'error')})

    def links(self):
        """{(source, target, kind, file, line): what made it}"""
        d = sqlite3.connect(f'{self.store.resolve().as_uri()}?mode=ro', uri=True)
        rows = d.execute('SELECT from_id, to_id, kind, file_path, line, semantic_source, origin, confidence FROM edges WHERE view_gen = 0')
        found = {(a, b, k, f, l): f'{s or ""}|{o or ""}|{c:g}' for a, b, k, f, l, s, o, c in rows}
        d.close()
        return found


def last(x):
    return re.split(r'::|\.', re.sub(r'\[.*?\]', '', x.split('#', 1)[0]))[-1]


files, folder, binary, older, port, checked, saves = links.P(sys.argv[1]).resolve(), links.P(sys.argv[2]).resolve(), sys.argv[3], sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7:]
folder.mkdir(parents=True)
base = folder / 'files'
shutil.copytree(files, base)


def close(d):
    d.stop()
    shutil.rmtree(d.root)


state = {}
d = Daemon(folder / 'first', binary, port, [('one', base)]); state['new'] = d.links(); close(d)
d = Daemon(folder / 'second', binary, port, [('one', base)]); second = d.links(); close(d)
say(f'two new indexes: {len(second)} links, {len(second.keys() ^ state["new"].keys())} differ')
del second
d = Daemon(folder / 'upgrade', older, port, [('one', base)]); state['older'] = d.links()
d.again(binary); state['upgrade'] = d.links()
d.again(binary); state['start'] = d.links()
if saves:
    for name in saves:
        with open(d.repo / name, 'a') as f:
            f.write('\n// saved\n')
        d.settle(20)
    state['save'] = d.links()
d.again(binary, GORTEX_WARMUP_FORCE_ENRICH='1'); state['forced'] = d.links()
close(d)

new = state['new']
for name, have in state.items():
    if name != 'new':
        m, e = C(x[2] for x in new.keys() - have.keys()), C(x[2] for x in have.keys() - new.keys())
        say(f'{name:8} {len(new)} links in the new index, {sum(m.values())} missing, {sum(e.values())} extra; calls {m["calls"]} and {e["calls"]};', {k: (m[k], e[k]) for k in sorted(m.keys() | e.keys()) if k != 'calls'})

changed = {x for x in new.keys() ^ state['upgrade'].keys()}
sites = collections.defaultdict(lambda: (set(), set()))
for x in changed:
    if x[2] == 'calls':
        sites[x[3], x[4], x[0], last(x[1])][x not in new].add(x[1])
truth = collections.defaultdict(list)
types = {}
for line in open(checked):
    j = json.loads(line)
    if 'type' in j:
        types[j['type']] = sorted(set(types.get(j['type'], [])) | set(j['methods']))
    elif j['file']:
        truth[j['file']].append(j)


def known(file, line, name):
    return [t for t in truth[file.removeprefix('repo/')] if t['name'] == name and t['first'] <= line <= t['line']]


say(f'\n##### calls that differ after the upgrade: {len(sites)} places')
for n, ((file, line, caller, name), (gone, came)) in enumerate(sorted(sites.items())):
    if n >= 400:
        say('  ... the others are in the rows at the end')
        break
    try:
        text = (base / file.removeprefix('repo/')).read_text(errors='replace').split('\n')[line - 1].strip()
    except (OSError, IndexError):
        text = '?'
    say(f'{n + 1:4} {file.removeprefix("repo/")}:{line}  {text[:170]}\n       caller: {caller.split("::", 1)[-1]}')
    for title, group, have in (('new index', gone, new), ('now', came, state['upgrade'])):
        for to in sorted(group):
            x = (caller, to, 'calls', file, line)
            say(f'       {title}: {to} ({have[x]}); also in: {", ".join(s for s in state if s not in ("new", "upgrade") and x in state[s]) or "-"}')
    for t in known(file, line, name):
        say(f'       type check: {t["kind"]} {t["path"]} {t["owner"]} {t["name"]} {"(interface)" if t.get("interface") else ""} {t["at"]}:{t["at_line"]}')

places = {(x[3], x[4]) for x in changed}
if len(places) > 6000:  # only the calls then
    places = {(x[3], x[4]) for x in changed if x[2] == 'calls'}
at = {s: [[*x, by] for x, by in sorted(have.items()) if (x[3], x[4]) in places] for s, have in state.items()}
lines = {f'{f}:{l}': (base / f.removeprefix('repo/')).read_text(errors='replace').split('\n')[l - 1][:300] for f, l in places if l and (base / f.removeprefix('repo/')).is_file()}
wanted = {f for f, _ in places}
data = {'links': at, 'text': lines, 'types': types, 'calls': [t for f in wanted for t in truth[f.removeprefix('repo/')]]}
data = base64.b64encode(lzma.compress(json.dumps(data, separators=(',', ':')).encode())).decode()
say(f'\nrows for a closer look (base64 of xz of JSON), {len(data)} characters')
for i in range(0, len(data), 3000):
    say('ROWS ' + data[i:i + 3000])
PY

go vet ./internal/calltypes && go build -o "$work/calltypes" ./internal/calltypes || exit 1
rm -rf internal/calltypes
fetch() { # <name> <address> <version> <module folders...>
  local name=$1 address=$2 version=$3
  shift 3
  git clone -q --depth 1 --branch "$version" "$address" "$work/files-$name" 2> "$work/clone.log" || { tail -3 "$work/clone.log"; exit 1; }
  rm -rf "$work/files-$name/.git"
  (cd "$work/files-$name" && go mod download 2>&1 | tail -3)
  cp -r "$work/files-$name" "$work/checked-$name"
  "$work/calltypes" "$work/checked-$name" "$@" > "$work/types-$name.json" 2> "$work/types-$name.log" || failed+=("types of $name")
  echo "===== $name: $(find "$work/files-$name" -name '*.go' | wc -l) Go files, $(wc -l < "$work/types-$name.json") lines from the type check"
  sort "$work/types-$name.log" | uniq -c | sort -rn | head -12
}
fetch caddy https://github.com/caddyserver/caddy v2.8.4 .
fetch zap https://github.com/uber-go/zap v1.28.0 . exp benchmarks zapgrpc/internal/test
build v0.64.13 d98824b53741e18d11d42c16c88fe6358edbe447
build v0.64.14 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
build current
run() { # <name> <older> <newer> [saved files...]
  echo "===== $1: from $2 to $3"
  python3 "$work/calls.py" "$work/files-$1" "$work/run-$1-$3" "$work/gortex-$3" "$work/gortex-$2" 7701 "$work/types-$1.json" "${@:4}" 2>&1 || failed+=("$1 $3")
}
run caddy v0.64.14 current
run zap v0.64.14 current zapcore/entry_ext_test.go
run zap v0.64.13 v0.64.14 zapcore/entry_ext_test.go
run caddy v0.64.13 v0.64.14
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
