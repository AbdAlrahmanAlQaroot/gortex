#!/bin/bash
# Kotlin: several files declare a function of the same name, and a call contains only that name. Which tool still finds the call?
# Asked: find_usages, get_callers and search_text, with v0.64.14 and with the commit below this branch's own one,
# on a small example and on the sources of Koin 4.0.0. Compared with the lines that grep finds.
# Every version is asked after the first index, after a restart, and after a restart with one file changed while it was stopped.
set -uo pipefail
K=$HOME/k; mkdir -p $K/bin/new $K/bin/v0.64.14 $K/dl $K/src
fail() { echo "RESULT BAD $1"; exit 1; }
echo "PROCESSOR $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1), $(nproc) processors"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW $(git log -1 --format=%s "$NEW")"
go build -ldflags "-X main.version=0.64.15" -o $K/bin/new/gortex ./cmd/gortex/ 2>$K/build.txt || { tail -5 $K/build.txt; fail "the build failed"; }
for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $K/dl/$f "https://github.com/zzet/gortex/releases/download/v0.64.14/$f" || fail "no download"; done
(cd $K/dl && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum"
tar -xzf $K/dl/gortex_linux_amd64.tar.gz -C $K/dl && cp "$(find $K/dl -type f -name gortex | head -1)" $K/bin/v0.64.14/gortex || fail "no program in the file"

git init -q -b main $K/src/koin && git -C $K/src/koin fetch -q --depth 1 https://github.com/InsertKoinIO/koin refs/tags/4.0.0 && git -C $K/src/koin checkout -q -B main FETCH_HEAD || fail "no clone of koin"
E=$K/src/example; mkdir -p $E/lib $E/one $E/two $E/app; git init -q -b main $E
printf 'package lib\n\nclass Module {\n    fun single(make: () -> Any) {\n        make()\n    }\n}\n' > $E/lib/Module.kt
printf 'package lib\n\nclass Registry {\n    fun single(make: () -> Any) {\n        make()\n    }\n}\n' > $E/lib/Registry.kt
printf 'package one\n\nfun startThing(name: String) {\n    println(name)\n}\n' > $E/one/Start.kt
printf 'package two\n\nfun startThing(name: String) {\n    println(name)\n}\n' > $E/two/Start.kt
printf 'package app\n\nimport lib.Module\nimport one.startThing\n\nclass Service\n\nfun module(body: Module.() -> Unit) = Module().apply(body)\n\nfun buildModule() = module {\n    single { Service() }\n}\n\nfun launchApp() {\n    startThing("app")\n}\n' > $E/app/App.kt
git -C $E add . && git -C $E -c user.name=t -c user.email=t@example.invalid commit -q -m example
echo "koin $(git -C $K/src/koin rev-parse --short HEAD) $(git -C $K/src/koin ls-files | wc -l) files, $(git -C $K/src/koin ls-files '*.kt' | wc -l) of them Kotlin"

cat > $K/ask.py <<'END'
import json, os, pathlib, re, shutil, subprocess, sys, time
P = pathlib.Path
K = P(os.environ['HOME']) / 'k'
NAMES = {'example': ['single', 'startThing'], 'koin': ['single', 'get', 'startKoin', 'koinApplication']}
BAD = []


def say(*a):
    print(*a, flush=True)


def check(ok, what):
    say('RESULT', 'ok ' if ok else 'BAD', what)
    if not ok:
        BAD.append(what)


class Gortex:
    def __init__(self, version):
        self.v, self.home = version, K / ('h-' + version)
        shutil.rmtree(self.home, ignore_errors=True)
        (self.home / 'src').mkdir(parents=True)
        for n in NAMES:
            subprocess.run(['cp', '-a', str(K / 'src' / n), str(self.home / 'src' / n)], check=True)
        self.env = {'HOME': str(self.home), 'USER': 'user', 'LANG': 'C.UTF-8', 'TERM': 'dumb', 'SHELL': '/bin/bash', 'PATH': f'{K}/bin/{version}:/usr/bin:/bin'}

    def run(self, *a, cwd=None, timeout=300):
        with open(self.home / 'out', 'w+') as o, open(self.home / 'err', 'w+') as e:   # files, because a daemon could keep a pipe open
            rc = subprocess.run(['gortex', *a], cwd=cwd or self.home, env=self.env, executable=f'{K}/bin/{self.v}/gortex', stdin=subprocess.DEVNULL, stdout=o, stderr=e, timeout=timeout).returncode
            o.seek(0), e.seek(0)
            return rc, o.read(), e.read()

    def tool(self, repo, name, **args):
        rc, out, err = self.run('call', name, '--json', json.dumps(args), '--format', 'json', '--index', str(self.home / 'src' / repo), '--quiet', cwd=self.home / 'src' / repo)
        if rc or '"error_code"' in out[:400]:
            check(False, f'{self.v} {repo}: {name} {args} was refused: {(out + err)[:300]!r}')
            return {}
        return json.loads(out)

    def start(self):
        rc, out, err = self.run('daemon', 'start', '--detach')
        if rc:
            sys.exit(f'RESULT BAD {self.v}: the daemon did not start: {(out + err)[-400:]}')

    def track(self):
        for n in NAMES:
            for _ in range(180):
                rc, out, err = self.run('track', str(self.home / 'src' / n), timeout=900)
                if not rc:
                    break
                time.sleep(1)
            else:
                sys.exit(f'RESULT BAD {self.v}: {n} is not tracked: {(out + err)[-400:]}')

    def ready(self, label):
        since, begin = None, time.time()
        while time.time() - begin < 600:
            time.sleep(2)
            open_work = []

            def walk(o, path):
                if isinstance(o, dict):
                    for k, v in o.items():
                        if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'work_outstanding'):
                            open_work.append(f'{path}.{k}')
                        walk(v, f'{path}.{k}')
                elif isinstance(o, list):
                    for v in o:
                        walk(v, path)
            try:
                s = json.loads(self.run('daemon', 'status', '--format', 'json')[1])
                walk(s, 'status'), walk(json.loads(self.run('repos', '--json')[1]), 'repos')
                open_work += [k for k in ('ready', 'enrichment_complete') if not s.get(k)]
            except ValueError as x:
                open_work.append(str(x))
            since = None if open_work else since or time.time()
            if since and time.time() - since > 8:
                rows = {P(r['path']).name: r.get('files') for r in s.get('tracked_repos') or []}
                say(f'LISTED {self.v}, {label}:', rows, f'ready after {since - begin:.0f} s')
                check(all(rows.get(n) for n in NAMES), f'{self.v}, {label}: both repositories are listed with their files')
                return
        sys.exit(f'RESULT BAD {self.v}, {label}: not ready after 600 s: {open_work[:4]}')


def places(o, repo, out=None):
    """every (file, line) in an answer"""
    out = set() if out is None else out
    if isinstance(o, dict):
        f = next((o[k] for k in ('file_path', 'path', 'file') if isinstance(o.get(k), str)), None)
        l = next((o[k] for k in ('line', 'start_line') if isinstance(o.get(k), int)), None)
        if f and l:
            out.add((f[len(repo) + 1:] if f.startswith(repo + '/') else f, l))
        for v in o.values():
            places(v, repo, out)
    elif isinstance(o, list):
        for v in o:
            places(v, repo, out)
    return out


def calls(repo, name):
    """lines with a call that contains only the name: nothing with a dot in front, and not the declaration"""
    out, form = set(), re.compile(rf'(?<![\w.`]){name}\s*(<[^;=]*?>)?\s*[({{]')
    for f in subprocess.run(['git', 'ls-files', '*.kt'], cwd=repo, capture_output=True, text=True).stdout.splitlines():
        for i, t in enumerate((repo / f).read_text(errors='replace').splitlines(), 1):
            if form.search(t) and not re.search(rf'\bfun\b[^={{]*\b{name}\s*[(<]', t) and not t.lstrip().startswith(('*', '//', '/*')):
                out.add((f, i))
    return out


def look(g, label):
    say(f'\n######## {g.v}, {label}')
    sums = {}
    for repo, names in NAMES.items():
        for name in names:
            want = calls(g.home / 'src' / repo, name)
            found = json.dumps(g.tool(repo, 'search_symbols', query=name, limit=100))
            ids = sorted(set(re.findall(rf'"id":\s*"([^"]+\.kt::(?:[^"]*\.)?{name}(?:[#@_:][^"]*)?)"', found)))
            use, raw = {}, {}
            for i in ids:
                a, b = g.tool(repo, 'find_usages', id=i, limit=0, min_tier='text_matched'), g.tool(repo, 'get_callers', id=i, depth=1, limit=500, min_tier='text_matched')
                raw[i] = a, b
                use[i] = (places(a, repo) | places(b, repo)) & want
            linked = set().union(*use.values()) if use else set()
            all_text, usual = g.tool(repo, 'search_text', query=name, limit=1000), g.tool(repo, 'search_text', query=name)
            text = places(all_text, repo) & want
            most = max(use.items(), key=lambda x: len(x[1]), default=('-', ()))
            say(f'NUMBERS {g.v} | {label} | {repo} | {name}: {len(want)} calls with only the name; find_usages and get_callers list {len(linked)} of them, from {len(ids)} declarations in {len({i.split("::")[0] for i in ids})} files'
                f' (most: {len(most[1])} under {most[0]}); search_text finds {len(text)}, with its usual limit {len(places(usual, repo) & want)}; cut: {[k for k, v in all_text.items() if "trunc" in k and v]} usual {[k for k, v in usual.items() if "trunc" in k and v]}')
            if repo == 'example':
                for i in ids:
                    say('   ', i, 'usages:', json.dumps(raw[i][0])[:500], '| callers:', json.dumps(raw[i][1])[:500])
                say('    text:', json.dumps(all_text)[:600])
            left = sorted(want - text)[:5]
            if left:
                say('    not found by the text search:', left)
            sums[repo, name] = want, linked, text, ids
    return sums


todo = {}
for v in ('v0.64.14', 'new'):
    g = Gortex(v)
    say('\nversion:', g.run('version')[1].split('\n')[0])
    g.start(), g.track(), g.ready('first index')
    look(g, 'first index')
    g.run('daemon', 'stop'), time.sleep(3), g.start(), g.ready('restart')
    look(g, 'restart')
    g.run('daemon', 'stop'), time.sleep(3)
    for n, f in (('example', 'app/App.kt'), ('koin', None)):
        r = g.home / 'src' / n
        f = f or next(p for p in subprocess.run(['git', 'grep', '-l', 'single {', '--', '*.kt'], cwd=r, capture_output=True, text=True).stdout.splitlines())
        with open(r / f, 'a') as h:
            h.write('\n// changed while the daemon was stopped\n')
    g.start(), g.ready('restart after a change')
    todo[v] = look(g, 'restart after a change')
    if v == 'new':
        nothing = g.tool('example', 'search_text', query='singel')
        check(not places(nothing, 'example'), 'self-test: a text that is not there is not found')
    g.run('daemon', 'stop')

say('\n######## the statement')
for repo, names in NAMES.items():
    for name in names:
        want, linked, text, ids = todo['new'][repo, name]
        check(want and len(ids) > 1, f'{repo} {name}: there are calls ({len(want)}) and several declarations ({len(ids)})')
        check(text == want, f'{repo} {name}: search_text finds every call, {len(text)} of {len(want)}')
        say(f'INFO {repo} {name}: calls that find_usages and get_callers leave out: new {len(want - linked)} of {len(want)}, v0.64.14 {len(todo["v0.64.14"][repo, name][0] - todo["v0.64.14"][repo, name][1])} of {len(todo["v0.64.14"][repo, name][0])}')
say('RESULT', f'BAD {len(BAD)} checks failed' if BAD else 'all good')
sys.exit(bool(BAD))
END
python3 -I $K/ask.py
