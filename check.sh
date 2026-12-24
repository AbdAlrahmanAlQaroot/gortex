#!/bin/bash
# Kotlin: several files declare a function of the same name, and a call contains only that name (issue #2855).
# Does the upgrade from v0.64.14 to the commit below this branch's own one take callers away?
#
# Rule, written down before the data: if v0.64.14 has RIGHT links after a normal start, and the new version loses them after the
# upgrade, that is reported at once with the number. Otherwise the text of the issue is corrected.
# Right: the link leads to the file and the type (or package) that Kotlin itself would choose. Which overload it is does not count.
# For startKoin and koinApplication the script decides by package and import. For single and get a sample of 20 calls per name
# is judged by reading the source, before looking at the links; the sample is drawn with a fixed seed.
#
# Homes: T v0.64.14, added with "track" | A v0.64.14, started with an empty store | B v0.64.13, upgraded to v0.64.14
#        each of them upgraded to the new version | N the new version, started with an empty store
# States: after the first start, after a restart, after a restart with one changed file.
# Read from the store (links of kind "calls") and from find_usages and get_callers for every declaration of the name.
# On a small example and on the sources of Koin 4.0.0.
set -uo pipefail
K=$HOME/k; mkdir -p $K/bin/new $K/src
fail() { echo "RESULT BAD $1"; exit 1; }
echo "PROCESSOR $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1), $(nproc) processors"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW $(git log -1 --format=%s "$NEW")"
go build -ldflags "-X main.version=0.64.15" -o $K/bin/new/gortex ./cmd/gortex/ 2>$K/build.txt || { tail -5 $K/build.txt; fail "the build failed"; }
for v in v0.64.13 v0.64.14; do
  mkdir -p $K/dl/$v $K/bin/$v
  for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $K/dl/$v/$f "https://github.com/zzet/gortex/releases/download/$v/$f" || fail "no download of $v"; done
  (cd $K/dl/$v && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum of $v"
  tar -xzf $K/dl/$v/gortex_linux_amd64.tar.gz -C $K/dl/$v && cp "$(find $K/dl/$v -type f -name gortex | head -1)" $K/bin/$v/gortex || fail "no program in the file of $v"
done
git init -q -b main $K/src/koin && git -C $K/src/koin fetch -q --depth 1 https://github.com/InsertKoinIO/koin refs/tags/4.0.0 && git -C $K/src/koin checkout -q -B main FETCH_HEAD || fail "no clone of koin"
[ "$(git -C $K/src/koin rev-parse HEAD)" = 8525e1a6d912c973ba7514e11a713e486f77c0d0 ] || fail "another commit of koin"
E=$K/src/example; mkdir -p $E/lib $E/one $E/two $E/app; git init -q -b main $E
printf 'package lib\n\nclass Module {\n    fun single(make: () -> Any) {\n        make()\n    }\n}\n' > $E/lib/Module.kt
printf 'package lib\n\nclass Registry {\n    fun single(make: () -> Any) {\n        make()\n    }\n}\n' > $E/lib/Registry.kt
printf 'package one\n\nfun startKoin(name: String) {\n    println(name)\n}\n' > $E/one/Start.kt
printf 'package two\n\nfun startKoin(name: String) {\n    println(name)\n}\n' > $E/two/Start.kt
printf 'package app\n\nimport lib.Module\nimport one.startKoin\n\nclass Service\n\nfun module(body: Module.() -> Unit) = Module().apply(body)\n\nfun buildModule() = module {\n    single { Service() }\n}\n\nfun launchApp() {\n    startKoin("app")\n}\n' > $E/app/App.kt
git -C $E add . && git -C $E -c user.name=t -c user.email=t@example.invalid commit -q -m example

cat > $K/ask.py <<'END'
import collections, json, os, pathlib, random, re, shutil, sqlite3, subprocess, sys, time
P, Counter = pathlib.Path, collections.Counter
K = P(os.environ['HOME']) / 'k'
SRC = K / 'src'
SEED = 20261224
NAMES = {'example': ['single', 'startKoin'], 'koin': ['single', 'get', 'startKoin', 'koinApplication']}
FILES = {'example': 5, 'koin': 600}
BAD = []


def say(*a):
    print(*a, flush=True)


def check(ok, what):
    say('RESULT', 'ok ' if ok else 'BAD', what)
    if not ok:
        BAD.append(what)
    return ok


def git(repo, *a):
    return subprocess.run(['git', *a], cwd=SRC / repo, capture_output=True, text=True, check=True).stdout


TEXT = {r: {f: (SRC / r / f).read_text(errors='replace').splitlines() for f in git(r, 'ls-files', '*.kt').splitlines()} for r in NAMES}
PACKAGE = {r: {f: next((m[1] for t in x if (m := re.match(r'\s*package\s+([\w.`]+)', t))), '') for f, x in TEXT[r].items()} for r in NAMES}


def calls(repo, name):
    """lines with a call that contains only the name: nothing with a dot in front, no declaration, no comment, no "get()" of a property"""
    out, form = set(), re.compile(rf'(?<![\w.`:?]){name}\s*(<[^;=]*?>)?\s*[({{]')
    for f, x in TEXT[repo].items():
        for i, t in enumerate(x, 1):
            t = re.sub(r'(?<!:)//.*', '', t)   # nor a call in a comment behind the code
            if not form.search(t) or re.search(rf'\bfun\b[^={{]*\b{name}\s*[(<]', t) or t.lstrip().startswith(('*', '//', '/*', 'import ')):
                continue
            if name == 'get' and re.search(r'\bget\(\)\s*(=|\{|:)', t):
                continue
            out.add((f, i))
    return out


WANT = {(r, n): calls(r, n) for r in NAMES for n in NAMES[r]}


def wanted(repo, name, f):
    """the package that Kotlin takes a top-level function from, by the file's imports; None if they do not say it"""
    x = [t.strip() for t in TEXT[repo][f] if t.startswith('import ')]
    full = [t[7:].split(' as ')[0].strip() for t in x]
    got = [t.rsplit('.', 1)[0] for t in full if t.endswith('.' + name)]
    if got:
        return got[0]
    here = {PACKAGE[repo][g] for g, y in TEXT[repo].items() if any(re.match(rf'(\w+ )*fun\b[^={{(]*\b{name}\s*\(', t) for t in y)}
    if PACKAGE[repo][f] in here:
        return PACKAGE[repo][f]
    star = [t[:-2] for t in full if t.endswith('.*') and t[:-2] in here]
    return star[0] if len(star) == 1 else None


class Gortex:
    """one home folder; the version of the program in it can change"""
    def __init__(self):
        self.home = K / 'home'

    def new(self):
        subprocess.run(['rm', '-rf', str(self.home)], check=True)
        (self.home / 'src').mkdir(parents=True)
        for n in NAMES:
            subprocess.run(['cp', '-a', str(SRC / n), str(self.home / 'src' / n)], check=True)

    def use(self, version):
        self.v = version
        self.env = {'HOME': str(self.home), 'USER': 'user', 'LANG': 'C.UTF-8', 'TERM': 'dumb', 'SHELL': '/bin/bash', 'PATH': f'{K}/bin/{version}:/usr/bin:/bin'}

    def keep(self, name):
        subprocess.run(['rm', '-rf', str(K / name)], check=True)
        subprocess.run(['cp', '-a', str(self.home), str(K / name)], check=True)

    def back(self, name):
        subprocess.run(['rm', '-rf', str(self.home)], check=True)
        subprocess.run(['cp', '-a', str(K / name), str(self.home)], check=True)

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
        rc, out, err = self.run('daemon', 'start', '--detach', timeout=900)
        if rc:
            sys.exit(f'RESULT BAD {self.v}: the daemon did not start: {(out + err)[-400:]}')

    def stop(self):
        self.run('daemon', 'stop')
        time.sleep(3)

    def track(self):
        for n in NAMES:
            for _ in range(180):
                rc, out, err = self.run('track', str(self.home / 'src' / n), timeout=900)
                if not rc:
                    break
                time.sleep(1)
            else:
                sys.exit(f'RESULT BAD {self.v}: {n} is not tracked: {(out + err)[-400:]}')

    def change(self):
        """one changed file per repository, at its end, so that no call moves"""
        for n, f in (('example', 'app/App.kt'), ('koin', next(f for f, x in TEXT['koin'].items() if any('single {' in t for t in x)))):
            with open(self.home / 'src' / n / f, 'a') as h:
                h.write('\n// changed while the daemon was stopped\n')

    def ready(self, label):
        since, begin, rows = None, time.time(), {}
        while time.time() - begin < 600:
            time.sleep(2)
            open_work = []

            def walk(o, path):
                if isinstance(o, dict):
                    for k, v in o.items():
                        if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'work_outstanding'):
                            open_work.append(f'{path}.{k}={json.dumps(v)[:90]}')
                        walk(v, f'{path}.{k}')
                elif isinstance(o, list):
                    for v in o:
                        walk(v, path)
            try:
                s = json.loads(self.run('daemon', 'status', '--format', 'json')[1])
                walk(s, 'status'), walk(json.loads(self.run('repos', '--json')[1]), 'repos')
                open_work += [k for k in ('ready', 'enrichment_complete') if not s.get(k)]
                rows = {P(r['path']).name: r.get('files') or 0 for r in s.get('tracked_repos') or []}
                open_work += [f'{n} has {rows.get(n)} files' for n, k in FILES.items() if rows.get(n, 0) < k]
            except ValueError as x:
                open_work.append(str(x))
            since = None if open_work else since or time.time()
            if since and time.time() - since > 8:
                say(f'LISTED {label}:', rows, f'ready after {since - begin:.0f} s')
                return
        sys.exit(f'RESULT BAD {label}: not ready after 600 s: {open_work[:4]}')

    def store(self):
        c = sqlite3.connect(f'file:{self.home}/.gortex/store/store.sqlite?mode=ro', uri=True, timeout=60)
        for n, key in (('gortex_path_exact', str), ('gortex_path_folded', str.lower)):
            c.create_collation(n, lambda a, b, key=key: (key(a) > key(b)) - (key(a) < key(b)))
        return c

    def read(self, repo, name):
        """declarations {id: (file, line, kind)} and links {(file, line) of a call: {(declaration, origin)}}, from the main copy in the store"""
        c, cut = self.store(), lambda f: f[len(repo) + 1:] if f.startswith(repo + '/') else f
        try:
            e, n = (f'AND {x}.view_gen = 0' if 'view_gen' in [r[1] for r in c.execute(f'PRAGMA table_xinfo({t})')] else '' for x, t in (('e', 'edges'), ('n', 'nodes')))
            decl = {i: (cut(f), l, d) for i, f, l, d in c.execute(f"SELECT n.id, n.file_path, n.start_line, n.kind FROM nodes n WHERE n.name = ? {n} AND n.id LIKE ? AND n.kind IN ('function', 'method')", (name, repo + '/%'))}
            links = collections.defaultdict(set)
            for f, l, to, org in c.execute(f"SELECT e.file_path, e.line, e.to_id, e.origin FROM edges e JOIN nodes n ON n.id = e.to_id {n} WHERE e.kind = 'calls' {e} AND n.name = ? AND e.to_id LIKE ?", (name, repo + '/%')):
                links[cut(f), l].add((to, org or '-'))
            return decl, links
        finally:
            c.close()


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


def cuts(o):
    return sorted(k for k, v in o.items() if v and 'trunc' in k)


ALL = {}   # {(home, state, repo, name): {call: {(file, line, kind, origin)}}}


def look(g, home, state):
    g.ready(f'{home} | {g.v} | {state}')
    for repo, names in NAMES.items():
        for name in names:
            want = WANT[repo, name]
            decl, links = g.read(repo, name)
            got = {p: {(*decl.get(t, ('?', 0, '?')), o) for t, o in links[p]} for p in want if p in links}
            ALL[home, state, repo, name] = got
            listed, usual, cut, cut_usual = set(), set(), Counter(), Counter()
            for i in decl:
                for tool, more in (('find_usages', {'limit': 0}), ('get_callers', {'depth': 1, 'limit': 5000})):
                    o = g.tool(repo, tool, id=i, min_tier='text_matched', max_bytes=0, **more)
                    listed |= places(o, repo) & want
                    cut.update(cuts(o))
                    o = g.tool(repo, tool, id=i, **({'depth': 1} if tool == 'get_callers' else {}))
                    usual |= places(o, repo) & want
                    cut_usual.update(cuts(o))
            by_import = Counter()
            for (f, l), t in got.items():
                p = wanted(repo, name, f) if name in ('startKoin', 'koinApplication') else None
                by_import['right' if p and any(PACKAGE[repo].get(d[0]) == p for d in t) else 'wrong' if p else 'not decided'] += 1
            to = Counter((d[0], d[1]) for t in got.values() for d in t)
            say(f'NUMBERS {home} | {g.v} | {state} | {repo} | {name}: calls {len(want)}, linked {len(got)}, by import {dict(by_import)}, declarations {len(decl)} in {len({d[0] for d in decl.values()})} files, '
                f'listed for all of them {len(listed)} (cut: {dict(cut)}), with the usual settings {len(usual)} (cut: {dict(cut_usual)}), origins {dict(Counter(d[3] for t in got.values() for d in t))}')
            for (f, l), n in to.most_common(5):
                say(f'        {n} lead to {f}:{l}')
            if repo == 'koin' and len(listed) < len(got):
                say(f'        in the store, but in no list: {len(set(got) - listed)}, for example {sorted(set(got) - listed)[:3]}')


def three(g, home):
    look(g, home, 'first start')
    g.stop(), g.start()
    look(g, home, 'restart')
    g.stop(), g.change(), g.start()
    look(g, home, 'restart, one file changed')
    g.stop()


def context(repo, p, before=14, after=2):
    f, l = p
    x = TEXT[repo][f]
    say(f'  SAMPLE {f}:{l} package {PACKAGE[repo][f]} imports {[t[7:].strip() for t in x if t.startswith("import ") and re.search(r"koin", t)][:14]}')
    for i in range(max(1, l - before), min(len(x), l + after) + 1):
        say(f'    {">" if i == l else " "} {i}: {x[i - 1][:150]}')


say('######## THE SAMPLE: 20 calls per name, seed', SEED, '- to be judged before the links are read')
SAMPLE = {}
for name in NAMES['koin']:
    SAMPLE[name] = sorted(random.Random(f'{SEED} {name}').sample(sorted(WANT['koin', name]), 20))
    say(f'\n#### {name}: {len(WANT["koin", name])} calls')
    for p in SAMPLE[name]:
        context('koin', p)

say('\n######## THE LINKS')
g = Gortex()
g.new(), g.use('v0.64.14'), g.start(), g.track()
three(g, 'T'), g.keep('T')
g.new(), g.start(), g.track(), g.ready('before the store is removed'), g.stop()
shutil.rmtree(g.home / '.gortex' / 'store'), g.start()
three(g, 'A'), g.keep('A')
g.new(), g.use('v0.64.13'), g.start(), g.track(), g.ready('v0.64.13'), g.stop()
g.use('v0.64.14'), g.start()
three(g, 'B'), g.keep('B')
g.use('new')
for h in 'TAB':
    g.back(h), g.start()
    three(g, h + ' upgraded')
g.new(), g.start(), g.track(), g.ready('before the store is removed'), g.stop()
shutil.rmtree(g.home / '.gortex' / 'store'), g.start()
three(g, 'N')

say('\n######## THE LINKS OF THE SAMPLE: calls with a link in any state')
STATES = ('first start', 'restart', 'restart, one file changed')
for name in NAMES['koin']:
    say(f'\n#### {name}')
    for p in SAMPLE[name]:
        say(f'  {p[0]}:{p[1]}', ' | '.join(f'{h}{i}: ' + (' + '.join(f'{d[0].rsplit("/", 1)[-1]}:{d[1]}' for d in sorted(ALL[h, s, 'koin', name].get(p, ()))) or '-') for h in ('T', 'A', 'B', 'T upgraded', 'A upgraded', 'B upgraded', 'N') for i, s in enumerate(STATES, 1)))

say('\n######## WHAT THE UPGRADE CHANGES: links of the last v0.64.14 state against every state after the upgrade')
for h in 'TAB':
    for repo, names in NAMES.items():
        for name in names:
            old = ALL[h, STATES[2], repo, name]
            for s in STATES:
                new = ALL[h + ' upgraded', s, repo, name]
                lost, other = [p for p in old if p not in new], [p for p in old if p in new and {d[:2] for d in old[p]} != {d[:2] for d in new[p]}]
                right = None
                if name in ('startKoin', 'koinApplication'):
                    right = sum(1 for p in lost if (w := wanted(repo, name, p[0])) and any(PACKAGE[repo].get(d[0]) == w for d in old[p]))
                say(f'LOST {h} | {s} | {repo} | {name}: before {len(old)}, after {len(new)}, lost {len(lost)}' + (f' (right by import: {right})' if right is not None else '') + f', other target {len(other)}, new {len([p for p in new if p not in old])};',
                    'the lost ones led to', Counter(f'{d[0]}:{d[1]}' for p in lost for d in old[p]).most_common(4))
            if repo == 'koin' and (lost := sorted(p for p in old if p not in ALL[h + ' upgraded', STATES[0], repo, name])):
                say(f'  a sample of the lost links, {name}:')
                for p in random.Random(f'{SEED} lost {name}').sample(lost, min(20, len(lost))):
                    say('  LED TO', sorted(f'{d[0]}:{d[1]}' for d in old[p]))
                    context('koin', p, before=6, after=0)

say()
check(all(ALL['A', s, 'example', n] and ALL['N', s, 'example', n] for s in STATES for n in NAMES['example']), 'self-test: the links of the small example are found in the store, with both versions')
check(not calls('koin', 'singel'), 'self-test: a name that is not there has no calls')
check(all(len(WANT['koin', n]) >= 20 for n in NAMES['koin']), 'every name has at least 20 calls')
say('RESULT', f'BAD {len(BAD)} checks failed' if BAD else 'all good', '(the finding is in NUMBERS and LOST, not in this line)')
sys.exit(bool(BAD))
END
python3 -I $K/ask.py
