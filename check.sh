#!/bin/bash
# Which requests fail after a tracked repository got a new "name:" in the global configuration and the daemon was restarted?
# Does the old name repair it, and does untrack + track --name work? With v0.64.14 and with the commit below this branch's own one.
set -uo pipefail
step() { echo "== $(date '+%T') $*"; }
fail() { echo "RESULT all: FAIL, $1"; exit 1; }
step "the machine"; nproc; free -m | sed -n 1,2p; go version
U=/mnt/up; [ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || fail "no work folder"
export UPW=$U UP_GOBIN; UP_GOBIN=$(dirname "$(command -v go)")
M=$(df --output=target $U | tail -1); sudo mount -o remount,strictatime "$M"; echo "mounted: $(findmnt -no OPTIONS "$M")"
echo x > $U/atime; sleep 1; a=$(stat -c %X%x $U/atime); cat $U/atime >/dev/null; [ "$a" != "$(stat -c %X%x $U/atime)" ] && echo "reads can be counted" || echo "NOTE: reads cannot be counted here"
step "build"
NEW=$(git rev-parse 'HEAD^'); echo "commit under test: $NEW"; mkdir -p $U/bin/new $U/bin/v0.64.14 $U/dl
CGO_ENABLED=1 go build -ldflags "-s -w -X main.version=0.64.15 -X main.commit=$(git rev-parse --short "$NEW")" -o $U/bin/new/gortex ./cmd/gortex/ || fail "the build failed"
step "download v0.64.14"
for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$f "https://github.com/zzet/gortex/releases/download/v0.64.14/$f" || fail "no download"; done
(cd $U/dl && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || fail "wrong checksum"
tar -xzf $U/dl/gortex_linux_amd64.tar.gz -C $U/dl && cp "$(find $U/dl -type f -name gortex | head -1)" $U/bin/v0.64.14/gortex || fail "no program in the file"
cat > $U/t.py <<'END_OF_TEST'
"""Which requests fail after a tracked repository got a new name, and which way of renaming works?
usage: t.py <version folder name>     prints BATTERY lines, one per step, and a RESULT line"""
import collections, json, os, pathlib, queue, re, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
V = sys.argv[1]
W = P(os.environ['UPW'])
D = W / f'run-{V}'
HOME, REPO, TWIN = D / 'home', D / 'repos/demo', D / 'other/renamed'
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
        r = run(f'gortex track {path}', echo=False)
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
    r = run(f"gortex call search_symbols --json '{json.dumps({'query': symbol})}' --format json --index {root} --quiet", cwd=root, echo=False)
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
    lines, out, i = CONF.read_text().split('\n'), [], 0
    while i < len(lines):
        out.append(lines[i])
        m = re.match(r'(\s*)- path: (\S+)\s*$', lines[i])
        if m and P(m[2].strip('"\'')).resolve() == P(path).resolve():
            out.append(f'{m[1]}  name: {name}')
            if i + 1 < len(lines) and re.match(r'\s+name:', lines[i + 1]):
                i += 1
        i += 1
    assert out != lines, 'the entry is not in the configuration'
    CONF.write_text('\n'.join(out))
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
    """A small MCP client over `gortex mcp`, started in the folder of the project like an agent does it"""

    def __init__(self, cwd):
        env = {'HOME': str(HOME), 'USER': 'user', 'LANG': 'C.UTF-8', 'TERM': 'dumb', 'TMPDIR': str(D / 'tmp'), 'PATH': ':'.join([str(W / 'bin' / V), os.environ['UP_GOBIN'], '/usr/local/bin:/usr/bin:/bin'])}
        self.p = subprocess.Popen(['gortex', 'mcp'], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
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
    r = run("gortex call query_notes --json '{}' --format json --quiet", echo=False)
    print('     the note is', 'still there' if 'remember-me' in r.out else 'NOT found', flush=True)


def again(command):
    settle()
    r = run(command, timeout=300)
    print('     ready after', settle(), 's', flush=True)
    return r


def main():
    shutil.rmtree(D, ignore_errors=True)
    (D / 'tmp').mkdir(parents=True)
    HOME.mkdir()
    make(REPO, 'Alpha')
    subprocess.run(['git', 'worktree', 'add', '-q', '-b', 'side', str(TREE)], cwd=REPO, check=True)
    (TREE / 'f09.go').write_text((TREE / 'f09.go').read_text() + '\n// OnlyHere is in the worktree.\nfunc OnlyHere() int { return Alpha07(2) }\n')
    run('gortex version')
    if run('gortex daemon start --detach').rc or track(REPO).rc:
        return 'FAIL, no start or no tracking'
    settle()
    for _ in range(40):   # the view of the worktree is built when it is used
        if isinstance(find('OnlyHere', TREE), list):
            break
        time.sleep(1)
    run("gortex call save_note --json '" + json.dumps({'body': 'remember-me demo/f07.go::Alpha07', 'tags': 'decision'}) + "' --quiet")
    battery('1. tracked as demo', 'before', 'demo')
    again('gortex daemon restart')
    battery('2. after a restart without a change', 'plain restart', 'demo')

    set_name(REPO, 'renamed')
    run('gortex daemon reload')
    again('gortex daemon restart')
    find('OnlyHere', TREE)
    time.sleep(20)
    battery('3. new name in the configuration, then a restart', 'renamed', 'renamed')

    set_name(REPO, 'demo')
    again('gortex daemon restart')
    find('OnlyHere', TREE)
    time.sleep(20)
    battery('4. the old name again, then a restart', 'old name again', 'demo')

    run(f'gortex untrack {REPO}')
    run(f'gortex untrack {REPO} --confirm', timeout=300)
    show_conf()
    for _ in range(120):
        r = run(f'gortex track --name renamed {REPO}', echo=False)
        if r.rc != 75:
            break
        time.sleep(1)
    say('gortex track --name renamed:', r.rc, (r.out + r.err).replace(str(D), '..').strip()[:500])
    settle()
    show_conf()
    find('OnlyHere', TREE)
    time.sleep(20)
    battery('5. gortex untrack --confirm, then gortex track --name renamed', 'untrack and track', 'renamed')
    again('gortex daemon restart')
    battery('6. after one more restart', 'untrack and track, restart', 'renamed')
    return '; '.join(f'{k}: {a} of {b}' for k, (a, b, _) in facts.items())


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
END_OF_TEST
for v in v0.64.14 new; do echo; step "test $v"; timeout 1200 python3 $U/t.py $v 2>&1 | tee $U/out-$v.txt; grep -q '^RESULT' $U/out-$v.txt || echo "RESULT $v: FAIL, the test ended without a result"; done
echo; echo "================ summary"; grep -hE '^(RESULT|BATTERY|     (FAILS|the note|catalog))' $U/out-*.txt
step "end"
