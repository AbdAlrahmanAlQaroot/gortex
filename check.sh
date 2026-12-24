#!/bin/bash
# What a save does to the links of a Go project: v0.64.14, the current state, and the current state with a fix for two
# calls that share a row. Each starts with a new index or right after an upgrade. About twenty files are saved, one at a
# time, first with a new comment line, then with a new function. The Go type checker says which links are right.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/saves
mkdir -p "$work"
failed=()
case "${PART:?}" in
  1) project=zap state=new ;;
  2) project=zap state=upgrade ;;
  3) project=caddy state=new ;;
  4) project=caddy state=upgrade ;;
  5) project=prometheus state=upgrade ;;
  6) project=hugo state=upgrade ;;
  *) exit 2 ;;
esac
number=24 wanted=none folders=(.)
case $project in
  zap) address=https://github.com/uber-go/zap version=v1.28.0 folders=(. exp benchmarks zapgrpc/internal/test)
    wanted=exp/zapslog/handler.go,zapcore/entry_ext_test.go,logger.go ;;
  caddy) address=https://github.com/caddyserver/caddy version=v2.8.4
    f=modules/caddyhttp/reverseproxy/caddyfile.go
    wanted=$f,modules/caddyhttp/caddyauth/caddyauth.go,caddyconfig/httpcaddyfile/builtins.go
    export PASSED=$f::parseCaddyfile,$f::parseCopyResponseCaddyfile,$f::parseCopyResponseHeadersCaddyfile ;;
  prometheus) address=https://github.com/prometheus/prometheus version=v2.55.1 number=12 ;;
  hugo) address=https://github.com/gohugoio/hugo version=v0.140.0 number=12 ;;
esac
build() { # <name> [commit]: the checked out state, or that commit
  local from=.
  if [ -n "${2:-}" ]; then
    git worktree add -q --detach "$work/source-$1" "$2" && from="$work/source-$1"
  fi
  (cd "$from" && go build -o "$work/gortex-$1" ./cmd/gortex) 2> "$work/build.log" || { tail -20 "$work/build.log"; exit 1; }
}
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
TITLES = ('a comment line', 'a new function')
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
            first = d.save(f, '\n'.join(text) + (f'\nfunc {MARK}{n}() {{}}\n' if title == TITLES[1] else ''))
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
    pairs = [(names[0], n) for n in names[1:]] + ([(names[1], names[2])] if len(names) > 2 else [])
    pairs = [(a, b) for a, b in pairs if a in data and b in data]
    for title in TITLES:
        for reference, name in pairs:
            for what, table in (('right links that are gone', lost), ('new wrong links', new_wrong)):
                a, b = table[reference, title], table[name, title]
                say(f'\n===== {title}: {what}: {reference} {len(a)}, {name} {len(b)}; only {reference} {dict(C(k[0] for k in a.keys() - b.keys()))}, only {name} {dict(C(k[0] for k in b.keys() - a.keys()))}')
                before = judge.places(data[reference]['before'])
                for k in sorted(b.keys() - a.keys())[:90]:
                    c, f, l, n = k
                    in_reference = 'right there before' if 'right' in good(before, k) else 'not right there before either'
                    say(f'   {c:16} {f.removeprefix("repo/")}:{l}  {judge.text(f, l)[:110]}\n        before {b[k][0]}\n        now {b[k][1]}\n        {reference}: {in_reference}')
        # the same places, whatever each version had before
        after = {name: judge.places(data[name][title][1], original) for name in data}
        for reference, name in pairs:
            for c in CLASSES:
                a = {k for k in after[reference] if k[0] == c and 'right' in good(after[reference], k)}
                b = {k for k in after[name] if k[0] == c and 'right' in good(after[name], k)}
                say(f'at the end of {title}, right {c}: {reference} {len(a)}, {name} {len(b)}; only {reference} {len(a - b)} ({sum(k[1] in clauses for k in a - b)} in saved files), only {name} {len(b - a)}')
    # the rows that the last version has and the one before it has not, and the other way round
    older, newer = names[-2:]
    if older in data and newer in data:
        for when in ('before', *TITLES):
            line = (lambda f, l: l) if when == 'before' else original
            rows = {}
            for name in (older, newer):
                found = data[name][when] if when == 'before' else data[name][when][1]
                rows[name] = {(a, b, k, f, line(f, l)): by for (a, b, k, f, l), by in found.items() if MARK not in a + b}
            for x, y in ((newer, older), (older, newer)):
                more = rows[x].keys() - rows[y].keys()
                calls = sorted(((f, l, a, b, k) for a, b, k, f, l in more if k in ('calls', 'references')), key=str)
                judged = {r: judge.verdict(r[3], r[0], r[1], r[4] == 'calls') for r in calls}
                say(f'\n===== {when}: rows only with {x}, not with {y}: {len(more)}', dict(C(r[2] for r in more).most_common(8)), '| calls and references by the type check:', dict(C(judged.values()).most_common()))
                for f, l, a, b, k in calls[:70]:
                    say(f'   {judged[f, l, a, b, k]:12} {k} {f.removeprefix("repo/")}:{l}  {judge.text(f, l)[:100]}\n        {a.split("::", 1)[-1]} -> {b.removeprefix("repo/")} ({rows[x][a, b, k, f, l] or "no origin"})')
                for a, b, k, f, l in sorted((r for r in more if r[2] in ('arg_of', 'value_flow', 'returns_to')), key=lambda r: (r[3], r[4], r[2]))[:40]:
                    say(f'   {k} {f.removeprefix("repo/")}:{l}  {a.split("::", 1)[-1]} -> {b.removeprefix("repo/")}')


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
cat > "$work/timing.py" <<'PY'
import pathlib
p = pathlib.Path('internal/resolver/resolve_guard_spool.go')
t = p.read_text()
old = '\tclaimed, stored := claimedRows(jobs), loadEdgeLiveness(store, guesses)\n'
assert t.count(old) == 1 and t.count('\t"sort"\n') == 1
new = '\tbegan := time.Now()\n' + old + """\ttook, shared, rows := time.Since(began), 0, len(stored.exact)
	for _, guess := range guesses {
		if claimed[graph.EdgeIdentityFor(guess)] || stored.holdsRow(guess) {
			shared++
		}
		if stored.exact == nil {
			rows += len(stored.candidates.Site(guess.From, guess.Line, guess.Kind))
		}
	}
	fmt.Fprintf(os.Stderr, "shared rows: %d links written, %d guesses, %d rows read, %d shared, %s\\n", len(jobs), len(guesses), rows, shared, took)
"""
p.write_text(t.replace(old, new).replace('\t"sort"\n', '\t"sort"\n\t"time"\n'))
PY
cat > "$work/fix.patch" <<'PATCH_END'
diff --git a/internal/indexer/shared_call_rows_test.go b/internal/indexer/shared_call_rows_test.go
new file mode 100644
index 000000000..641812a44
--- /dev/null
+++ b/internal/indexer/shared_call_rows_test.go
@@ -0,0 +1,97 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard1
+
+package indexer
+
+import (
+	"maps"
+	"path/filepath"
+	"slices"
+	"strings"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+)
+
+// A call by name only can be guessed to be the function that another call of the
+// same line names. Both links are one row then. The guess gets taken back, and
+// the other call keeps its link and its place as an argument: in a new index,
+// after a start and after a save.
+func TestTakingAGuessBackKeepsTheOtherCallOfTheLine(t *testing.T) {
+	const (
+		field = "package fields\n\ntype Field struct{}\n\nfunc Bool(key string, yes bool) Field { return Field{} }\n"
+		use   = `package sub
+
+import (
+	"log/slog"
+
+	"example.org/fields"
+)
+
+func Outer(attr slog.Attr) fields.Field {
+	return fields.Bool(attr.Key, attr.Value.Bool())
+}
+
+func Second(attr slog.Attr) bool {
+	return both(attr.Value.Bool(), fields.Bool(attr.Key, true))
+}
+
+func Alone(attr slog.Attr) bool {
+	return attr.Value.Bool()
+}
+
+func Passed(attr slog.Attr) {
+	take(fields.Bool(attr.Key, attr.Value.Bool()))
+}
+
+func take(field fields.Field) {}
+
+func both(yes bool, field fields.Field) bool { return yes }
+`
+		other = "package other\n\ntype Bool bool\n"
+		more  = "\nfunc more() {}\n"
+	)
+	files := map[string]string{
+		"app/go.mod":   "module example.org/fields\n\ngo 1.24\n",
+		"app/field.go": field, "app/sub/use.go": use, "app/other/other.go": other,
+	}
+	save := func(w *startWorkspace, name, content string) {
+		path := filepath.Join(w.repos[0].Path, filepath.FromSlash(name))
+		bumpMtime(t, path, content)
+		_, err := w.mi.IncrementalReindexRepo("app", []string{path})
+		require.NoError(t, err)
+	}
+	calls := func(w *startWorkspace) []string {
+		return slices.DeleteFunc(w.links(), func(link string) bool {
+			return !strings.Contains(link, " -calls-> ") && !strings.Contains(link, "::take#param:field ")
+		})
+	}
+	for name, tc := range map[string]struct {
+		edited string
+		again  func(w *startWorkspace, content string)
+	}{
+		"upgrade":              {"", func(w *startWorkspace, _ string) { w.upgrade() }},
+		"start":                {"app/sub/use.go", func(w *startWorkspace, content string) { w.restart("app/sub/use.go", content, nil) }},
+		"save of the calls":    {"app/sub/use.go", func(w *startWorkspace, content string) { save(w, "sub/use.go", content) }},
+		"save of the function": {"app/field.go", func(w *startWorkspace, content string) { save(w, "field.go", content) }},
+		"save of the name":     {"app/other/other.go", func(w *startWorkspace, content string) { save(w, "other/other.go", content) }},
+	} {
+		t.Run(name, func(t *testing.T) {
+			changed := maps.Clone(files)
+			if tc.edited != "" {
+				changed[tc.edited] += more
+			}
+			fresh := calls(newStartWorkspace(t, changed))
+			requireCall := func(want string) {
+				require.True(t, slices.Contains(fresh, want), "no %q in:\n%s", want, strings.Join(fresh, "\n"))
+			}
+			requireCall("app/sub/use.go::Outer -calls-> app/field.go::Bool @app/sub/use.go:10")
+			requireCall("app/sub/use.go::Second -calls-> app/field.go::Bool @app/sub/use.go:14")
+			requireCall("app/sub/use.go::Alone -calls-> unresolved::*.Bool @app/sub/use.go:18")
+			requireCall("app/sub/use.go::Passed -calls-> app/field.go::Bool @app/sub/use.go:22")
+			require.Contains(t, strings.Join(fresh, "\n"), " -arg_of-> app/sub/use.go::take#param:field @app/sub/use.go:22")
+			w := newStartWorkspace(t, files)
+			tc.again(w, changed[tc.edited])
+			require.Equal(t, fresh, calls(w))
+		})
+	}
+}
diff --git a/internal/indexer/start_argument_links_test.go b/internal/indexer/start_argument_links_test.go
index 2825b18cf..82a63d904 100644
--- a/internal/indexer/start_argument_links_test.go
+++ b/internal/indexer/start_argument_links_test.go
@@ -78,17 +78,46 @@ func (w *startWorkspace) open() {
 // restart stops, writes one file and starts again, which parses and resolves
 // that file only. ready runs when the first answers are possible.
 func (w *startWorkspace) restart(name, content string, ready func()) {
+	w.t.Helper()
+	changed, rel, _ := strings.Cut(name, "/")
+	at := slices.IndexFunc(w.repos, func(repo config.RepoEntry) bool { return repo.Name == changed })
+	plans := w.startAgain(func() {
+		bumpMtime(w.t, filepath.Join(w.repos[at].Path, filepath.FromSlash(rel)), content)
+	}, ready)
+	require.Equal(w.t, []string{changed}, slices.Collect(maps.Keys(plans)))
+	require.Equal(w.t, []string{name}, plans[changed].Files)
+}
+
+// upgrade stops and starts again as if an older version had parsed the Go files,
+// so the start parses all of them.
+func (w *startWorkspace) upgrade() {
+	w.t.Helper()
+	plans := w.startAgain(func() {
+		store := w.store.(*store_sqlite.Store)
+		for _, repo := range w.repos {
+			state, found, err := store.GetRepoIndexState(repo.Name)
+			require.NoError(w.t, err)
+			require.True(w.t, found)
+			state.ExtractorVersions = snapshotJSON(w.t, map[string]int{"go": 1})
+			require.NoError(w.t, store.SetRepoIndexState(state))
+		}
+	}, nil)
+	require.Len(w.t, plans, len(w.repos))
+}
+
+// startAgain stops, calls between and starts again. It returns what the start
+// parsed in each repository.
+func (w *startWorkspace) startAgain(between, ready func()) map[string]DerivedInvalidationPlan {
 	w.t.Helper()
 	mtimes := make(map[string]map[string]int64)
 	for _, repo := range w.repos {
 		mtimes[repo.Name] = w.mi.FileMtimes(repo.Name)
 	}
 	require.NoError(w.t, w.mi.Close(context.Background()))
-	changed, rel, _ := strings.Cut(name, "/")
-	at := slices.IndexFunc(w.repos, func(repo config.RepoEntry) bool { return repo.Name == changed })
-	bumpMtime(w.t, filepath.Join(w.repos[at].Path, filepath.FromSlash(rel)), content)
+	between()
 	w.open()
 	w.mi.BeginParallelBatch()
+	var files []string
 	plans := make(map[string]DerivedInvalidationPlan)
 	require.NoError(w.t, w.mi.RunRepositoryTopologyBatch(w.t.Context(), func(ctx context.Context) error {
 		for _, repo := range w.repos {
@@ -99,21 +128,21 @@ func (w *startWorkspace) restart(name, content string, ready func()) {
 			if result != nil && result.StaleFileCount > 0 {
 				require.False(w.t, result.FullRetrack)
 				plans[repo.Name] = result.DerivedInvalidation
+				files = append(files, result.DerivedInvalidation.Files...)
 			}
 		}
 		return nil
 	}))
-	require.Equal(w.t, []string{changed}, slices.Collect(maps.Keys(plans)))
-	require.Equal(w.t, []string{name}, plans[changed].Files)
-	err := w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+	err := w.mi.RunPreEnrichResolveFiles(w.t.Context(), files, ready)
 	if errors.Is(err, resolver.ErrReindexWriteRefused) {
 		w.repeats++
-		err = w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+		err = w.mi.RunPreEnrichResolveFiles(w.t.Context(), files, ready)
 	}
 	require.NoError(w.t, err)
 	require.True(w.t, w.mi.RunDeferredPassesAllResult(w.t.Context()).CrossRepoComplete)
 	w.mi.ResetBatch()
 	w.mi.RunIncrementalDerivedPasses(w.t.Context(), plans)
+	return plans
 }
 
 // links are the calls with the ways their arguments and results take.
diff --git a/internal/resolver/resolve_guard_spool.go b/internal/resolver/resolve_guard_spool.go
index eebffd82c..ac59285f6 100644
--- a/internal/resolver/resolve_guard_spool.go
+++ b/internal/resolver/resolve_guard_spool.go
@@ -7,6 +7,7 @@ import (
 	"fmt"
 	"io"
 	"os"
+	"slices"
 	"sort"
 
 	"github.com/zzet/gortex/internal/graph"
@@ -69,10 +70,11 @@ func (s *resolveGuardSpool) close() {
 }
 
 func (s *resolveGuardSpool) appendJobs(groups [][]reindexJob) error {
+	claimed := claimedRows(groups...)
 	for i := range groups {
 		for j := range groups[i] {
 			job := &groups[i][j]
-			if job.edge == nil || !guardCandidateJob(job) {
+			if job.edge == nil || !guardCandidateJob(job) || claimed[graph.EdgeIdentityFor(job.edge)] {
 				continue
 			}
 			payload := spoolSnapshotPersistedEdge(job.edge)
@@ -147,6 +149,63 @@ func guardCandidateJob(job *reindexJob) bool {
 	return origin == graph.OriginTextMatched || origin == graph.OriginASTInferred
 }
 
+// Two calls of one name on one line share a row when the guess for the inner one
+// is the function that the outer one names:
+//
+//	return zap.Bool(attr.Key, attr.Value.Bool())
+//
+// Taking that guess back would take the link of the outer call with it. So the
+// guard judges a guess only if no other link holds its row, and guesses are
+// written last: the store keeps the first link of a row, with its origin.
+
+// claimedRows are the rows of the calls in groups that the guard does not judge.
+func claimedRows(groups ...[]reindexJob) map[graph.EdgeIdentity]bool {
+	rows := make(map[graph.EdgeIdentity]bool)
+	for _, jobs := range groups {
+		for i := range jobs {
+			job := &jobs[i]
+			if job.edge != nil && isCallLikeEdge(job.kind) && (job.restubRoundTrip || !guardCandidateJob(job)) {
+				rows[graph.EdgeIdentityFor(job.edge)] = true
+			}
+		}
+	}
+	return rows
+}
+
+// withoutSharedRows drops the guesses from jobs whose row is another link's: one
+// of jobs, or one that is stored already. It runs before jobs are written.
+func withoutSharedRows(store graph.Store, jobs []reindexJob) []reindexJob {
+	var guesses []*graph.Edge
+	for i := range jobs {
+		if guardCandidateJob(&jobs[i]) {
+			guesses = append(guesses, jobs[i].edge)
+		}
+	}
+	if len(guesses) == 0 {
+		return jobs
+	}
+	claimed, stored := claimedRows(jobs), loadEdgeLiveness(store, guesses)
+	return slices.DeleteFunc(jobs, func(job reindexJob) bool {
+		return guardCandidateJob(&job) && (claimed[graph.EdgeIdentityFor(job.edge)] || stored.holdsRow(job.edge))
+	})
+}
+
+// guessesLast moves the calls that are bound by a name only behind the rest.
+func guessesLast(batch []graph.EdgeReindex) {
+	var guesses []graph.EdgeReindex
+	rest := batch[:0]
+	for _, move := range batch {
+		if move.Edge != nil && guardCandidateJob(&reindexJob{
+			kind: move.Edge.Kind, oldTo: move.OldTo, confidence: move.Edge.Confidence, origin: move.Edge.Origin,
+		}) {
+			guesses = append(guesses, move)
+		} else {
+			rest = append(rest, move)
+		}
+	}
+	copy(batch[len(rest):], guesses)
+}
+
 func (s *resolveGuardSpool) beginRead() error {
 	if s.file == nil {
 		return nil
diff --git a/internal/resolver/resolve_job_liveness.go b/internal/resolver/resolve_job_liveness.go
index 0f6530020..de7c25fbb 100644
--- a/internal/resolver/resolve_job_liveness.go
+++ b/internal/resolver/resolve_job_liveness.go
@@ -6,6 +6,7 @@ import (
 	"encoding/json"
 	"math"
 	"reflect"
+	"slices"
 	"sort"
 
 	"github.com/zzet/gortex/internal/graph"
@@ -355,6 +356,17 @@ func (l resolveJobLiveness) containsEdge(edge *graph.Edge) bool {
 	return false
 }
 
+// holdsRow reports whether a link is stored in the row that edge resolved to.
+func (l resolveJobLiveness) holdsRow(edge *graph.Edge) bool {
+	row := graph.EdgeIdentityFor(edge)
+	if l.exact != nil {
+		return l.exact[row] != nil
+	}
+	return slices.ContainsFunc(l.candidates.Site(edge.From, edge.Line, edge.Kind), func(stored *graph.Edge) bool {
+		return stored != nil && graph.EdgeIdentityFor(stored) == row
+	})
+}
+
 func (l resolveJobLiveness) contains(job reindexJob) bool {
 	snapshot := job.preResolution
 	if !snapshot.valid {
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index cc77eabca..c1fa32162 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -2394,6 +2394,7 @@ func (r *Resolver) ResolveAllContext(ctx context.Context) (retStats *ResolveStat
 				perWorkerJobs[i] = kept
 			}
 			if len(reindexBatch) > 0 {
+				guessesLast(reindexBatch)
 				storeStart := time.Now()
 				applied := total.applyReindexesWithWindow(r.graph, reindexBatch, r.passReindexMaxWait)
 				applyStoreElapsed += time.Since(storeStart)
@@ -4931,6 +4932,8 @@ func (r *Resolver) applyIncrementalReindexesLocked(
 ) {
 	legs := r.applyLegs
 	if len(reindexBatch) > 0 {
+		jobs = withoutSharedRows(r.graph, jobs)
+		guessesLast(reindexBatch)
 		applied := stats.applyReindexesWithWindow(r.graph, reindexBatch, r.passReindexMaxWait)
 		legs.lap("reindex")
 		recordRefusedRebindFiles := func() {
diff --git a/internal/resolver/shared_call_rows_test.go b/internal/resolver/shared_call_rows_test.go
new file mode 100644
index 000000000..25d3ad035
--- /dev/null
+++ b/internal/resolver/shared_call_rows_test.go
@@ -0,0 +1,102 @@
+package resolver
+
+import (
+	"maps"
+	"testing"
+
+	"github.com/stretchr/testify/assert"
+	"github.com/stretchr/testify/require"
+
+	"github.com/zzet/gortex/internal/graph"
+)
+
+// Two calls of one line share a row when the guess for one is the function that
+// the other names. The guard takes such a guess back only from a row of its own,
+// whichever of the two is written first. The row keeps the origin of the other
+// call: answers hide a link that rests on a name only.
+func TestGuardLeavesARowThatAnotherCallHolds(t *testing.T) {
+	const (
+		caller = "pkg/a/a.go::Caller"
+		target = "pkg/b/b.go::Target"
+	)
+	call := func(to string, line int) *graph.Edge {
+		return &graph.Edge{From: caller, To: to, Kind: graph.EdgeCalls, FilePath: "pkg/a/a.go", Line: line}
+	}
+	guess := func() *graph.Edge { return call("unresolved::Target", 5) }
+	member := func() *graph.Edge { return call("unresolved::*.Target", 5) }
+	named := func() *graph.Edge { return call("unresolved::extern::example.org/pkg/b::Target", 5) }
+	checked := func() *graph.Edge {
+		edge := call(target, 5)
+		edge.Origin, edge.Confidence = graph.OriginASTResolved, 0.9
+		return edge
+	}
+	own := func(edge *graph.Edge) *graph.Edge {
+		copied := *edge
+		copied.Meta = maps.Clone(edge.Meta)
+		return &copied
+	}
+	all := func(r *Resolver) { r.ResolveAll() }
+	save := func(file string) func(r *Resolver) {
+		return func(r *Resolver) { r.ResolveFilesAndIncoming([]string{file}) }
+	}
+	for backend, open := range map[string]func(*testing.T) graph.Store{
+		"memory": func(*testing.T) graph.Store { return graph.New() },
+		"sqlite": openIdentitySQLite,
+	} {
+		for order, edges := range map[string][]*graph.Edge{
+			"named call first":           {named(), guess()},
+			"guess first":                {guess(), named()},
+			"guess of a member first":    {member(), named()},
+			"linked before":              {checked(), guess()},
+			"linked before, no origin":   {call(target, 5), member()},
+			"came back, then the guess":  {restubbedCall(caller, "pkg/a/a.go", 5, "Target", target, "", 0), member()},
+			"the guess, then came back":  {member(), restubbedCall(caller, "pkg/a/a.go", 5, "Target", target, "", 0)},
+			"two guesses":                {guess(), member()},
+			"guess in its row":           {guess()},
+			"guess of a member, its row": {member()},
+			"named in its row":           {named()},
+			"named on the next line":     {guess(), call("unresolved::extern::example.org/pkg/b::Target", 6)},
+		} {
+			for scope, resolve := range map[string]func(r *Resolver){
+				"whole": all, "caller saved": save("pkg/a/a.go"), "function saved": save("pkg/b/b.go"), "name declared elsewhere": save("pkg/d/d.go"),
+			} {
+				t.Run(backend+"/"+order+"/"+scope, func(t *testing.T) {
+					g := open(t)
+					guardFixture(t, g, own(edges[0]))
+					g.AddBatch([]*graph.Node{
+						{ID: "pkg/d/d.go", Kind: graph.KindFile, Name: "d.go", FilePath: "pkg/d/d.go", Language: "go"},
+						{ID: "pkg/d/d.go::Target", Kind: graph.KindType, Name: "Target", FilePath: "pkg/d/d.go", Language: "go"},
+					}, nil)
+					for _, edge := range edges[1:] {
+						g.AddBatch(nil, []*graph.Edge{own(edge)})
+					}
+					resolve(scopedResolver(t, g))
+					linked := map[int]*graph.Edge{}
+					for _, edge := range g.GetOutEdges(caller) {
+						if edge.Kind == graph.EdgeCalls && edge.To == target {
+							linked[edge.Line] = edge
+						}
+					}
+					switch order {
+					case "two guesses", "guess in its row", "guess of a member, its row":
+						assert.Empty(t, linked)
+					case "named in its row", "named call first", "guess first", "guess of a member first":
+						if scope != "whole" && scope != "caller saved" {
+							return // Such a save does not resolve the named call.
+						}
+						fallthrough
+					case "linked before", "linked before, no origin":
+						require.Contains(t, linked, 5)
+						assert.NotEqual(t, graph.OriginTextMatched, linked[5].Origin)
+					case "came back, then the guess", "the guess, then came back":
+						if scope == "function saved" {
+							require.Contains(t, linked, 5)
+						}
+					case "named on the next line":
+						assert.NotContains(t, linked, 5)
+					}
+				})
+			}
+		}
+	}
+}
diff --git a/internal/resolver/version.go b/internal/resolver/version.go
index 9432a8106..71bdbf711 100644
--- a/internal/resolver/version.go
+++ b/internal/resolver/version.go
@@ -94,6 +94,7 @@ import (
 // to a function of another package but through a dot import.
 // A Go link to one of several functions with the same name in the caller's
 // folder carries no origin, so answers show it instead of hiding it.
+// Taking a guessed call back keeps another call's link in the same row.
 const ResolutionSemanticsVersion = 27
 
 // resolverVersionDomain versions the ENCODING below, not the contract. Two
PATCH_END
go vet ./internal/calltypes && go build -o "$work/calltypes" ./internal/calltypes || exit 1
rm -rf internal/calltypes
files="$work/files"
git clone -q --depth 1 --branch "$version" "$address" "$files" 2> "$work/clone.log" || { tail -3 "$work/clone.log"; exit 1; }
rm -rf "$files/.git"
(cd "$files" && go mod download 2>&1 | tail -3)
cp -r "$files" "$work/checked"
"$work/calltypes" "$work/checked" "${folders[@]}" > "$work/types.json" 2> "$work/types.log" || failed+=("types")
echo "===== $project $version, $state: $(find "$files" -name '*.go' | wc -l) Go files, $(wc -l < "$work/types.json") lines from the type check"
sort "$work/types.log" | uniq -c | sort -rn | head -8
rm -rf "$work/checked"
python3 "$work/saves.py" choose "$files" "$work/types.json" "$number" "$wanted" > "$work/saved.txt" || exit 1
echo "saved files:" $(cat "$work/saved.txt")
names=(v0.64.14 current fixed) together=yes
case $project in prometheus | hugo) names=(current fixed) together= ;; esac  # large ones, one after the other
build v0.64.14 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
build current
git apply --index "$work/fix.patch" || exit 1
python3 "$work/timing.py" || exit 1
build fixed
if [ $state = upgrade ] && [ -n "$together" ]; then
  build v0.64.13 d98824b53741e18d11d42c16c88fe6358edbe447
fi
pids=() port=7701
for name in "${names[@]}"; do
  older=()
  if [ $state = upgrade ]; then
    older=("$work/gortex-v0.64.14")
    [ $name = v0.64.14 ] && older=("$work/gortex-v0.64.13")
  fi
  python3 "$work/saves.py" run "$files" "$work/run" "$work/saved.txt" $port "$name" "$work/gortex-$name" ${older[@]+"${older[@]}"} > "$work/$name.txt" 2>&1 &
  pids+=($!)
  port=$((port + 1))
  [ -n "$together" ] || wait $!
done
for n in "${!names[@]}"; do
  wait "${pids[$n]}" || failed+=("${names[$n]}")
done
free -m | head -3
for name in "${names[@]}"; do cat "$work/$name.txt"; done
python3 "$work/saves.py" compare "$files" "$work/run" "$work/types.json" "$work/saved.txt" "${names[@]}" 2>&1 || failed+=("compare")
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
