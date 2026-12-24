#!/bin/bash
# What a save does to the links of a Go project, with v0.64.14 and with the current state. Each starts with a new index
# or right after an upgrade. Some files are saved, one at a time, with a new comment line. The Go type checker says which
# links are right. All right links that are gone from files that nobody saved are listed, with what is there now.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/saves
mkdir -p "$work"
failed=()
export ROUNDS=1
case "${PART:?}" in
  1) entries=(zap:new caddy:new) ;;
  2) entries=(hugo:new) ;;
  *) exit 2 ;;
esac
mkdir -p internal/calltypes
cat > internal/calltypes/main.go <<'GO'
// Command calltypes prints what the Go type checker says about every used name in the given modules, one JSON object per line.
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
	Use       string   `json:"use"` // call, value (a function that is not called) or name (anything else)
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
					r.Use = "call"
					describe(&r, pkg.TypesInfo.Uses[id], relative)
					_ = out.Encode(r)
					return true
				})
				ast.Inspect(file, func(n ast.Node) bool {
					id, ok := n.(*ast.Ident)
					if !ok {
						return true
					}
					obj := pkg.TypesInfo.Uses[id]
					if obj == nil || obj.Pkg() == nil {
						return true
					}
					if _, ok := obj.(*types.PkgName); ok {
						return true
					}
					where := pkg.Fset.Position(id.Pos()).String()
					if seen[where] {
						return true
					}
					seen[where] = true
					r := call{Name: id.Name, Use: "name", Kind: "unknown"}
					if _, ok := obj.(*types.Func); ok {
						r.Use = "value"
					}
					r.File, r.Line = relative(id.Pos())
					r.First, r.Last = r.Line, r.Line
					describe(&r, obj, relative)
					_ = out.Encode(r)
					return true
				})
			}
		}
	}
}

// describe fills in what obj is and where it is declared.
func describe(r *call, obj types.Object, relative func(token.Pos) (string, int)) {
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
		r.Kind = "type"
		if r.Use == "call" {
			r.Kind = "conversion"
		}
	case *types.Builtin:
		r.Kind = "builtin"
	case *types.Const:
		r.Kind = "constant"
	case *types.Var:
		o = o.Origin()
		obj, r.Kind = o, "variable"
		if o.IsField() {
			r.Kind = "field"
		} else if r.Use == "name" && o.Pkg() != nil && o.Parent() != o.Pkg().Scope() {
			r.Kind = "local"
		}
	}
	if obj == nil {
		return
	}
	if obj.Pkg() != nil {
		r.Path = obj.Pkg().Path()
	}
	if obj.Pos().IsValid() {
		r.At, r.AtLine = relative(obj.Pos())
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
cat > "$work/upgrade_daemon.py" <<'PY'
import json, pathlib, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import links
say = links.say
NOTED = ('exceed the exact-pass bound', 'warmup delta frontier', 'warmup phase done', 'enrichment complete', 'whole-graph pass complete', 'enrichment starting', 'marker current',
         'enrichment failed', 'go-types: package load starting', 'compiler state released', 'skipping unloadable', 'refused a write', 'arguments linked')


class Daemon(links.Daemon):
    def again(self, binary):
        self.stop()
        self.binary, since = binary, time.time()
        self.log = open(self.root / 'stdout.txt', 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{self.port}'],
                                  cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: links.urllib.request.urlopen(f'http://127.0.0.1:{self.port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.settle(25)
        self.notes(since)

    def notes(self, since):
        self.log.flush()
        for line in open(self.root / 'stdout.txt', errors='replace'):
            try:
                j = json.loads(line)
            except ValueError:
                continue
            text = j.get('msg', '')
            if j.get('ts', 0) >= since and any(x in text for x in NOTED):
                say('     ', round(j['ts'] - since, 1), 's', text, {k: v for k, v in j.items() if k in ('files', 'elapsed', 'exact', 'phase', 'edges', 'provider', 'error', 'reason')})
PY
cat > "$work/saves.py" <<'PY'
"""What a save does to the links of a Go project, in several versions, judged by the Go type checker.

saves.py choose <files> <type check output> <number of files> <wanted files, with commas>
    prints the files to save: the wanted ones, those that pass most functions as arguments, and a random choice
saves.py run <files> <folder> <file with the list> <port> <name> <binary> [older binary]
    makes a new index, or with an older binary starts on its store. Then saves each file twice, one at a time: first
    with a comment line under its package clause, so that all lines move, then with a new function at its end as well
saves.py compare <files> <folder> <type check output> <name>...
"""
import collections, json, os, pathlib, pickle, random, re, shutil, sqlite3, subprocess, sys, time, traceback
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import links, upgrade_daemon
say, C, P = links.say, collections.Counter, pathlib.Path
last = lambda x: re.split(r'::|\.', re.sub(r'\[.*?\]', '', x.split('#', 1)[0]))[-1]
is_open = lambda x: 'unresolved::' in x
NAMES = ('references', 'reads', 'writes', 'accesses_field')
CLASSES = ('call', 'passed function', 'other name')
TITLES = ('a comment line', 'a new function')[:int(os.environ.get('ROUNDS', '2'))]
MARK = 'savedByTheCheck'
passed = [x for x in os.environ.get('PASSED', '').split(',') if x]
clause = lambda path: next(n for n, t in enumerate(path.read_text(errors='replace').split('\n'), 1) if re.match(r'package \w+', t))


def type_check(path):
    uses, types = collections.defaultdict(list), {}
    for row in open(path):
        j = json.loads(row)
        if 'type' in j:
            types[j['type']] = set(types.get(j['type'], ())) | set(j['methods'])
        elif j.get('file'):
            uses['repo/' + j['file'], j['name']].append(j)
    return uses, types


def choose(files, types, number, wanted):
    uses, _ = type_check(types)
    own, other = C(), C()
    for (f, _), found in uses.items():
        for u in found:
            if u['use'] == 'value' and u.get('at'):
                (own if 'repo/' + u['at'] == f else other)[f.removeprefix('repo/')] += 1
    usable = {p.relative_to(files).as_posix() for p in files.rglob('*.go') if re.search(r'^func ', p.read_text(errors='replace'), re.M) and re.search(r'^package \w+', p.read_text(errors='replace'), re.M)}
    chosen = [f for f in wanted if f in usable]
    for count in (own, other):
        chosen += [f for f, _ in count.most_common() if f in usable and f not in chosen][:5]
    random.seed(20261224)
    rest = sorted(usable - set(chosen))
    print('\n'.join(chosen + sorted(random.sample(rest, max(0, min(len(rest), number - len(chosen)))))))


class Daemon(upgrade_daemon.Daemon):
    def rows(self, file):
        d = sqlite3.connect(f'{self.store.resolve().as_uri()}?mode=ro', uri=True, timeout=30)
        found = {(a, b, k, 'repo/' + file, l): m for a, b, k, l, m in d.execute(
            "SELECT from_id, to_id, kind, line, coalesce(nullif(semantic_source, ''), nullif(origin, ''), '') FROM edges WHERE view_gen = 0 AND file_path = ?", ('repo/' + file,))}
        d.close()
        return found

    def save(self, file, content):
        """The links of the file when the store first changes, or None. Returns when nothing has changed for eight seconds."""
        before, first, start = self.rows(file), None, time.time()
        (self.root / 'tmp' / 'next').write_text(content)
        os.replace(self.root / 'tmp' / 'next', self.repo / file)
        now, since, used = before, time.time(), links.cpu(self.p.pid)[0]
        while time.time() - since < (8 if first else 20) and time.time() - start < 240:
            time.sleep(.25)
            have, spent = self.rows(file), links.cpu(self.p.pid)[0]
            if have != now or spent - used > .1:
                since = time.time()
            if first is None and have != before:
                first = have
            now, used = have, spent
        if self.p.poll() is not None:
            self.fail('the daemon stopped')
        return first

    def ask(self, when):
        rows = self.links() if passed else {}
        for s in passed:
            say(f'\n   {when}: links to {s.split("::")[1]}:', *[f'\n      {k} from {a.removeprefix("repo/")} at line {l}, made by {by or "name"}' for (a, b, k, f, l), by in sorted(rows.items()) if b == 'repo/' + s and k in ('calls', *NAMES)])
            say('      as an argument:', [(b.removeprefix('repo/'), l) for (a, b, k, f, l) in sorted(rows) if a == 'repo/' + s and k == 'arg_of'])
            for tool, extra in (('find_usages', ()), ('safe_delete_symbol', ('--arg', 'dry_run=true'))):
                r = subprocess.run([self.binary, 'call', tool, '--index', str(self.repo), '--arg', f'id=repo/{s}', *extra, '--format', 'json'], cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
                say(f'      {tool}: exit {r.returncode}:', re.sub(r'\s+', ' ', r.stdout)[:900], ('| ' + re.sub(r'\s+', ' ', r.stderr)[-300:]) if r.returncode else '')


def run(files, folder, saved, port, name, binary, older=None):
    start = time.time()
    folder.mkdir(parents=True, exist_ok=True)
    say(f'######## {name}, {"after an upgrade" if older else "a new index"}')
    d = Daemon(folder / name, older or binary, port, [('one', files)])
    if older:
        d.again(binary)
    say(f'{time.time() - start:.0f} s until it was idle')
    d.ask('before')
    out = {'before': d.links()}
    n = 0
    for title in TITLES:
        firsts, quiet = {}, []
        for f in saved:
            n += 1
            text = (files / f).read_text().split('\n')
            text.insert(clause(files / f), f'// Saved by the check, number {n}.')
            first = d.save(f, '\n'.join(text) + (f'\nfunc {MARK}{n}() {{}}\n' if title == 'a new function' else ''))
            if first is None:
                quiet.append(f)
            firsts.update(first or d.rows(f))
        d.settle(25)
        out[title] = firsts, d.links()
        say(f'\n{time.time() - start:.0f} s: every file saved with {title}; no change in the store after: {quiet}')
        d.ask(f'after {title}')
    if passed:  # use(Handle) becomes fn := Handle
        f, handler = passed[1].split('::')
        now = (d.repo / f).read_text()
        line = next(x for x in now.split('\n') if x.strip().endswith(f', {handler})'))
        d.save(f, now.replace(line, f'\tfn := {handler}\n' + line.replace(f', {handler})', ', fn)')))
        d.settle(20)
        d.ask('after the function is assigned to a variable first')
    d.stop()
    with open(folder / f'{name}.pickle', 'wb') as f:
        pickle.dump(out, f, protocol=4)
    legs = collections.defaultdict(list)
    for line in open(d.root / 'stdout.txt', errors='replace'):
        if '"resolver: resolve legs"' in line:
            j = json.loads(line)
            for k in ('attempted', 'reindex', 'cross_package_guard', 'import_closure'):
                if k in j:
                    legs[j.get('leg'), k].append(j[k])
        elif 'shared rows:' in line:
            legs['shared rows', ''].append(line.split('shared rows:', 1)[1].strip()[:200])
    say('steps of the resolver that write links:', {f'{a} {b}': (len(v), sorted(v)[len(v) // 2], max(v)) for (a, b), v in legs.items() if a != 'shared rows'})
    looks = [[*map(int, m.groups()[:4]), m[5]] for m in (re.match(r'(\d+) links written, (\d+) guesses, (\d+) rows read, (\d+) shared, (\S+)', x) for x in legs.get(('shared rows', ''), [])) if m]
    if looks:
        middle = sorted(x[1] for x in looks)[len(looks) // 2]
        say(f'the look for shared rows: {len(looks)} times with a guess, {sum(x[1] for x in looks)} guesses in all, usually {middle}, {sum(x[3] for x in looks)} of them shared')
        for title, order in (('most guesses', 1), ('most shared', 3)):
            say(f'   {title} (links written, guesses, rows read, shared, time):', sorted(looks, key=lambda x: -x[order])[:8])
    shutil.rmtree(d.root)
    say(f'{time.time() - start:.0f} s in all')


class Judge:
    def __init__(self, files, types):
        self.files = files
        self.uses, types = type_check(types)
        self.modules = {re.search(r'^module\s+(\S+)', p.read_text(), re.M)[1]: p.parent.relative_to(files).as_posix().removeprefix('.') for p in files.rglob('go.mod')}
        self.implementing = collections.defaultdict(list)
        for t, methods in types.items():
            path, name = t.rsplit('::', 1)
            self.implementing[self.home(path), name].append(methods)
        self.functions = {u['name'] for found in self.uses.values() for u in found if u['use'] == 'value'}

    def home(self, path):
        """The folder of a package of this repository, or None"""
        path = path.removesuffix('_test')
        for m in sorted(self.modules, key=len, reverse=True):
            if path == m or path.startswith(m + '/'):
                return '/'.join(x for x in (self.modules[m], path[len(m):].strip('/')) if x)
        return None

    def at(self, file, line, name):
        found = self.uses.get((file, name), [])
        return [u for u in found if u['first'] <= line <= u['line']] or [u for u in found if u['first'] <= line <= u['last']]

    def verdict(self, target, file, line, call):
        """right, wrong, an implementation of the called interface, open, not checked or package only"""
        if is_open(target):
            return 'open'
        x = re.sub(r'\[.*?\]', '', target.split('#', 1)[0])
        if x.startswith('repo/') and '::' in x:
            path, symbol = x[5:].split('::', 1)
            here, path = True, path.rsplit('/', 1)[0] if '/' in path else ''
        else:
            x = x.removeprefix('repo::')
            m = re.match(r'(?:ext::go:|dep::|stdlib::|external::go:|external::)(.+?)::(.+)$', x)
            if not m:
                return 'package only' if x.startswith(('external-call::', 'dep::', 'external::', 'stdlib::')) else 'wrong'
            here, path, symbol = False, m[1], m[2]
        owner, _, name = symbol.rpartition('.')
        found = self.at(file, line, name)
        if not found or any(u['kind'] == 'unknown' for u in found):
            return 'not checked'
        result = 'wrong'
        for u in found:
            function = u['kind'] in ('function', 'method')
            if call and not function:
                continue
            same = path == self.home(u['path']) if here else path == u['path'] or self.home(path) is not None and self.home(path) == self.home(u['path'])
            if same and (not function or owner == u.get('owner', '') or not owner and not here):
                return 'right'
            if u.get('interface') and here and any(set(u['needs']) <= have for have in self.implementing.get((path, owner), ())):
                result = 'implementation'
        return result

    def places(self, rows, line=lambda f, l: l, shown=lambda f, l: l):
        """{(class, file, line, name): {target: (verdict, maker)}}; line gives the line in the original text, shown the one to report"""
        out = collections.defaultdict(dict)
        for (a, b, k, f, l), by in rows.items():
            if k != 'calls' and k not in NAMES or not f or not l or '#local:' in b or '#param:' in b or MARK in a + b:
                continue
            name, text = last(b), line(f, l)
            value = any(u['use'] == 'value' and u['line'] == text for u in self.uses.get((f, name), ()))
            what = 'passed function' if value else 'call' if k == 'calls' else 'other name'
            out[what, f, shown(f, text), name][b] = self.verdict(b, f, text, what == 'call'), by
        return out

    def text(self, file, line):
        try:
            return (self.files / file.removeprefix('repo/')).read_text(errors='replace').split('\n')[line - 1].strip()
        except (OSError, IndexError):
            return '?'


def compare(files, folder, types, saved, names):
    judge = Judge(files, types)
    clauses = {'repo/' + f: clause(files / f) for f in saved}
    original = lambda f, l: l - 1 if l > clauses.get(f, 10 ** 9) else l
    good = lambda p, key: {v for v, _ in p.get(key, {}).values()}
    hidden = lambda p, key: 'right' in good(p, key) and all(by == 'text_matched' for v, by in p[key].values() if v == 'right')
    lost, new_wrong, data = {}, {}, {}
    for name in names:
        try:
            data[name] = pickle.load(open(folder / f'{name}.pickle', 'rb'))
        except OSError:
            say(f'{name}: no result')
    for name, state in data.items():
        was = judge.places(state['before'])
        for title in TITLES:
            firsts, after = state[title]
            now, first = judge.places(after, original), judge.places(firsts, original)
            say(f'\n--- {name}, after saves with {title}')
            for part, chosen in (('in the saved files', clauses.__contains__), ('in the other files', lambda f: f not in clauses)):
                say(f'  {part:20} {"right before":>13} {"gone at first":>14} {"gone at the end":>16} {"right again or new":>19} {"hidden before":>14} {"hidden after":>13} {"new wrong":>10}')
                for c in CLASSES:
                    keys = [k for k in was.keys() | now.keys() if k[0] == c and chosen(k[1])]
                    right = [k for k in keys if 'right' in good(was, k)]
                    gone = [k for k in right if 'right' not in good(now, k)]
                    early = sum('right' not in good(first, k) for k in right if k[1] in clauses)
                    wrong = [k for k in keys if {t for t, (v, _) in now.get(k, {}).items() if v == 'wrong'} - was.get(k, {}).keys()]
                    say(f'  {c:20} {len(right):13} {early:14} {len(gone):16} {sum("right" in good(now, k) and "right" not in good(was, k) for k in keys):19} {sum(hidden(was, k) for k in keys):14} {sum(hidden(now, k) for k in keys):13} {len(wrong):10}')
                    if gone:
                        say('        gone, by the step that made them:', dict(C(next(by for v, by in was[k].values() if v == 'right') or 'no origin' for k in gone).most_common(5)), '| what is there now:', dict(C('+'.join(sorted(good(now, k))) or 'nothing' for k in gone).most_common(6)))
                    lost.setdefault((name, title), {}).update({k: (was[k], now.get(k, {})) for k in gone})
                    new_wrong.setdefault((name, title), {}).update({k: (was.get(k, {}), now[k]) for k in wrong})
            # a function that is passed on, up to the parameter
            function = lambda x: x.startswith('repo/') and '::' in x and '#' not in x and last(x) in judge.functions

            def ways(rows, line):
                found = collections.defaultdict(set)
                for a, b, k, f, l in rows:
                    if k == 'arg_of' and f in clauses and function(a):
                        found[a, f, line(f, l), last(b)].add('parameter' if '#param:' in b else 'open' if is_open(b) else 'function')
                return found
            old, new = ways(state['before'], lambda f, l: l), ways(after, original)
            for where, same in (('the same file', True), ('another file', False)):
                keys = [k for k in old if (k[0].split('::')[0] == k[1]) == same]
                say(f'  passed functions of {where} -> parameter: {len(keys)}, before -> after:', dict(C('+'.join(sorted(old[k])) + ' -> ' + ('+'.join(sorted(new.get(k, ()))) or 'nothing') for k in keys).most_common()))
            stale = [x for x in state['before'].keys() & after.keys() if x[3] in clauses and x[4] > clauses[x[3]] and (*x[:4], x[4] - 1) not in state['before']]
            say('  rows that stayed at the old line:', dict(C(x[2] for x in stale).most_common(8)), [f'{x[0].removeprefix("repo/")} -> {x[1].removeprefix("repo/")} at {x[4]}' for x in sorted(stale)[:4]])
    show = lambda k: f'   {k[0]:16} {k[1].removeprefix("repo/")}:{k[2]} {k[3]}  {judge.text(k[1], k[2])[:120]}'
    earlier = {name: judge.places(data[name]['before']) for name in data}
    for title in ('before the saves', *TITLES):
        after = earlier if title == 'before the saves' else {name: judge.places(data[name][title][1], original) for name in data}
        # right links that are gone although nobody saved the file they are in
        for name in data if after is not earlier else ():
            gone = {k: v for k, v in lost[name, title].items() if k[1] not in clauses}
            say(f'\n===== {title}, {name}: right links gone in files that were not saved: {len(gone)}', dict(C(k[0] for k in gone)))
            for k in sorted(gone)[:60]:
                say(show(k) + f'\n        before {gone[k][0]}\n        now {gone[k][1]}')
                for other in data:
                    if other != name:
                        was, now = 'right' in good(earlier[other], k), 'right' in good(after[other], k)
                        say(f'        {other}:', 'right before and after' if was and now else f'gone too, now {after[other].get(k, {})}' if was else f'not right before, {"right" if now else "not right"} after')
        # links that only one version has right or wrong, whatever it had before
        maker = lambda version, k, what: next(by for v, by in after[version][k].values() if v == what) or 'no origin'
        for reference, name in ((a, b) for a in data for b in data if a != b):
            for what in ('right', 'wrong'):
                for c in CLASSES:
                    all_of_them = [k for k in after[reference] if k[0] == c and what in good(after[reference], k)]
                    more = {k for k in all_of_them if what not in good(after[name], k)}
                    say(f'\n===== {title}, {what} {c}: {reference} {len(all_of_them)}, {len(more)} of them not in {name}, {sum(k[1] in clauses for k in more)} in saved files')
                    state = lambda k: '' if after is earlier else ', right before the saves' if 'right' in good(earlier[name], k) else ', not right before either'
                    for (by, now, was), n in C((maker(reference, k, what), '+'.join(sorted(good(after[name], k))) or 'nothing', state(k)) for k in more).most_common(12):
                        say(f'   {n:5} made by {by} in {reference}; in {name}: {now}{was}')
                    if what == 'right':
                        for k in random.Random(20261224).sample(sorted(more), min(len(more), 40)):
                            before = '' if after is earlier else f'before {earlier[reference].get(k, {})}, now '
                            also = '' if after is earlier else f'before {earlier[name].get(k, {})}, now '
                            say(show(k) + f'\n        {reference}: {before}{after[reference][k]}\n        {name}: {also}{after[name].get(k, {})}')


if __name__ == '__main__':
    mode, files = sys.argv[1], P(sys.argv[2]).resolve()
    if mode == 'choose':
        choose(files, sys.argv[3], int(sys.argv[4]), sys.argv[5].split(','))
    elif mode == 'run':
        folder, listed, port, name, binary, *older = sys.argv[3:]
        run(files, P(folder).resolve(), P(listed).read_text().split(), int(port), name, binary, *older)
    else:
        folder, types, listed, *names = sys.argv[3:]
        try:
            compare(files, P(folder).resolve(), types, P(listed).read_text().split(), names)
        except Exception:
            traceback.print_exc()
            sys.exit(1)
PY
release() { # <version>
  mkdir -p "$work/$1"
  for f in gortex_linux_amd64.tar.gz checksums.txt; do
    curl -fsSL --retry 5 --retry-all-errors -o "$work/$1/$f" "https://github.com/zzet/gortex/releases/download/$1/$f" || exit 1
  done
  (cd "$work/$1" && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || exit 1
  tar -xzf "$work/$1/gortex_linux_amd64.tar.gz" -C "$work/$1" || exit 1
  cp "$(find "$work/$1" -type f -name gortex | head -1)" "$work/gortex-$1" || exit 1
}
release v0.64.14
release v0.64.13
go vet ./internal/calltypes && go build -o "$work/calltypes" ./internal/calltypes || exit 1
rm -rf internal/calltypes
go build -o "$work/gortex-current" ./cmd/gortex || exit 1
for entry in "${entries[@]}"; do
  project=${entry%:*} state=${entry#*:} number=24 wanted=none folders=(.)
  case $project in
    zap) address=https://github.com/uber-go/zap version=v1.28.0 folders=(. exp benchmarks zapgrpc/internal/test)
      wanted=exp/zapslog/handler.go,zapcore/entry_ext_test.go,logger.go ;;
    prometheus) address=https://github.com/prometheus/prometheus version=v2.55.1 number=12 ;;
    caddy) address=https://github.com/caddyserver/caddy version=v2.8.4
      wanted=modules/caddyhttp/reverseproxy/caddyfile.go,modules/caddyhttp/caddyauth/caddyauth.go,caddyconfig/httpcaddyfile/builtins.go ;;
    hugo) address=https://github.com/gohugoio/hugo version=v0.140.0 number=12 ;;
  esac
  here="$work/$project-$state" files="$work/$project-$state/files"
  mkdir -p "$here"
  git clone -q --depth 1 --branch "$version" "$address" "$files" 2> "$here/clone.log" || { tail -3 "$here/clone.log"; exit 1; }
  rm -rf "$files/.git"
  (cd "$files" && go mod download 2>&1 | tail -3)
  cp -r "$files" "$here/checked"
  "$work/calltypes" "$here/checked" "${folders[@]}" > "$here/types.json" 2> "$here/types.log" || failed+=("$entry: types")
  echo "===== $project $version, $state: $(find "$files" -name '*.go' | wc -l) Go files, $(wc -l < "$here/types.json") lines from the type check"
  sort "$here/types.log" | uniq -c | sort -rn | head -8
  rm -rf "$here/checked"
  python3 "$work/saves.py" choose "$files" "$here/types.json" "$number" "$wanted" > "$here/saved.txt" || exit 1
  echo "saved files:" $(cat "$here/saved.txt")
  for name in v0.64.14 current; do
    older=()
    if [ $state = upgrade ]; then
      older=("$work/gortex-v0.64.14")
      [ $name = v0.64.14 ] && older=("$work/gortex-v0.64.13")
    fi
    python3 "$work/saves.py" run "$files" "$here/run" "$here/saved.txt" 7701 "$name" "$work/gortex-$name" ${older[@]+"${older[@]}"} 2>&1 || failed+=("$entry: $name")
  done
  python3 "$work/saves.py" compare "$files" "$here/run" "$here/types.json" "$here/saved.txt" v0.64.14 current 2>&1 || failed+=("$entry: compare")
done
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
