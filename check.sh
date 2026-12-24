#!/bin/bash
# Which files are written while the layer of a new worktree is built a second time, over the published base, and what the program does then.
# A generated TypeScript project, one new worktree whose branch changes two of five files.
# The trace counts every write of the daemon and of the programs it starts by file name, and every page made dirty by file, which is what
# the system's own total counts. It also covers mapped files. The rest that has no name is printed too.
# Part 1: a quarter of the project, one after the other on one machine: the new version with a copied base, the new version with a base that
# is read again from Git (a tracked note in the main checkout has an uncommitted change), v0.64.14.
# Part 2: the whole project, only the new version, both kinds of base.
# Nothing here passes or fails. It only explains.
set -uo pipefail
PART=${PART:-1}
fix=$(git rev-parse HEAD^)
W=/mnt/layer
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/layer
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
df -hT $W | tail -1; nproc; free -m | sed -n 2p; uname -r
export GROUP=/sys/fs/cgroup/traced
sudo mkdir -p $GROUP || exit 1
(sudo apt-get install -y -q bpftrace || { sudo apt-get update -q; sudo apt-get install -y -q bpftrace; }) > /dev/null 2>&1
command -v bpftrace > /dev/null && bpftrace --version || { echo "RESULT BAD no bpftrace"; exit 1; }
cat > $W/trace.bt <<'BT'
kprobe:vfs_write /cgroup == cgroupid("/sys/fs/cgroup/traced")/ {
  $f = (struct file *)arg0;
  @w[comm, str($f->f_path.dentry->d_name.name)] = sum(arg2);
  @n[$f->f_inode->i_ino] = str($f->f_path.dentry->d_name.name);
}
tracepoint:writeback:writeback_dirty_folio /cgroup == cgroupid("/sys/fs/cgroup/traced")/ { @d[args->ino] = count(); }
tracepoint:syscalls:sys_exit_writev, tracepoint:syscalls:sys_exit_pwritev, tracepoint:syscalls:sys_exit_pwritev2,
tracepoint:syscalls:sys_exit_copy_file_range, tracepoint:syscalls:sys_exit_sendfile64, tracepoint:syscalls:sys_exit_splice
/cgroup == cgroupid("/sys/fs/cgroup/traced") && args->ret > 0/ { @o[probe] = sum(args->ret); }
interval:s:5 { print(@w, 25); print(@d, 25); print(@o); print(@n); clear(@w); clear(@d); clear(@o); clear(@n); printf("--\n"); }
BT
# The trace has to see a known amount before anything long starts.
sudo bpftrace -B line $W/trace.bt > $W/probe.txt 2>&1 & t=$!
for _ in $(seq 40); do grep -q Attaching $W/probe.txt && break; sleep .5; done; sleep 2
bash -c "echo \$\$ | sudo tee $GROUP/cgroup.procs > /dev/null; dd if=/dev/zero of=$W/known-file bs=1M count=8 2>/dev/null"
sleep 7; sudo pkill -INT bpftrace; wait $t
grep -q 'known-file\]: 8388608' $W/probe.txt || { echo "RESULT BAD the trace does not see a known write:"; head -60 $W/probe.txt; exit 1; }
grep -q '@d\[[0-9]*\]: 2048' $W/probe.txt && echo "the trace sees a known write of 8 MiB, by name and by page" || { echo "the trace sees a known write of 8 MiB by name, but not 2048 pages:"; grep '@d' $W/probe.txt | head; }
rm -f $W/known-file
build() { # name, commit
  git worktree add -q --detach "$W/src" "$2" && (cd "$W/src" && git log -1 --format="$1: %h %s" && go build -o "$W/gortex-$1" ./cmd/gortex 2> "$W/build.txt") || { echo "RESULT BAD build of $1"; tail -20 "$W/build.txt"; exit 1; }
  git worktree remove --force "$W/src"
}
build new "$fix"; [ "$PART" = 1 ] && build old v0.64.14; go clean -cache
cat > $W/layer.py <<'PY'
import json, os, pathlib, queue, re, shutil, socket, sqlite3, struct, subprocess, sys, threading, time, urllib.request
from collections import Counter, defaultdict
P = pathlib.Path
part, W, GROUP = sys.argv[1], P(sys.argv[2]), os.environ['GROUP']
FOLDERS, FILES, QUIET, MIB = (30 if part == '1' else 120), 50, 15, 2**20
RUNS = [('new', 'copied'), ('new', 'read again'), ('old', 'as it comes')] if part == '1' else [('new', 'copied'), ('new', 'read again')]
NAMES = {'new': 'new version', 'old': 'v0.64.14'}
STARTED = time.time()


def say(*a):
    print(*a, flush=True)


class Session:
    """One agent: its own `gortex mcp` process, started in the worktree."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd = 0, queue.Queue(), str(cwd)
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'layer', 'version': '1'}}, 300)
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params, limit):
        self.n += 1
        start = time.perf_counter()
        self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
        while True:
            try:
                m = self.replies.get(timeout=max(.01, limit - (time.perf_counter() - start)))
            except queue.Empty:
                return {'error': {'message': f'no answer in {limit} s'}}
            if m['id'] == self.n:
                return m

    def search(self, name):
        return self.rpc('tools/call', {'name': 'search', 'arguments': {'operation': 'symbols', 'query': name, 'output': {'format': 'json'}}, '_meta': {'cwd': self.cwd}}, 90)

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, port):
        self.root, self.binary, self.port = root, binary, port
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_DAEMON_PPROF_ADDR=f'127.0.0.1:{port}', GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.store, self.out = root / 'store.sqlite', open(root / 'daemon.txt', 'a')
        start = time.time()
        self.p = subprocess.Popen(['bash', '-c', f'echo $$ | sudo tee {GROUP}/cgroup.procs > /dev/null; exec "$0" "$@"', binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('status') is None:
            if time.time() - start > 600 or self.p.poll() is not None:
                self.fail('the daemon did not answer')
            time.sleep(.2)

    def fail(self, why):
        say(f'RESULT BAD: {why}', '\n'.join((self.root / 'daemon.txt').read_text(errors='replace').split('\n')[-40:]))
        os._exit(1)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'layer'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def io(self):
        """What the system counts for the daemon and the programs it has waited for: made dirty, and taken back before it reached the disk."""
        try:
            x = dict(line.split(': ') for line in open(f'/proc/{self.p.pid}/io').read().split('\n') if line)
            return int(x['write_bytes']), int(x['cancelled_write_bytes'])
        except (OSError, KeyError):
            return 0, 0

    def processor(self):
        try:
            f = open(f'/proc/{self.p.pid}/stat').read().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except OSError:
            return 0

    def rest(self, limit, more=lambda: False):
        """Waits until the daemon is ready and has done nothing for a while. Returns when the rest began, or None."""
        start = last = time.time()
        used, put = self.processor(), self.io()[0]
        while time.time() - start < limit and self.p.poll() is None:
            time.sleep(1)
            before, used, old, put = used, self.processor(), put, self.io()[0]
            probe = self.control('probe') or {}
            if used - before > .2 or put - old > MIB or more() or not (probe.get('ready') and probe.get('enriched')):
                last = time.time()
            if time.time() - last > QUIET:
                return last
        if self.p.poll() is not None:
            self.fail('the daemon ended')
        return None

    def git(self, cwd, *a):
        subprocess.run(['git', *a], cwd=cwd, env=self.env, check=True, capture_output=True)

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(600)
        except subprocess.TimeoutExpired:
            self.p.kill()


def source(folder, file, branch):
    """One module: a class whose methods call other modules, and some functions. The branch changes and adds some."""
    uses = [((folder * 7 + file * 3 + k * 11) % FOLDERS, (file * 5 + k * 17) % FILES) for k in range(5)]
    uses = [u for u in dict.fromkeys(uses) if u != (folder, file)]
    out = [f"import {{ Service{a}x{b}, make{a}x{b} }} from '../part{a}/module{b}';" for a, b in uses]
    me = f'{folder}x{file}'
    out += ['', f'export interface Options{me} {{ name: string; size: number; next?: Options{me}; }}', '', f'export class Service{me} {{', f'  private readonly items: Options{me}[] = [];']
    for k in range(9):
        a, b = uses[k % len(uses)]
        out += [f'  method{k}(input: Options{me}, count = {k}): number {{', f'    const other = new Service{a}x{b}();',
                f'    if (count > {k + (3 if branch else 1)}) {{', f'      return other.method{(k + 1) % 9}(make{a}x{b}(input.name), count - 1) + this.method{(k + 2) % 9}(input, count - 1);', '    }',
                '    this.items.push(input);', f'    return this.items.length + input.size * {k + 2};', '  }']
    out += ['}', '', f'export function make{me}(name: string): Options{me} {{', '  return { name, size: name.length };', '}']
    if not branch:
        out += ['', f'export function onlyOnMain{me}(): number {{', f"  return new Service{me}().method1(make{me}('main'));", '}']
    if branch:
        out += ['', f'export function onlyOnBranch{me}(): number {{', f"  return new Service{me}().method0(make{me}('branch'));", '}']
    return '\n'.join(out) + '\n'


def write(root, branch):
    for a in range(FOLDERS):
        (root / f'src/part{a}').mkdir(parents=True, exist_ok=True)
        for b in range(FILES):
            if not branch or b % 5 < 2:
                (root / f'src/part{a}/module{b}.ts').write_text(source(a, b, branch))


class Layers:
    """Four times a second: which layers and bases the store lists and when each state began."""

    def __init__(self, store):
        self.store, self.rows, self.stop, self.stats = store, {}, threading.Event(), []
        threading.Thread(target=self.watch, daemon=True).start()

    def watch(self):
        db, seen = None, None
        while not self.stop.wait(.25):
            try:
                db = db or sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=1, check_same_thread=False)
                for i, kind, base, state in db.execute('SELECT generation_id, generation_kind, base_generation_id, state FROM view_generations').fetchall():
                    row = self.rows.setdefault(i, {'kind': kind, 'base': base or 0, 'states': []})
                    if not row['states'] or row['states'][-1][1] != state:
                        row['states'].append((time.time(), state))
                stat = sorted(db.execute('SELECT tbl, idx, stat FROM sqlite_stat1').fetchall(), key=str)
                if stat != seen:
                    seen = stat
                    self.stats.append((time.time(), stat))
            except sqlite3.Error:
                pass
        if db:
            db.close()

    def second(self):
        """the newest commit layer over a published base"""
        rows = [r for i, r in sorted(self.rows.items()) if r['kind'] == 'commit' and r['base']]
        return rows[-1] if rows else None

    def building(self):
        return any(r['states'][-1][1] == 'building' for r in list(self.rows.values()) if r['kind'] != 'contract_analysis')

    def times(self, row):
        return row['states'][0][0], next((t for t, s in row['states'] if s != 'building'), None)


class Trace:
    """Rows of five seconds: (time, bytes handed over by (program, file), bytes of pages made dirty by file, other calls)."""

    def __init__(self, root):
        self.root, self.rows, self.names, self.ready = root, [], {}, threading.Event()
        self.p = subprocess.Popen(['sudo', 'bpftrace', '-B', 'line', str(W / 'trace.bt')], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1, errors='replace')
        threading.Thread(target=self.read, daemon=True).start()
        threading.Thread(target=self.look, daemon=True).start()
        self.ready.wait(90) or say('  the trace did not start')

    def look(self):
        """Names of files that are only written through memory, and of files that live for a short time."""
        while self.p.poll() is None:
            for place in (self.root, self.root / 'tmp'):
                try:
                    for e in os.scandir(place):
                        if not e.is_dir(follow_symlinks=False):
                            self.names[e.inode()] = e.name
                except OSError:
                    pass
            time.sleep(.5)

    def read(self):
        w, d, o = Counter(), Counter(), Counter()
        for line in self.p.stdout:
            if m := re.match(r'@w\[(.*?), (.*)\]: (\d+)', line):
                w[m[1], m[2]] += int(m[3])
            elif m := re.match(r'@d\[(\d+)\]: (\d+)', line):
                d[int(m[1])] += int(m[2]) * 4096
            elif m := re.match(r'@n\[(\d+)\]: (.*)', line):
                self.names[int(m[1])] = m[2]
            elif m := re.match(r'@o\[(.*)\]: (\d+)', line):
                o[m[1].split('_exit_')[-1]] += int(m[2])
            elif line.startswith('--'):
                self.rows.append((time.time(), w, d, o))
                self.ready.set()
                w, d, o = Counter(), Counter(), Counter()
            elif 'Attaching' not in line and line.strip() and len(self.rows) < 3:
                say('  trace:', line.strip()[:200])

    def end(self):
        time.sleep(6)
        subprocess.run(['sudo', 'pkill', '-INT', 'bpftrace'])
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            pass

    def sums(self, a, b):
        w, d, o = Counter(), Counter(), Counter()
        for t, x, y, z in list(self.rows):
            if a < t - 2.5 <= b:
                for (who, name), n in x.items():
                    w[('' if who.startswith('gortex') else who + ': ') + short(name)] += n
                for ino, n in y.items():
                    d[short(self.names.get(ino, '(no name)'))] += n
                o += z
        return w, d, o


def short(name):
    return re.sub(r'\d{3,}|[0-9a-f]{12,}', 'N', name)


def top(c, n=7):
    return ', '.join(f'{k} {v / MIB:.0f}' for k, v in c.most_common(n) if v >= MIB / 2) or 'nothing'


def plain(name):
    name = re.sub(r'\[go\.shape.*?\](?=[.)]|$)', '', name)
    return re.sub(r'\.func\d+(\.\d+)*(\.func\d+(\.\d+)*)*', '.func', name.replace('github.com/zzet/gortex/', '').replace('internal/', '').replace('graph/store_sqlite', 'store'))


class Stacks(threading.Thread):
    """Every four seconds: what each goroutine with work in a layer build is doing."""

    def __init__(self, d, layers):
        super().__init__(daemon=True)
        self.d, self.layers, self.rows, self.stop = d, layers, [], threading.Event()

    def run(self):
        while not self.stop.wait(4):
            if not self.layers.building():
                continue
            try:
                with urllib.request.urlopen(f'http://127.0.0.1:{self.d.port}/debug/pprof/goroutine?debug=2', timeout=60) as r:
                    text = r.read().decode(errors='replace')
            except OSError:
                continue
            found = []
            for block in text.split('\n\n'):
                lines = block.split('\n')
                m = re.match(r'goroutine \d+ .*?\[([^\],]*)', lines[0])
                if not m:
                    continue
                own = [plain(x.rsplit('(', 1)[0]) for x in lines[1:] if x.startswith('github.com/zzet/gortex/')]
                found.append((m[1], own))
            self.rows.append((time.time(), found))


BUILD = re.compile(r'SparseGenerationBuilder\)|buildReservedGeneration')


def show_stacks(rows, a, b, step):
    last = None
    k = 0
    while a + k * step < b:
        x, y = a + k * step, min(b, a + (k + 1) * step)
        main, others = Counter(), Counter()
        for t, found in rows:
            if not x <= t < y:
                continue
            for state, own in found:
                if not own:
                    continue
                if any(BUILD.search(f) for f in own):
                    cut = next(i for i, f in enumerate(own) if BUILD.search(f))
                    chain = list(dict.fromkeys(own[:cut + 2]))
                    main[(state if state in ('running', 'runnable', 'syscall', 'IO wait') else 'waits') + ': ' + ' < '.join(chain[:4] + (['..'] if len(chain) > 9 else []) + chain[4:][-5:])] += 1
                elif state in ('running', 'runnable', 'syscall', 'IO wait'):
                    others[' < '.join(list(dict.fromkeys(own))[:4])] += 1
        what = '\n'.join([f'        {n} x {c}'[:520] for c, n in main.most_common(3)] + [f'        beside it {n} x {c}'[:330] for c, n in others.most_common(3)])
        say(f'    STACKS {x - a:.0f} to {y - a:.0f} s' + (' as before' if what == last else '\n' + what))
        last = what
        k += 1


def events(root, a, b):
    rows, seen = [], set()
    for f in (root / 'daemon.txt', root / 'daemon.log'):
        if not f.exists():
            continue
        for line in open(f, errors='replace'):
            if line in seen:
                continue
            seen.add(line)
            if line.startswith('{'):
                try:
                    j = json.loads(line)
                except ValueError:
                    continue
                if isinstance(j.get('ts'), (int, float)) and a <= j['ts'] <= b:
                    rows.append((j['ts'], j.get('msg', ''), ' '.join(f'{k}={str(v)[:120]}' for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'repo', 'graph', 'checkout'))))
    return sorted(rows)


def plainlog(root):
    """Lines of the store that are not JSON: copies and so on."""
    for f in (root / 'daemon.txt', root / 'daemon.log'):
        if f.exists():
            for line in open(f, errors='replace'):
                if 'store_sqlite: generation' in line:
                    say('    ' + line.strip()[:300])


def counts(store):
    db = sqlite3.connect(f'file:{store}?mode=ro', uri=True, timeout=60)
    for table in ('nodes', 'edges'):
        columns = [r[1] for r in db.execute(f'PRAGMA table_info({table})')]
        key = next((c for c in columns if c in ('view_gen', 'view_generation', 'generation_id')), None)
        if not key:
            say(f'    {table}: no layer column among {columns}')
            continue
        by = defaultdict(Counter)
        for g, kind, n in db.execute(f'SELECT {key}, kind, count(*) FROM {table} GROUP BY 1, 2'):
            by[g][kind] += n
        for g, c in sorted(by.items()):
            say(f'    ROWS {table}, layer {g}: {sum(c.values())}: ' + ', '.join(f'{k} {n}' for k, n in c.most_common(16)))
    db.close()


def one(number, version, kind):
    root = W / 'run'
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir()
    repo = root / 'project'
    repo.mkdir()
    label = f'{NAMES[version]}, base {kind}, {FOLDERS * FILES} files'
    say(f'\n===== {label}')
    d = Daemon(root, str(W / f'gortex-{version}'), 16060 + number)
    d.git(repo, 'init', '-q', '-b', 'main')
    write(repo, False)
    (repo / 'package.json').write_text('{"name": "project", "version": "1.0.0"}\n')
    (repo / 'NOTES.txt').write_text('first\n')
    d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'first')
    d.git(repo, 'checkout', '-q', '-b', 'other'); write(repo, True)
    d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'other'); d.git(repo, 'checkout', '-q', 'main')
    start = time.time()
    if subprocess.run([d.binary, 'track', '--loading-wait', '60m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
        d.fail('the project could not be tracked')
    rested = d.rest(3000)
    say(f'RESULT {label}: first index ready after {rested - start if rested else -1:.0f} s, store {d.store.stat().st_size >> 20} MiB')
    if kind == 'read again':
        (repo / 'NOTES.txt').write_text('first\nchanged\n')
        time.sleep(3)
        d.rest(300)
    layers, trace = Layers(d.store), Trace(root)
    stacks = Stacks(d, layers)
    stacks.start()
    time.sleep(1)
    since, io0 = time.time(), d.io()
    d.git(repo, 'worktree', 'add', '-q', '-b', 'work', str(root / 'tree'), 'other')
    s = Session(d, root / 'tree')
    marks = {}
    stop = threading.Event()

    def ask():
        while not stop.is_set():
            s.search('onlyOnBranch3x1')
            s.search('onlyOnMain3x1')
            stop.wait(3 if layers.second() else .25)

    def mark():
        while not stop.wait(.5):
            r = layers.second()
            if r and 'a' not in marks:
                marks['a'] = (d.processor(), d.io())
            if r and 'b' not in marks and layers.times(r)[1]:
                marks['b'] = (d.processor(), d.io())
    for f in (ask, mark):
        threading.Thread(target=f, daemon=True).start()
    while time.time() - since < 2400 and not (layers.second() and layers.times(layers.second())[1]) and d.p.poll() is None:
        time.sleep(1)
    end = d.rest(300, layers.building) or time.time()
    stop.set()
    stacks.stop.set()
    trace.end()
    layers.stop.set()
    for i, r in sorted(layers.rows.items()):
        if r['kind'] != 'contract_analysis':
            say(f'    {r["kind"]} layer {i}' + (f' over base {r["base"]}' if r['base'] else '') + ': ' + ', '.join(f'{state} {t - since:.1f}' for t, state in r['states']))
    for t, m, more in events(root, since - 1, end + 5):
        if m.startswith(('claimed dedicated base source plan', 'initial committed base copy', 'daemon: committed base published', 'checkout coordinator: commit layer closure')):
            say(f'    {t - since:7.1f}  {m}  {more[:260]}')
    plainlog(root)
    total = d.io()
    w, dirty, o = trace.sums(since, end + 10)
    say(f'RESULT {label}: from the new worktree to rest {end - since:.0f} s; written {(total[0] - io0[0]) / 2**30:.1f} GiB, of it taken back before it reached the disk {(total[1] - io0[1]) / 2**30:.1f}')
    say(f'    by write calls, MiB: {top(w, 12)}')
    say(f'    by dirty pages, MiB: {top(dirty, 12)}; together {sum(dirty.values()) / MIB:.0f} of {(total[0] - io0[0]) / MIB:.0f}')
    say(f'    other calls, MiB: {top(o)}')
    r = layers.second()
    if not r or not layers.times(r)[1]:
        say(f'RESULT {label}: the second layer was not finished')
    else:
        a, b = layers.times(r)
        (p0, i0), (p1, i1) = marks.get('a', (0, (0, 0))), marks.get('b', (0, (0, 0)))
        say(f'RESULT {label}: SECOND BUILD {b - a:.0f} s ({a - since:.0f} to {b - since:.0f}), processor {p1 - p0:.0f} s, written {(i1[0] - i0[0]) / 2**30:.1f} GiB, taken back {(i1[1] - i0[1]) / 2**30:.1f}')
        w, dirty, o = trace.sums(a, b)
        say(f'    by write calls, MiB: {top(w, 12)}')
        say(f'    by dirty pages, MiB: {top(dirty, 12)}')
        step = 30 if part == '1' else 60
        k = 0
        while a + k * step < b:
            w, dirty, o = trace.sums(a + k * step, min(b, a + (k + 1) * step))
            say(f'    {k * step:4d} to {(k + 1) * step} s: calls {top(w, 5)} | pages {top(dirty, 5)}')
            k += 1
        show_stacks(stacks.rows, a, b, step)
        say('    LOG of the second build')
        seen = Counter()
        for t, m, more in events(root, a - 2, b + 3):
            seen[m] += 1
            if seen[m] <= 5:
                say(f'    {t - a:7.1f}  {m}  {more[:420]}')
        say('    more often than five times: ' + ', '.join(f'{m} {n}' for m, n in seen.most_common(12) if n > 5))
        before = [x for x in layers.stats if x[0] <= a + 1]
        during = [x for x in layers.stats if a + 1 < x[0] <= b]
        for what, x in (('when it began', before[-1] if before else None), ('last change while it ran', during[-1] if during else None)):
            if x:
                say(f'    STATISTICS {what} (written {x[0] - since:.0f} s after the new worktree, {len(during)} changes while it ran)')
                for tbl, idx, stat in x[1]:
                    say(f'      {tbl} | {idx} | {stat}')
    firsts = [r for i, r in sorted(layers.rows.items()) if r['kind'] == 'commit' and not r['base']]
    if firsts and layers.times(firsts[0])[1]:
        a, b = layers.times(firsts[0])
        w, dirty, o = trace.sums(a, b)
        say(f'RESULT {label}: FIRST BUILD {b - a:.0f} s ({a - since:.0f} to {b - since:.0f}); by write calls, MiB: {top(w, 8)}')
    s.close()
    d.stop()
    counts(d.store)


for number, (version, kind) in enumerate(RUNS):
    one(number, version, kind)
    say(f'  ({time.time() - STARTED:.0f} s since the start)')
PY
python3 -c "compile(open('$W/layer.py').read(), 'layer.py', 'exec')" && python3 $W/layer.py "$PART" "$W"
