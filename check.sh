#!/usr/bin/env bash
# Does an answer with require_fresh contain every call of a file that was
# edited just before? Runs the same edits and questions on a real daemon of
# three versions and compares each answer with what the file contains.
set -euo pipefail

released=9c9e5c224a63a3d6104ede376fc38ddbf76a17e2 # v0.64.14
current=dc45c8ae67ec59677d1049ab4bc21b33d91df150  # main
change=9b8b27afc4602fe2a20bb286c2736a2bd1a9ada3   # applied to main
changed_tree=cc8ba3700b3c42fe7bca13703117e84934aa8eb2

main() {
  local out version failed=0
  out=$(mktemp -d)
  nproc; free -m | sed -n 1,2p; df -h / | tail -1
  driver "$out/answers.py"
  build "$out/v0.64.14" "$released"
  build "$out/main" "$current"
  build "$out/change" "$current" "$change"
  git checkout -q --detach "$current"
  for version in v0.64.14 main change; do
    rm -rf /tmp/answers
    timeout -k 30 2100 python3 "$out/answers.py" "$out/$version" "$version" "$PWD" 2>&1 | tee "$out/$version.log" ||
      { echo "FAILED $version"; failed=1; }
  done
  echo; echo "== summary"
  grep -h -A6 '^RESULT .* all |' "$out"/*.log | grep -v '^--' || true
  return $failed
}

build() {
  git checkout -q --detach "$2"
  if [ -n "${3:-}" ]; then
    git cherry-pick --no-commit "$3"
    [ "$(git write-tree)" = "$changed_tree" ]
  fi
  echo "== build ${1##*/}: $2 ${3:+with $3}"
  go build -o "$1" ./cmd/gortex
  git reset -q --hard
  date -u +%T
}

driver() {
  cat > "$1" <<'PY'
#!/usr/bin/env python3
"""Does an answer with require_fresh contain every call of a file edited just before?

usage: answers.py <binary> <label> <source tree>

Starts a daemon of its own with an empty store and indexes a repository of
about 2,700 Go files. Agents then edit files that call one function: once by
its own name and once in another way (TypeScript and Python: under an import
alias; Go: passed as a value). Right after each edit the agent asks three times
who calls the function, with require_fresh, and twice more when all work for
the edit is done. Every answer is compared with what the file contains. A way
of calling that a version does not find even at rest is left out for it.
"""
import collections, json, os, re, shutil, signal, socket, subprocess, sys, threading, time

BIN, LABEL, SOURCE = sys.argv[1:4]
BASE = f'/tmp/answers/{LABEL}'
REPO, SOCK = f'{BASE}/repo', f'{BASE}/s'
AGENTS = 4


def go_env(name):
    return subprocess.run(['go', 'env', name], capture_output=True, text=True).stdout.strip()


def environment():
    env = {k: v for k, v in os.environ.items() if not k.startswith(('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_'))}
    env.update({n: go_env(n) for n in ('GOCACHE', 'GOMODCACHE')})
    env.update(HOME=f'{BASE}/home', XDG_CONFIG_HOME=f'{BASE}/config', XDG_CACHE_HOME=f'{BASE}/cache', XDG_DATA_HOME=f'{BASE}/data',
               XDG_RUNTIME_DIR=f'{BASE}/runtime', TMPDIR=f'{BASE}/tmp', GOPROXY='off', GORTEX_DAEMON_SOCKET=SOCK,
               GORTEX_DAEMON_PIDFILE=f'{BASE}/daemon.pid', GORTEX_DAEMON_LOGFILE=f'{BASE}/daemon.log',
               GIT_CONFIG_GLOBAL=f'{BASE}/gitconfig', GIT_CONFIG_NOSYSTEM='1')
    return env


# One target function and one calling file per agent and language.
LANGS = {
    'go': dict(ext='go', target='goTarget', files=lambda k: {
        'target.go': f'package code{k}\n\nfunc goTarget{k}() int {{ return {k} }}\n\nfunc run{k}(f func() int) int {{ return f() }}\n',
        'caller.go': f'package code{k}\n\n// anchor\n'},
        anchor='// anchor\n', block=lambda k, i: f'func goPlain{i}() int {{ return goTarget{k}() }}\n\nfunc goOther{i}() int {{ return run{k}(goTarget{k}) }}\n\n'),
    'ts': dict(ext='ts', target='tsTarget', files=lambda k: {
        'target.ts': f'export function tsTarget{k}(): number {{\n  return {k};\n}}\n',
        'caller.ts': f"import {{ tsTarget{k} }} from './target';\nimport {{ tsTarget{k} as renamed }} from './target';\n\n// anchor\n"},
        anchor='// anchor\n', block=lambda k, i: f'export function tsPlain{i}(): number {{\n  return tsTarget{k}();\n}}\n\nexport function tsOther{i}(): number {{\n  return renamed();\n}}\n\n'),
    'py': dict(ext='py', target='pyTarget', files=lambda k: {
        '__init__.py': '', 'target.py': f'def pyTarget{k}():\n    return {k}\n',
        'caller.py': f'from .target import pyTarget{k}\nfrom .target import pyTarget{k} as renamed\n\n\n# anchor\n'},
        anchor='# anchor\n', block=lambda k, i: f'def pyPlain{i}():\n    return pyTarget{k}()\n\n\ndef pyOther{i}():\n    return renamed()\n\n\n'),
}


def write_repo():
    names = subprocess.run(['git', '-C', SOURCE, 'ls-files', 'go.mod', 'go.sum', 'internal', 'cmd'], check=True, capture_output=True, text=True).stdout.split('\n')
    n = 0
    for name in names:
        if name in ('go.mod', 'go.sum') or (name.endswith('.go') and not name.endswith('_test.go')):
            os.makedirs(os.path.dirname(f'{REPO}/{name}'), exist_ok=True)
            shutil.copyfile(f'{SOURCE}/{name}', f'{REPO}/{name}')
            n += 1
    for k in range(AGENTS):
        for lang, spec in LANGS.items():
            os.makedirs(f'{REPO}/app/a{k}/{lang}', exist_ok=True)
            for name, text in spec['files'](k).items():
                open(f'{REPO}/app/a{k}/{lang}/{name}', 'w').write(text)
                n += 1
    open(f'{BASE}/gitconfig', 'w').write('[user]\n name=t\n email=t@example.invalid\n[gc]\n auto=0\n[maintenance]\n auto=false\n')
    for args in (['init', '-q', '-b', 'main'], ['add', '-A'], ['commit', '-q', '-m', 'start']):
        subprocess.run(['git', '-C', REPO, *args], env=ENV, check=True)
    return n


class Client:
    """One session on the daemon's socket."""

    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(120)
        self.s.connect(SOCK)
        self.f = self.s.makefile('rb')
        self.send({'version': 1, 'mode': 'mcp', 'cwd': REPO, 'client': 'answers-check', 'tools': 'full', 'tools_mode': 'defer'})
        ack = json.loads(self.f.readline())
        if not ack.get('ok'):
            raise RuntimeError(f'handshake refused: {ack}')
        self.n = 0
        self.rpc('initialize', {'protocolVersion': '2024-11-05', 'capabilities': {}, 'clientInfo': {'name': 'answers-check', 'version': '1'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def send(self, value):
        self.s.sendall(json.dumps(value).encode() + b'\n')

    def rpc(self, method, params):
        self.n += 1
        want = self.n
        self.send({'jsonrpc': '2.0', 'id': want, 'method': method, 'params': params})
        while True:
            line = self.f.readline()
            if not line:
                raise EOFError('the daemon closed the connection')
            m = json.loads(line)
            if 'method' in m:
                if 'id' in m:
                    self.send({'jsonrpc': '2.0', 'id': m['id'], 'error': {'code': -32601, 'message': 'not supported'}})
                continue
            if m.get('id') == want:
                return m

    def call(self, tool, **args):
        m = self.rpc('tools/call', {'name': tool, 'arguments': args})
        if 'error' in m:
            return True, json.dumps(m['error'])
        r = m.get('result') or {}
        return bool(r.get('isError')), ''.join(c.get('text', '') for c in r.get('content', []) if isinstance(c, dict))


def loads(text):
    try:
        return json.loads(text)
    except ValueError:
        return {}


def stamp(value):
    """Seconds since 1970 from the daemon's time stamps, which have nanoseconds."""
    m = re.match(r'(\d+-\d+-\d+T\d+:\d+:\d+)(\.\d+)?(Z|[+-]\d+:\d+)', value or '')
    if not m:
        return None
    import datetime
    t = datetime.datetime.fromisoformat(m.group(1) + m.group(3).replace('Z', '+00:00')).timestamp()
    return t + float(m.group(2) or 0)


class Agent:
    def __init__(self, k):
        self.k, self.c = k, Client()
        self.live = {lang: [] for lang in LANGS}
        self.turn = dict.fromkeys(LANGS, 0)
        self.ids = {}

    def find(self, lang):
        spec, want = LANGS[lang], f'app/a{self.k}/{lang}/target.{LANGS[lang]["ext"]}::{LANGS[lang]["target"]}{self.k}'
        for _ in range(60):
            _, text = self.c.call('search_symbols', query=f'{spec["target"]}{self.k}', format='json', limit=20)
            m = re.search(r'[^\s"\\]*' + re.escape(want) + r'(?![\w])', text)
            if m:
                self.ids[lang] = m.group(0)
                return
            time.sleep(1)
        raise RuntimeError(f'{want} not found: {text[:400]}')

    def edit(self, lang):
        """Adds two calling functions; every third edit takes the newest two away again."""
        spec, path = LANGS[lang], f'{REPO}/app/a{self.k}/{lang}/caller.{LANGS[lang]["ext"]}'
        i = self.turn[lang] = self.turn[lang] + 1
        if i % 3 == 0:
            gone = self.live[lang].pop()
            old, new, kind = spec['block'](self.k, gone), '', 'removed'
        else:
            self.live[lang].append(i)
            old, new, kind = spec['anchor'], spec['block'](self.k, i) + spec['anchor'], 'added'
        bad, text = self.c.call('edit_file', path=path, old_string=old, new_string=new, format='json')
        body = loads(text)
        if bad or not body.get('mutation_receipt'):
            raise RuntimeError(f'edit failed: {text[:600]}')
        return kind, body['mutation_receipt']

    def ask(self, lang):
        """Who calls the function? The names of the callers in this agent's file, and what the answer says about itself."""
        start = time.time()
        bad, text = self.c.call('get_callers', id=self.ids[lang], depth=1, limit=1000, format='json', max_bytes=0, require_fresh=True, freshness_scope='relations')
        end = time.time()
        body = loads(text)
        a = dict(start=start, end=end, text=text)
        if bad or 'edges' not in body:
            a['refused'] = (body.get('error_code') if isinstance(body, dict) else None) or 'unreadable: ' + text[:80]
            return a
        where = f'app/a{self.k}/{lang}/caller.{LANGS[lang]["ext"]}'
        edges = body.get('edges') or []
        a['names'] = {e['from'].split('::')[-1] for e in edges if isinstance(e, dict) and where + '::' in e.get('from', '')}
        fresh = body.get('freshness') or {}
        a['state'] = fresh.get('graph_freshness') or 'nothing'
        a['file'] = any(where in p for p in fresh.get('pending_files') or [])
        a['carried'] = any(e.get('provisional') for e in edges if isinstance(e, dict))
        return a

    def finished(self, receipt):
        """Waits until the links and the follow-up work of the edit are done."""
        until = time.time() + 60
        while True:
            _, text = self.c.call('mutation_status', receipt=receipt, format='json', max_bytes=0)
            body = loads(text)
            state = body.get('tier_state') or {}
            if state.get('derived') not in (None, 'pending') or body.get('graph_status') in ('failed', 'stale'):
                return body
            if time.time() > until:
                raise RuntimeError(f'the edit was not finished after 60 s: {text[:600]}')
            time.sleep(.01)

    def one(self, lang, scenario, rows):
        kind, receipt = self.edit(lang)
        acked = time.time()
        answers = [self.ask(lang) for _ in range(3)]
        body = self.finished(receipt)
        answers += [self.ask(lang) for _ in range(2)]
        links, done = stamp(body.get('relations_at')), stamp(body.get('derived_at'))
        want = {f'{lang}{way}{i}' for i in self.live[lang] for way in FOUND[lang]}
        for n, a in enumerate(answers):
            a.update(scenario=scenario, lang=lang, kind=kind, n=n, acked=acked, links=links, done=done, want=want)
            rows.append(a)

    def at_rest(self, lang):
        """Which ways of calling does this version find when nothing is left to do?"""
        _, receipt = self.edit(lang)
        self.finished(receipt)
        for wait in (3, 5, 10):
            time.sleep(wait)
            a = self.ask(lang)
            found = {way for way in ('Plain', 'Other') if any(n.startswith(lang + way) for n in a.get('names', ()))}
            if len(found) == 2:
                break
        print(f'at rest, {lang}: found {sorted(found)}, the answer says {a.get("state") or a.get("refused")}', flush=True)
        if 'Plain' not in found:
            raise RuntimeError(f'the plain call is not found at rest: {a["text"][:3000]}')
        FOUND[lang] = found


FOUND = {}


def verdict(a):
    if 'refused' in a:
        return 'refused'
    missing, extra = a['want'] - a['names'], a['names'] - a['want']
    if FOUND[a['lang']] == {'Plain'}:
        extra = {n for n in extra if 'Other' not in n}
    if not missing and not extra:
        return 'complete'
    if extra:
        return 'WRONG: has callers that are not in the file'
    if not any('Plain' in n for n in missing):
        return 'MISSING: only calls made in the other way'
    if not a['names']:
        return 'MISSING: all calls of the file'
    return 'MISSING: some plain calls'


def cpu(pid):
    parts = open(f'/proc/{pid}/stat').read().rsplit(') ', 1)[1].split()
    return (int(parts[11]) + int(parts[12])) / os.sysconf('SC_CLK_TCK')


def wait_quiet(pid, limit):
    start, calm = time.time(), 0
    while time.time() - start < limit and calm < 3:
        before = cpu(pid)
        time.sleep(5)
        calm = calm + 1 if cpu(pid) - before < .5 else 0
    return time.time() - start


def heavy(stop, tally, hot, i):
    """Reads that keep the store busy."""
    c = Client()
    work = [('analyze', dict(kind='dead_code')), ('get_call_chain', dict(id=hot, depth=6, limit=2000)), ('search_text', dict(query='func .*Context', regexp=True, limit=500)),
            ('analyze', dict(kind='hotspots')), ('find_usages', dict(id=hot, limit=2000)), ('analyze', dict(kind='cycles')), ('explain_change_impact', dict(ids=hot)),
            ('smart_context', dict(task='how does the store read the callers of a function')), ('analyze', dict(kind='impact')), ('get_architecture', {})]
    while not stop.is_set():
        tool, args = work[i % len(work)]
        i += 1
        t = time.time()
        try:
            bad, _ = c.call(tool, format='json', **args)
        except (OSError, EOFError, ValueError) as e:
            tally['connection lost: ' + str(e)[:40]].append(0)
            return
        tally[tool + (' refused' if bad else '')].append(time.time() - t)


def q(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))] if values else 0


def scenario(name, agents, per_language, readers, limit, hot):
    rows, errors, stop, tally = [], [], threading.Event(), collections.defaultdict(list)
    end = time.time() + limit

    def work(agent):
        try:
            for _ in range(per_language):
                for lang in LANGS:
                    if time.time() > end:
                        return
                    agent.one(lang, name, rows)
        except Exception as e:
            errors.append(f'agent {agent.k}: {type(e).__name__}: {e}')
    background = [threading.Thread(target=heavy, args=(stop, tally, hot, i), daemon=True) for i in range(readers)]
    front = [threading.Thread(target=work, args=(a,)) for a in agents]
    load, start = [], time.time()
    for t in background + front:
        t.start()
    while any(t.is_alive() for t in front):
        time.sleep(2)
        load.append(os.getloadavg()[0])
    stop.set()
    print(f'\n== {LABEL}, {name}: {len(rows)} answers after {len(rows) // 5} edits in {time.time() - start:.0f} s, load {q(load, .5):.1f} (highest {max(load or [0]):.1f})', flush=True)
    for e in errors:
        print('ERROR', e[:900])
    report(name, rows)
    if tally:
        print('  reads in the background (calls, median s, slowest s):', {k: (len(v), round(q(v, .5), 2), round(max(v), 2)) for k, v in sorted(tally.items())})
    return rows


def says(a):
    return a['state'] + (', names the file' if a['file'] else '')


def groups(rows):
    yield 'right after the edit', [a for a in rows if a['n'] < 3]
    yield 'after all work was done', [a for a in rows if a['n'] >= 3]


def report(name, rows):
    for when, part in groups(rows):
        good = [a for a in part if verdict(a) == 'complete']
        bad = [a for a in part if verdict(a) not in ('complete', 'refused')]
        print(f'RESULT {LABEL} | {name} | {when} | {len(part)} questions, {len(good) + len(bad)} answers, {len(bad)} of them missing or wrong callers, '
              f'{sum(a["state"] == "fresh" for a in bad)} of those say fresh; {len(part) - len(good) - len(bad)} refused')
        for v, n in collections.Counter(verdict(a) for a in part).most_common():
            same = [a for a in part if verdict(a) == v]
            if v == 'refused':
                print(f'    {n} refused:', dict(collections.Counter(a['refused'] for a in same)))
                continue
            print(f'    {n} {v} | the answer says:', dict(collections.Counter(says(a) for a in same)), '| language:', dict(collections.Counter(a['lang'] for a in same)),
                  '| with calls carried over from the old copy:', sum(a['carried'] for a in same),
                  '| asked after the links were published:', sum(bool(a['links']) and a['start'] > a['links'] for a in same))
    first = [a for a in rows if a['n'] == 0]
    gap = [a['done'] - a['links'] for a in first if a['links'] and a['done']]
    print(f'  ms from the links to the end of the follow-up work: median {q(gap, .5) * 1e3:.0f}, p90 {q(gap, .9) * 1e3:.0f}, longest {max(gap or [0]) * 1e3:.0f}')
    seen = [a['end'] - a['acked'] for a in first if 'refused' not in a]
    print(f'  ms from the acknowledged edit to the first answer: median {q(seen, .5) * 1e3:.0f}, p90 {q(seen, .9) * 1e3:.0f}, longest {max(seen or [0]) * 1e3:.0f}', flush=True)


def samples(rows):
    shown = collections.Counter()
    for a in rows:
        v = verdict(a)
        if v in ('complete', 'refused'):
            continue
        key = v, says(a), a['lang'], 'after all work was done' if a['n'] >= 3 else 'right after the edit'
        shown[key] += 1
        if shown[key] > 1:
            continue
        body = loads(a['text'])
        for part in ('nodes', 'edges'):
            body[part] = f'{len(body.get(part) or [])} rows'
        ms = lambda t: 'unknown' if t is None else f'{(t - a["acked"]) * 1e3:.0f}'
        print(f'\nSAMPLE {LABEL} | {a["scenario"]} | {" | ".join(key)} | functions {a["kind"]}')
        print('  ms after the acknowledged edit: asked', ms(a['start']), '| links published', ms(a['links']), '| answered', ms(a['end']), '| all work done', ms(a['done']))
        print('  callers in the answer:', len(a['names']), '| in the file:', len(a['want']), '| missing:', sorted(a['want'] - a['names'])[:8], '| too many:', sorted(a['names'] - a['want'])[:8])
        print('  the answer without its rows:', json.dumps(body)[:1800])


def main():
    print(f'\n#### {LABEL}: {subprocess.run([BIN, "version"], env=ENV, capture_output=True, text=True).stdout.strip()[:120]}', flush=True)
    print('files in the repository:', write_repo(), flush=True)
    out = open(f'{BASE}/stdout.log', 'w')
    d = subprocess.Popen([BIN, 'daemon', 'start'], env=ENV, cwd=REPO, stdout=out, stderr=out, start_new_session=True)
    ok = False
    try:
        gx = lambda *a, t=1200: subprocess.run([BIN, *a], env=ENV, cwd=REPO, capture_output=True, text=True, timeout=t)
        for _ in range(120):
            if gx('daemon', 'status').returncode == 0:
                break
            time.sleep(.5)
        start = time.time()
        r = gx('track', REPO, '--wait')
        print(f'indexed after {time.time() - start:.0f} s, exit code {r.returncode} {(r.stdout + r.stderr).strip()[-200:]}', flush=True)
        print(f'quiet after another {wait_quiet(d.pid, 600):.0f} s', flush=True)
        agents = [Agent(k) for k in range(AGENTS)]
        for a in agents:
            for lang in LANGS:
                a.find(lang)
        print('asking about', agents[0].ids, flush=True)
        _, text = agents[0].c.call('search_symbols', query='IsUnresolvedTarget', format='json', limit=20)
        m = re.search(r'[^\s"\\]*internal/graph/[^\s"\\]*::IsUnresolvedTarget(?![\w])', text)
        hot = m.group(0) if m else agents[0].ids['go']
        print('the reads in the background ask about', hot, flush=True)
        for lang in LANGS:
            agents[0].at_rest(lang)
        rows = scenario('one agent', agents[:1], 40, 0, 240, hot)
        rows += scenario('four agents, each with files of its own', agents, 20, 0, 240, hot)
        rows += scenario('one agent, six others read without a pause', agents[:1], 40, 6, 300, hot)
        print(f'\n== {LABEL}, all scenarios')
        report('all', rows)
        samples(rows)
        ok = True
    finally:
        d.send_signal(signal.SIGTERM)
        try:
            d.wait(60)
        except subprocess.TimeoutExpired:
            d.kill()
        print('daemon ended with', d.returncode, flush=True)
        if not ok:
            print('last lines of the daemon:', open(f'{BASE}/stdout.log', errors='replace').read()[-3000:])


shutil.rmtree(BASE, ignore_errors=True)
for part in ('home', 'config', 'cache', 'data', 'runtime', 'tmp', 'repo'):
    os.makedirs(f'{BASE}/{part}')
ENV = environment()
main()
PY
}

main
exit
