#!/bin/bash
# Three small changes: "gortex repos set-primary", the warning about a primary checkout off the default branch, and the message of
# "gortex track --name" for a path that is already configured: their tests with and without the change, all tests of the package, vet and lint.
set -uo pipefail
base=deef81d90386b89859f44a497f766c47c3ffe0b2 first=19d115a0c08c8fc182461dbf6b210075ec60de0a second=5814fe64a9513e0b41dc78a2aa8125e7a16128a4 third=24267a66a5e3b5c94dfcb2e792fc2a312893f503
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
file=cmd/gortex/checkouts_cmd.go bad=()
step() { echo; echo "== $(date '+%T') $*"; }
use() { git show "$1:$file" > "$file"; }
one() { go test "${race[@]}" -count=1 -v -run "$1" ./cmd/gortex/ 2>&1 | grep -vE '^=== (RUN|PAUSE|CONT)' | tail -60; return "${PIPESTATUS[0]}"; }
path='^TestReposSetPrimary'
warning='^TestRenderFamiliesWarnsWhenThePrimaryIsOffTheDefaultBranch$|^TestRunTrackWarnsWhenTheFamilyPrimaryIsOffTheDefaultBranch$'
[ -z "$(git diff --name-only "$third" HEAD -- cmd internal docs)" ] || { echo "RESULT FAIL, this is not the third commit"; exit 1; }

step "all changes"
one "$path|$warning" && echo "OK with both" || bad+=("tests with both changes")
step "only the first change: its own test passes, the test of the warning fails"
use $first
one "$path" && echo "OK first alone" || bad+=("the first change alone")
one "$warning"; rc=$?; [ $rc = 1 ] && echo "OK the test of the warning fails without it" || bad+=("the test of the warning does not fail without the change, code $rc")
step "without both: the test of set-primary cannot pass"
use $base
one '^TestReposSetPrimaryByPathWorksFromAnyDirectory$'; rc=$?; [ $rc = 1 ] && echo "OK the test of set-primary fails without it" || bad+=("the test of set-primary does not fail without the change, code $rc")
git checkout -q -- "$file"; git diff --quiet || bad+=("files are changed")

step "the message of track --name: its three tests, and the tests around it"
named='^TestRunTrackConfiguredNameChangeIsRefused$|^TestControllerTrackConfiguredNameChangeIsRefused$|^TestTrackRepositoryConfiguredNameChangeIsRefused$'
names() { go test "${race[@]}" -count=1 -v -run "$named" ./cmd/gortex/ ./internal/mcp/ > names.txt 2>&1; rc=$?; grep -E '^(--- |ok|FAIL|panic)|Error:|does not contain' names.txt | head -40; return $rc; }
names && [ "$(grep -c '^--- PASS' names.txt)" = 3 ] && echo "OK the three tests of the message" || bad+=("the tests of the message")
for f in cmd/gortex/track.go internal/indexer/track_preflight.go; do git show "$second:$f" > "$f"; done
names; [ "$(grep -c '^--- FAIL' names.txt)" = 3 ] && echo "OK all three fail without the change" || bad+=("the tests of the message do not fail without the change")
git checkout -q -- cmd internal; git diff --quiet || bad+=("files are changed after the message")
go test "${race[@]}" -count=1 -timeout 30m -run 'Track|Prefix|Naming|Configured' ./internal/indexer/ ./internal/mcp/ > around.txt 2>&1 && echo "OK the tests around it" || bad+=("the tests around the message"); grep -E '^(ok|FAIL|panic)|^\s*--- FAIL' around.txt | head -30

step "gofmt, vet, lint"
[ -z "$(gofmt -l cmd/gortex internal/indexer internal/mcp)" ] || bad+=(gofmt)
go vet ./cmd/gortex/... ./internal/indexer/ ./internal/mcp/ && echo "OK vet" || bad+=(vet)
go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=25m ./cmd/gortex/... ./internal/indexer/ ./internal/mcp/ && echo "OK lint" || bad+=(lint)

step "the printed commands"
export UPW=$PWD/../printed UP_GOBIN; mkdir -p "$UPW/bin/new"; UPW=$(cd "$UPW" && pwd); UP_GOBIN=$(dirname "$(command -v go)")
CGO_ENABLED=1 go build -o "$UPW/bin/new/gortex" ./cmd/gortex/ || bad+=(build)
cat > "$UPW/p.py" <<'END_OF_PRINTED'
"""runs the commands of the warning about the primary checkout exactly as they are printed; one PRINTED line per situation, and a RESULT line"""
import collections, json, os, pathlib, queue, re, shlex, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
V = sys.argv[1]
W = P(os.environ['UPW'])
D = W / f'run-{V}'
HOME, REPO, TWIN = D / 'home', D / 'repos/demo', D / 'other/demo'
CONF, STORE, CACHE = HOME / '.gortex/config.yaml', HOME / '.gortex/store/store.sqlite', HOME / '.gortex/cache'
R = collections.namedtuple('R', 'rc out err s')
facts = {}


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def run(cmd, timeout=180, cwd=None, echo=True):
    env = {'HOME': str(HOME), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(D / 'tmp'), 'GOTOOLCHAIN': 'local',
           'PATH': ':'.join([str(W / 'bin' / V), os.environ['UP_GOBIN'], '/usr/local/bin:/usr/bin:/bin'])}
    t = time.time()
    with open(D / 'o', 'wb') as o, open(D / 'e', 'wb') as e:   # files: a daemon left behind must not keep this waiting
        p = subprocess.Popen(['bash', '-c', cmd], cwd=cwd or REPO, env=env, stdin=subprocess.DEVNULL, stdout=o, stderr=e)
        try:
            rc = p.wait(timeout)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
            rc = -9
    r = R(rc, (D / 'o').read_text(errors='replace'), (D / 'e').read_text(errors='replace'), round(time.time() - t, 2))
    if echo:
        print(f'\n$ {cmd.replace(str(D), "..")}\n' + '\n'.join('    ' + l for l in (r.out + r.err).replace(str(D), '..').rstrip().split('\n')[:25]) + f'\n    [exit code {r.rc}, {r.s} s]', flush=True)
    return r


def track(path):
    """right after a start the daemon can refuse this: again until it is accepted"""
    said = collections.Counter()
    for i in range(1, 121):
        r = run(f'gortex track {shlex.quote(str(path))}', echo=False)
        if r.rc != 75:
            break
        said[r.err.strip()[:300]] += 1
        time.sleep(1)
    for text, n in said.items():
        say(f'gortex track was refused {n} times with exit code 75: {text}'.replace(str(D), '..'))
    say(f'gortex track: exit code {r.rc} after {i} tries:', (r.out + r.err).replace(str(D), '..').strip()[:500])
    return r


def status():
    try:
        return json.loads(run('gortex daemon status --format json', echo=False).out)
    except ValueError:
        return {}


def settle(limit=240, hold=6):
    t0, okay = time.time(), None
    while time.time() - t0 < limit:
        s = status()
        repos = run('gortex repos --json', echo=False)
        if s.get('ready') and s.get('enrichment_complete') and not (s.get('enrichment') or {}).get('running') and repos.rc == 0 and '"work_outstanding"' not in repos.out:
            okay = okay or time.time()
            if time.time() - okay >= hold:
                return round(okay - t0, 1)
        else:
            okay = None
        time.sleep(1)
    say('NOT READY in', limit, 's:', {k: s.get(k) for k in ('ready', 'enrichment_complete', 'warmup_phase', 'warmup_incomplete_reason')}, repos.out[:300])


def reads(root):
    """the time of the last read of each source file; the disk is mounted so that every read counts"""
    return {f.name: f.stat().st_atime_ns for f in sorted(root.glob('*')) if f.is_file()}


def stored():
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    try:
        main = 'WHERE view_gen = 0' if 'view_gen' in [r[1] for r in c.execute('PRAGMA table_xinfo(nodes)')] else ''
        return {p or '-': f'{files} files, {n} nodes' for p, files, n in c.execute(f"SELECT repo_prefix, sum(kind = 'file'), count(*) FROM nodes {main} GROUP BY 1 HAVING sum(kind = 'file') > 0")}
    finally:
        c.close()


def find(symbol, root):
    r = run(f"gortex call search_symbols --json '{json.dumps({'query': symbol})}' --format json --index {shlex.quote(str(root))} --quiet", cwd=root, echo=False)
    ids = sorted(set(re.findall(rf'"([^"\s]+::{symbol})"', r.out)))
    return ids or f'nothing (exit code {r.rc}) {(r.err or r.out).strip()[:200]}'


def log_since(t):
    out = collections.Counter()
    for f in CACHE.glob('daemon*.log*'):
        for l in f.read_text(errors='replace').splitlines():
            try:
                j = json.loads(l)
            except ValueError:
                continue
            m = j.get('msg', '')
            if float(j.get('ts') or 0) >= t and re.search(r'priorMtimes|persisted file mtimes|reconciled repo|purged orphaned|collision|reload|rebind|track failed|startup track', m):
                out[m + ' ' + json.dumps({k: v for k, v in j.items() if k in ('prefix', 'count', 'route', 'stale_files_reindexed', 'looked_up_prefix', 'store_repo_prefixes', 'owner', 'action', 'files')})] += 1
    return out


def look(step, key, root=REPO, before=None, since=None, symbol='Alpha07'):
    names = [f"{x.get('name') or '-'} (prefix {x.get('prefix')})" for x in status().get('tracked_repos') or [] if x.get('path') and P(x['path']).resolve() == root.resolve()]
    table = json.loads(run('gortex repos --json', echo=False).out or '[]')
    table = table if isinstance(table, list) else table.get('repos') or table.get('repositories') or []
    listed = [x.get('name') for x in table if x.get('path') and P(x['path']).resolve() == root.resolve()]
    now = reads(root)
    n = sum(now[k] != before.get(k) for k in now) if before else None
    ids = find(symbol, root)
    facts[key] = (listed, n, ids)
    print(f'\nNAME {V} | {step}\n     gortex repos: {listed} | daemon status: {names}\n     symbol id: {ids}\n     source files read: {"-" if n is None else f"{n} of {len(now)}"}\n     in the store: {stored()}', flush=True)
    for l, k in log_since(since).items() if since else ():
        print(f'     log: {l.replace(str(D), "..")[:330]}' + (f'  ({k} times)' if k > 1 else ''))
    run('gortex repos')


def set_name(path, name):
    """write name: into the entry of this path, as a person would do it in an editor"""
    lines = CONF.read_text().split('\n')
    i = next(i for i, l in enumerate(lines) if re.search(r'path: ' + re.escape(str(path)) + r'\s*$', l))
    a = i
    while not re.match(r'\s*- ', lines[a]):
        a -= 1
    pad = re.match(r'\s*', lines[a])[0]
    z = a + 1
    while z < len(lines) and lines[z].startswith(pad + '  '):
        z += 1
    old = [j for j in range(a, z) if re.match(r'\s*(- )?name: ', lines[j])]
    if old:
        lines[old[0]] = re.sub(r'name: .*', f'name: {name}', lines[old[0]])
    else:
        lines.insert(i + 1, f'{pad}  name: {name}')
    CONF.write_text('\n'.join(lines))
    show_conf()


def show_conf():
    print('\n~/.gortex/config.yaml:\n' + '\n'.join('    ' + l for l in CONF.read_text().replace(str(D), '..').rstrip().split('\n')[:20]), flush=True)


def make(root, word):
    root.mkdir(parents=True)
    (root / 'go.mod').write_text('module example.com/demo\n\ngo 1.22\n')
    for i in range(20):
        (root / f'f{i:02}.go').write_text(f'package demo\n\n// {word}{i:02} calls the next one.\nfunc {word}{i:02}(n int) int {{\n\tif n == 0 {{\n\t\treturn {i}\n\t}}\n\treturn {word}{(i + 1) % 20:02}(n - 1)\n}}\n')
    for a in (['init', '-q', '-b', 'main'], ['add', '-A'], ['commit', '-qm', 'first']):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *a], cwd=root, check=True)


def restart(command):
    settle()
    before, t = reads(REPO), time.time()
    r = run(command, timeout=300)
    took = settle()
    say(f'ready {took} s after the restart')
    return before, t, r


TREE = D / 'repos/demo-tree'
first = {}


class Mcp:
    """A small MCP client over `gortex mcp`. The program that starts it runs in the folder of the project, like an agent."""

    def __init__(self, cwd):
        env = {'HOME': str(HOME), 'USER': 'user', 'LANG': 'C.UTF-8', 'TERM': 'dumb', 'TMPDIR': str(D / 'tmp'), 'PATH': ':'.join([str(W / 'bin' / V), os.environ['UP_GOBIN'], '/usr/local/bin:/usr/bin:/bin'])}
        self.p = subprocess.Popen(['bash', '-c', 'gortex mcp; exit $?'], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.q, self.n = queue.Queue(), 0
        threading.Thread(target=lambda: [self.q.put(l) for l in self.p.stdout], daemon=True).start()
        self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'claude-code', 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def send(self, o):
        self.p.stdin.write(json.dumps(o) + '\n')
        self.p.stdin.flush()

    def ask(self, method, params, timeout=60):
        self.n += 1
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = json.loads(self.q.get(timeout=1))
            except (queue.Empty, ValueError):
                if self.p.poll() is not None:
                    break
                continue
            if m.get('id') == self.n and ('result' in m or 'error' in m):
                return m
        return {'error': {'message': 'no answer in time'}}

    def tool(self, name, args):
        m = self.ask('tools/call', {'name': name, 'arguments': args})
        if 'error' in m:
            return False, json.dumps(m['error'])
        r = m['result']
        return not r.get('isError'), '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text') or json.dumps(r.get('structuredContent', r))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()


def flat(s):
    return s.replace(str(D), '..').strip().replace('\n', ' ')[:260]


def battery(step, key, name):
    """the same questions at every step; a question that fails already at the first step says nothing later"""
    sym, out = f'{name}/f07.go::Alpha07', {}
    for root in (REPO, TREE):
        where = 'main checkout' if root == REPO else 'worktree'
        for tool, args, want in (
                ('search_symbols', {'query': 'Alpha07'}, 'Alpha07'), ('search_text', {'query': 'calls the next one'}, 'f07.go'), ('find_usages', {'id': sym}, 'Alpha06'), ('get_callers', {'id': sym}, 'Alpha06'),
                ('get_symbol_source', {'id': sym}, 'func Alpha07'), ('read_file', {'path': 'f07.go'}, 'func Alpha07'), ('get_editing_context', {'path': 'f07.go'}, 'Alpha07'), ('smart_context', {'task': 'change Alpha07'}, 'Alpha07')):
            r = run(f"gortex call {tool} --json '{json.dumps(args)}' --format json --index {root} --quiet", cwd=root, echo=False, timeout=60)
            out[f'command line, {where}: {tool}'] = (r.rc == 0 and want in r.out, flat(r.err or r.out))
        m = Mcp(root)
        for tool, args, want in (
                ('search', {'operation': 'symbols', 'query': 'Alpha07'}, 'Alpha07'), ('search', {'operation': 'text', 'query': 'calls the next one'}, 'f07.go'), ('read', {'operation': 'file', 'target': {'file': 'f07.go'}}, 'func Alpha07'),
                ('read', {'operation': 'source', 'target': {'symbol': sym}}, 'func Alpha07'), ('relations', {'operation': 'callers', 'target': {'symbol': sym}}, 'Alpha06'), ('explore', {'operation': 'task', 'task': 'change what Alpha07 returns'}, 'Alpha07'),
                ('change', {'operation': 'detect', 'source': {'scope': 'all'}}, ''), ('change', {'operation': 'impact', 'target': {'symbol': sym}}, 'Alpha06')):
            ok, text = m.tool(tool, args)
            out[f'agent session, {where}: {tool} {args["operation"]}'] = (ok and want in text, flat(text))
        for i, (ok, text) in enumerate([m.tool('edit', {'operation': 'file', 'target': {'file': 'f03.go'}, 'old_string': 'calls the next one', 'new_string': 'calls the next one'[:-1] + 'e!'}),
                                        m.tool('edit', {'operation': 'file', 'target': {'file': 'f03.go'}, 'old_string': 'calls the next one!', 'new_string': 'calls the next one'})]):
            out[f'agent session, {where}: edit file {i + 1}'] = (ok, flat(text))
        m.close()
        subprocess.run(['git', 'checkout', '-q', '--', 'f03.go'], cwd=root)
    for k, v in out.items():
        first.setdefault(k, v)
    usable = [k for k in out if first[k][0]]
    bad = [k for k in usable if not out[k][0]]
    facts[key] = (len(usable) - len(bad), len(usable), bad)
    print(f'\nBATTERY {V} | {step}: {len(usable) - len(bad)} of {len(usable)} questions answered')
    for k in bad:
        print(f'     FAILS {k}: {out[k][1]}')
    if out == {k: first[k] for k in out}:
        for k in out:
            if not out[k][0]:
                print(f'     (not usable, fails from the beginning) {k}: {out[k][1]}')
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    for g in c.execute('SELECT graph_id, repo_prefix, is_primary_base, state FROM dedicated_graphs'):
        print('     catalog: graph, name, primary, state =', g)
    print('     in the store:', stored(), flush=True)
    c.close()
    recall(step, name)


def recall(step, name):
    """is the note found, is the memory found, and are they still in their file?"""
    m = Mcp(REPO)
    sym, out = f'{name}/f07.go::Alpha07', {}
    for key, tool, args, want in (
            ('note, agent session', 'recall', {'operation': 'notes', 'arguments': {'session_id': 'all'}}, 'remember-note'), ('note asked by symbol', 'recall', {'operation': 'notes', 'arguments': {'session_id': 'all', 'symbol_id': sym}}, 'remember-note'),
            ('memory, agent session', 'recall', {'operation': 'memories'}, 'remember-memory'), ('memory asked by symbol', 'recall', {'operation': 'memories', 'arguments': {'symbol_id': sym}}, 'remember-memory'),
            ('memory offered for the symbol', 'recall', {'operation': 'surface', 'arguments': {'symbol_ids': sym, 'task': 'change Alpha07'}}, 'remember-memory')):
        ok, text = m.tool(tool, args)
        out[key] = 'found' if ok and want in text else 'NOT found' if ok else 'refused: ' + flat(text)[:150]
    m.close()
    for key, tool, args, want in (('note, command line', 'query_notes', {'session_id': 'all'}, 'remember-note'), ('memory, command line', 'query_memories', {}, 'remember-memory')):
        r = run(f"gortex call {tool} --json '{json.dumps(args)}' --format json --index {REPO} --quiet", echo=False, timeout=60)
        out[key] = 'found' if r.rc == 0 and want in r.out else 'NOT found' if r.rc == 0 else 'refused: ' + flat(r.err)[:150]
    c = sqlite3.connect(f'{(HOME / ".gortex/sidecar.sqlite").resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    rows = {'note': c.execute("SELECT workspace_id, repo_prefix, auto_links FROM notes WHERE body LIKE 'remember-note%'").fetchall(), 'memory': c.execute("SELECT workspace_id, symbol_ids, auto_links FROM memories WHERE body LIKE 'remember-memory%'").fetchall()}
    c.close()
    lost = [k for k, v in out.items() if v != 'found']
    kept[step] = f'{len(out) - len(lost)} of {len(out)} found'
    print(f'RECALL {V} | {step}: {len(out) - len(lost)} of {len(out)} ways find them' + ''.join(f'\n     {k}: {out[k]}' for k in lost))
    for k, v in rows.items():
        print(f'     in the file: {k}: {v or "NOTHING"}', flush=True)


kept, waits = {}, []


def again(command):
    settle()
    r = run(command, timeout=300)
    print('     ready after', settle(), 's', flush=True)
    return r


def text_in_worktree(n):
    """after a plain restart: when does text search answer in the linked worktree, asked again and again from the start?"""
    settle()
    t0 = time.time()
    run('gortex daemon restart', timeout=300, echo=False)
    seen, ready, first_ok = [], None, None
    while time.time() - t0 < 180 and not (ready and first_ok):
        r = run(f"gortex call search_text --json '{json.dumps({'query': 'calls the next one'})}' --format json --index {TREE} --quiet", cwd=TREE, echo=False, timeout=60)
        word = 'answered' if r.rc == 0 and 'f07.go' in r.out else re.sub(r'[0-9a-f]{8}-[0-9a-f-]+', '<id>', flat(r.err or r.out))[:170]
        if not seen or seen[-1][1] != word:
            seen.append((round(time.time() - t0, 1), word))
        if word == 'answered':
            first_ok = first_ok or round(time.time() - t0, 1)
        if not ready and status().get('ready'):
            ready = round(time.time() - t0, 1)
        time.sleep(.2)
    waits.append((ready, first_ok))
    print(f'TEXT {V} | restart {n}: daemon ready after {ready} s, text search in the worktree answered after {first_ok} s; answers: {seen}', flush=True)


def late_question(n):
    """the same, but the first question comes 20 s after the daemon is ready"""
    settle()
    run('gortex daemon restart', timeout=300, echo=False)
    settle()
    time.sleep(20)
    t0, tries = time.time(), 0
    while time.time() - t0 < 120:
        tries += 1
        r = run(f"gortex call search_text --json '{json.dumps({'query': 'calls the next one'})}' --format json --index {TREE} --quiet", cwd=TREE, echo=False, timeout=60)
        if r.rc == 0 and 'f07.go' in r.out:
            break
        if tries == 1:
            print('     first answer:', flat(r.err or r.out)[:200])
        time.sleep(.2)
    print(f'TEXT {V} | nobody asks for 20 s, then: answered {time.time() - t0:.1f} s after the first question, {tries} tries', flush=True)


def set_line(path, key, value):
    """add or change one more line of the entry of this path"""
    lines = CONF.read_text().split('\n')
    i = next(i for i, l in enumerate(lines) if re.search(r'path: ' + re.escape(str(path)) + r'\s*$', l))
    a = i
    while not re.match(r'\s*- ', lines[a]):
        a -= 1
    pad = re.match(r'\s*', lines[a])[0] + '  '
    lines.insert(i + 1, f'{pad}{key}: {value}')
    CONF.write_text('\n'.join(lines))
    show_conf()


def track_as(path, name):
    for i in range(120):
        r = run(f'gortex track --name {name} {path}', echo=False)
        if not r.rc:
            break
        time.sleep(1)
    say(f'gortex track --name {name}: exit code {r.rc} after {i + 1} tries:', flat(r.out + r.err))
    settle()
    show_conf()
    return r.rc


def untrack(path):
    r = run(f'gortex untrack {path} --confirm', timeout=300)
    for _ in range(60):
        if not re.search(r'path: ' + re.escape(str(path)) + r'\s*$', CONF.read_text(), re.M):
            break
        time.sleep(1)
    return r


def second(step):
    """the skipped entry: is it there under its own name, and does the first one still answer?"""
    b, a = find('Beta07', TWIN), find('Alpha07', REPO)
    facts[step] = (b, a)
    print(f'\nSKIPPED {V} | {step}: second checkout {b} | first checkout {a}\n     in the store: {stored()}', flush=True)
    run('gortex repos')


def skipped():
    """a second checkout whose folder has the same name, written into the configuration by hand"""
    text = CONF.read_text()
    CONF.write_text(re.sub(r'(?m)^repos:\n(\s*)- ', lambda m: f'repos:\n{m[1]}- path: {TWIN}\n{m[1]}- ', text, count=1))
    assert CONF.read_text() != text, 'no entry in the configuration'
    show_conf()


def g(root, *a):
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *a], cwd=root, check=True, capture_output=True)


def warnings(here):
    r = run('gortex repos families', cwd=here, echo=False)
    if r.rc:
        print('repos families was refused:', flat(r.out + r.err)[:300], flush=True)
    return [l.strip().replace(str(D), '..') for l in r.out.splitlines() if 'warning' in l], r.out


def primary(out, folder):
    """the primary line of the family that has this folder"""
    for block in out.split('\n\n'):
        if str(folder) in block:
            return (re.search(r'primary: (\S+)', block) or ['', '-'])[1]
    return '-'


def answers(folders):
    """after the change every checkout has to answer"""
    out = {}
    for f in folders:
        for _ in range(40):
            got = find('Alpha07', f)
            if isinstance(got, list):
                break
            time.sleep(1)
        out[f.name] = got if isinstance(got, list) else flat(str(got))[:120]
    return out


def setup(name, kind):
    """a repository whose tracked checkout is not on the default branch: (tracked first, checkout of the default branch or None)"""
    base = D / 'repos' / f'{name} with a space'
    seed = base / 'seed'
    make(seed, 'Alpha')
    if kind == 'bare':
        subprocess.run(['git', 'clone', '-q', '--bare', str(seed), str(base / 'repo.git')], check=True, capture_output=True)
        hub = base / 'repo.git'
        g(hub, 'symbolic-ref', 'HEAD', 'refs/heads/main')
        g(hub, 'branch', 'topic', 'main')
        g(hub, 'worktree', 'add', '-q', str(base / f'{name}-topic'), 'topic')
        g(hub, 'worktree', 'add', '-q', str(base / f'{name}-main'), 'main')
        return base / f'{name}-topic', base / f'{name}-main'
    main = base / name
    subprocess.run(['git', 'clone', '-q', str(seed), str(main)], check=True, capture_output=True)   # so that origin/HEAD is there
    if kind == 'main folder':
        g(main, 'worktree', 'add', '-q', '-b', 'topic', str(base / f'{name}-topic'))
        return base / f'{name}-topic', main
    g(main, 'checkout', '-q', '-b', 'topic')
    if kind == 'nothing on main':
        g(main, 'worktree', 'add', '-q', '-b', 'other', str(base / f'{name}-other'))
        return main, None
    g(main, 'worktree', 'add', '-q', str(base / f'{name}-main'), 'main')
    return main, base / f'{name}-main'


def family_of(folder):
    """(the graph of this folder, the primary graph of its family), read from the store: gortex repos families leaves out graphs of other workspaces"""
    c = sqlite3.connect(f'{STORE.resolve().as_uri()}?mode=ro', uri=True, timeout=20)
    try:
        for checkout, family, root in c.execute('SELECT checkout_id, family_id, root_path FROM checkouts').fetchall():
            if os.path.realpath(root) == os.path.realpath(folder):
                own = [g for g, in c.execute('SELECT graph_id FROM dedicated_graphs WHERE owner_checkout_id = ?', (checkout,))]
                first = [g for g, in c.execute('SELECT graph_id FROM dedicated_graphs WHERE family_id = ? AND is_primary_base = 1', (family,))]
                return (own or ['no graph'])[0], (first or [None])[0]
        return 'not listed', None
    finally:
        c.close()


def main():
    shutil.rmtree(D, ignore_errors=True)
    (D / 'tmp').mkdir(parents=True)
    REPO.mkdir(parents=True)   # every command runs in this folder, which is not tracked
    HOME.mkdir()
    run('gortex version')
    if run('gortex daemon start --detach').rc:
        return 'FAIL, the daemon did not start'
    good = {}
    for n, kind in enumerate(('linked worktree', 'main folder', 'nothing on main', 'bare', 'linked worktree with a graph'), 1):
        name = f'r{n}'
        print(f'\n######## {n}: {kind}', flush=True)
        first, other = setup(name, kind)
        q = shlex.quote(str(other)) if other else None
        said = track(first)
        lines = [l for l in (said.out + said.err).splitlines() if 'warning: primary' in l]
        if kind.endswith('graph'):
            run(f'gortex track --as-worktree --wait {q}', timeout=400)
            lines = [l for l in run('gortex repos families', cwd=first, echo=False).out.splitlines() if 'warning: primary' in l]
        if len(lines) != 1:
            print(f'PRINTED {n} {kind}: DOES NOT WORK, {len(lines)} warnings', flush=True)
            good[kind] = False
            continue
        text = lines[0].strip()
        say('the warning:', text.replace(str(D), '..'))
        commands = re.findall(r'`(gortex [^`]+)`', text)
        wrong = []
        if other is None:   # the warning asks for a worktree of the default branch
            if 'no checkout is on main' not in text or 'add a worktree for main' not in text:
                wrong.append('the warning does not ask for a worktree')
            other = first.parent / f'{name}-main'
            g(first, 'worktree', 'add', '-q', str(other), 'main')
            commands = [c.replace('<path>', shlex.quote(str(other))) for c in commands]
        if kind == 'bare' and 'repo.git' in text:
            wrong.append('the warning names the bare folder')
        if kind.endswith('graph') and len(commands) != 1:
            wrong.append('there is a graph, but the warning asks for more than set-primary')
        before = family_of(other)
        codes = []
        for c in commands:
            r = run(c, timeout=600)
            codes.append(r.rc)
        if f'run: {commands[-1]} --confirm' not in r.out:
            wrong.append('the preview does not end with the same command')
        asked = family_of(other)
        r = run(commands[-1] + ' --confirm', timeout=600)
        codes.append(r.rc)
        graph, primary = family_of(other)
        left = [l for here in (first, other) for l in run('gortex repos families', cwd=here, echo=False).out.splitlines() if 'warning: primary' in l and name in l]
        shown = [' '.join(l.split()) for here in (first, other) for l in run('gortex repos families', cwd=here, echo=False).out.splitlines() if 'primary: ' in l and 'warning' not in l]
        found = answers([first, other])
        if any(codes):
            wrong.append(f'exit codes {codes}')
        if before[0] == before[1] or asked[0] == asked[1]:
            wrong.append('it was the primary before --confirm')
        if graph != primary:
            wrong.append(f'the primary is not the checkout on main: {graph} and {primary}')
        if left:
            wrong.append('the warning is still there')
        if not all(isinstance(v, list) for v in found.values()):
            wrong.append('a checkout gets no answer')
        good[kind] = not wrong
        print(f'PRINTED {n} {kind}: ' + ('works' if not wrong else 'DOES NOT WORK: ' + '; '.join(wrong)) + f' | commands {[c.replace(str(D), "..") for c in commands]}, exit codes {codes} | graph of the checkout on main {graph[:12]}, primary graph {before[1] and before[1][:12]} -> {primary and primary[:12]} | repos families, asked in the old and in the new primary checkout: {shown} | answers {found}', flush=True)
    return ('OK' if all(good.values()) and len(good) == 5 else 'FAIL') + ': ' + '; '.join(f'{k}: {"works" if v else "does not work"}' for k, v in good.items())


try:
    text = main()
except Exception as e:
    import traceback
    traceback.print_exc()
    text = f'FAIL, {type(e).__name__}: {str(e)[:400]}'
print(f'\nRESULT {V}: {text}', flush=True)
try:
    run('gortex daemon stop')
except Exception as e:
    print(e)
END_OF_PRINTED
timeout 1500 python3 "$UPW/p.py" new 2>&1 | tee "$UPW/out.txt"; grep -q '^RESULT new: OK' "$UPW/out.txt" || bad+=("the printed commands")

step "all tests of the package"
go test "${race[@]}" -count=1 -timeout 40m ./cmd/gortex/... > all.txt 2>&1 && echo "OK all tests" || { bad+=("all tests"); grep -E '^\s*--- FAIL|^panic|^FAIL' all.txt | sort | uniq -c | head -40; }
grep -E '^(ok|FAIL)' all.txt | head; grep -B2 -A25 -E '^\s*--- FAIL' all.txt | head -150
step end
grep "^PRINTED" "$UPW/out.txt"
if [ ${#bad[@]} = 0 ]; then echo "RESULT OK: $first, $second and $third"; else printf 'RESULT FAIL: %s\n' "$(IFS=';'; echo "${bad[*]}")"; exit 1; fi
