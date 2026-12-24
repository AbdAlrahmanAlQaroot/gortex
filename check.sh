#!/bin/bash
# Checks that the links of the git history (co_change) stay when files are read again.
# Part 1: the tests, each also without its part of the change, vet and lint.
# Part 2: real repositories: a v0.64.14 store upgraded to this commit against a
#         fresh index of it, then a save of one file each, then another start.
# Part 3: the same without the change, a save in v0.64.14 and the step from
#         v0.64.13 to v0.64.14, to see what users have today.
# Part 4: related tests of the indexer.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=b96515137e68481531924b0c379de863e217a0cd
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else
    say "BAD  $what ($(clock))"; failed=1
    echo "--- what failed"; grep -nE '^ *--- FAIL|^FAIL|^panic|^fatal error|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | cut -c1-400 | head -n 100
    echo "--- why"; grep -nE '_test\.go:[0-9]+:|Error Trace:|Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-1500 | head -n 120
    echo "--- end of the output"; tail -n 60 "$OUT/last.txt" | cut -c1-900
  fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  without $what ($(clock)): still passes"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   without $what ($(clock)): fails"
  else say "BAD  without $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 40
  grep -E 'Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-300 | head -n 24
}
# swap <file> <old> <new>: replaces a text that has to be there exactly once.
swap() {
  python3 - "$@" <<'PY' || { say "BAD  $1 has changed"; failed=1; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, text.count(old), old)
open(path, 'w').write(text.replace(old, new))
PY
  git diff --stat | head -n 1
}
undo() { git checkout -q -- internal cmd; }
red() { local what=$1 tests=$2; shift 2; breaks "$what" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$tests" "$@"; undo; }
lint() {
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint of $*" "$OUT/lint/golangci-lint" run --timeout=20m "$@"
}

STORE=internal/graph/store_sqlite
new='^(TestReplaceFilesKeepsTheLinksOfTheGitHistory|TestDeltaWriterLeavesTheGitHistoryBelow|TestSaveKeepsTheLinksOfTheGitHistory|TestDue|TestEveryRepositoryIsMinedOnce|TestAFailedMineLeavesTheOtherRepositoriesLinks)$'
SHARD1=(-tags gortex_indexer_sharded,gortex_indexer_shard1)
MCP1=(-tags gortex_mcp_sharded,gortex_mcp_shard1)
tests() {
  mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" HEAD -- '*.go')
  printf 'changed: %s\n' "${files[@]}"
  unformatted=$(gofmt -s -l "${files[@]}")
  if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d $unformatted; failed=1; fi
  passes "the new tests of the store, the layers and the mark, 5 times" go test "${RACE[@]}" -v -count=5 -timeout=20m -run "$new" ./internal/graph/ ./$STORE/ ./internal/cochange/
  passes "the new test of the indexer, 5 times" go test "${RACE[@]}" "${SHARD1[@]}" -v -count=5 -timeout=20m -run "$new" ./internal/indexer/
  passes "the new tests of the server, 5 times" go test "${RACE[@]}" "${MCP1[@]}" -v -count=5 -timeout=20m -run "$new" ./internal/mcp/

  swap $STORE/file_replace_evict.go 'string(graph.EdgeCoChange) || !stays(key.fromID)' '"" || !stays(key.fromID)'
  red "the links that leave a replaced file" "$new" ./$STORE/
  swap $STORE/file_batch_evict.go 'projectionJSON(next.returningFiles()); ok {' 'projectionJSON(next.returningFiles()); ok && replacing != true {'
  red "the links into a replaced file" "$new" ./$STORE/
  swap $STORE/file_replace_evict.go $'\t\treturn !is\n' $'\t\treturn !is || len(gone) > 0\n'
  red "the end of the links of a file that is gone" "$new" ./$STORE/
  swap internal/graph/delta_writer_edge_claims.go '(EdgeKeptByOtherFile(e.Kind) || e.Kind == EdgeCoChange)' 'EdgeKeptByOtherFile(e.Kind)'
  red "the rule for worktrees" "$new" ./internal/graph/
  swap internal/indexer/indexer.go 'coChange = idx.coChangeLinks(graphPath)' 'coChange = nil'
  red "the links in the single-file path" "$new" "${SHARD1[@]}" ./internal/indexer/
  swap internal/indexer/incremental_contracts.go 'idx.graph.AddBatch(nil, coChange)' '_ = coChange'
  red "the links of go.mod" "$new" "${SHARD1[@]}" ./internal/indexer/
  swap internal/cochange/cochange.go 'return !found || float64(links) < mark.Coverage/2' 'return links == 0 && (found || mark.Coverage == 0)'
  red "the mark of a mined repository (store)" "$new" ./internal/cochange/
  swap internal/cochange/cochange.go 'return !found || float64(links) < mark.Coverage/2' 'return links == 0 && (found || mark.Coverage == 0)'
  red "the mark of a mined repository (server)" "$new" "${MCP1[@]}" ./internal/mcp/
  swap internal/cochange/cochange.go 'float64(links) < mark.Coverage/2' 'mark.Coverage < 0'
  red "the second mine after the links are gone" "$new" ./internal/cochange/
  swap internal/cochange/cochange.go '(added > 0 || len(pairs) == 0)' 'added >= 0'
  red "the rule for files that are not indexed yet" "$new" ./internal/cochange/
  swap internal/cochange/cochange.go '(added > 0 || len(pairs) == 0)' 'added > 0'
  red "the mark of a history without pairs" "$new" ./internal/cochange/
  swap internal/mcp/tools_cochange.go '(mineErr == nil || len(scores) > 0)' 'mineErr == nil'
  red "the links beside a folder without history" "$new" "${MCP1[@]}" ./internal/mcp/

  passes "related tests of the store and the layers" go test "${RACE[@]}" -v -timeout=30m -run 'Evict|Replace|Receipt|Assign|DeltaWriter|EnrichmentState|Purge|Rekey' ./internal/graph/ ./$STORE/
  passes "all tests of the mining package" go test "${RACE[@]}" -v -timeout=20m ./internal/cochange/
  passes "related tests of the server" go test "${RACE[@]}" -v -timeout=30m -run 'CoChang|Cochange|Background|Enrich|SuggestReviewers|ImpactAnaly' ./internal/mcp/
  passes "go vet" go vet "${RACE[@]}" ./internal/cochange/ ./internal/graph/ ./$STORE/ ./internal/mcp/ ./cmd/gortex/
  for half in 1 2; do passes "go vet, indexer half $half" go vet "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer/; done
  lint ./internal/cochange/ ./internal/graph/ ./$STORE/ ./internal/mcp/ ./internal/indexer/
}
indexer() {
  for half in 1 2; do
    passes "related indexer tests, half $half" go test "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" -v -timeout=60m \
      -run 'Save|Incremental|IndexFile|Reindex|Restub|Evict|GoMod|Manifest|Claim|Skip|Detached|Rename|Delete|Legacy|Dirty|Chain|Upgrade' ./internal/indexer/
  done
}

daemons() {
U=/mnt/up
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && U=/up
sudo mkdir -p $U && sudo chown "$(id -u)" $U || exit 1
export UPW=$U UP_GOBIN UP_END=$(($(date +%s) + 80 * 60)); UP_GOBIN=$(dirname "$(command -v go)")
mkdir -p $U/t $U/bin/new $U/bin/base $U/src $U/dl
FLAGS="-s -w -X main.version=0.64.15"
go build -ldflags "$FLAGS" -o $U/bin/new/gortex ./cmd/gortex/ || exit 1
git worktree add -q --detach "$RUNNER_TEMP/base" $BASE && (cd "$RUNNER_TEMP/base" && go build -ldflags "$FLAGS" -o $U/bin/base/gortex ./cmd/gortex/) || exit 1
for v in v0.64.13 v0.64.14; do
  mkdir -p $U/dl/$v $U/bin/$v
  for f in gortex_linux_amd64.tar.gz checksums.txt; do curl -fsSL --retry 5 --retry-all-errors -o $U/dl/$v/$f "https://github.com/zzet/gortex/releases/download/$v/$f" || exit 1; done
  (cd $U/dl/$v && grep -E ' \*?gortex_linux_amd64.tar.gz$' checksums.txt | sha256sum -c -) || exit 1
  tar -xzf $U/dl/$v/gortex_linux_amd64.tar.gz -C $U/dl/$v
  cp "$(find $U/dl/$v -type f -name gortex | head -1)" $U/bin/$v/gortex || exit 1
done
clone() { git clone -q "https://github.com/$2" "$U/src/$1" && git -C "$U/src/$1" checkout -q -B "$3" "$4" && echo "$1 $(git -C "$U/src/$1" rev-parse --short HEAD) $(git -C "$U/src/$1" ls-files | wc -l) files" || exit 1; }
clone zap uber-go/zap master 5b81b37b81b8e2ed447a6f57991e372ee4fa5c8f
clone hono honojs/hono main 4eb101dd03e66e20dfda86e6e5ebce8045d61d05
clone fastapi fastapi/fastapi master bb8c2a64981d3e806575a445115f29eddf014c77
clone template fastapi/full-stack-fastapi-template master 7e5ca88dc26278289bddc0e50432c6c8e01d699e
export GOMODCACHE=$U/gomod GOCACHE=$U/gocache GOPATH=$U/gopath GOTOOLCHAIN=local
(cd $U/src/zap && git ls-files '*go.mod' | while read -r m; do (cd "$(dirname "$m")" && go mod download && go build ./... && go vet ./...) >$U/fill.txt 2>&1 || echo "$m: $(tail -1 $U/fill.txt | cut -c1-160)"; done)
unset GOMODCACHE GOCACHE GOPATH GOTOOLCHAIN
git -C $U/src/zap checkout -q -- .
cat > $U/t/lib.py <<'END_OF_LIB'
"""Shared parts of the upgrade test: a home folder per case, a daemon that is measured, comparison of two stores.

READY means all of this in every look for HOLD seconds:
  status     `gortex daemon status` says ready and enrichment_complete, nothing is loading, rebuilding or still owed
  repos      `gortex repos --json` lists no outstanding work
  worktrees  every linked worktree has a ready view (each one is asked a question, because a view is built when it is used)
  cpu        the daemon uses less than a quarter of one processor
Not getting ready in time is a result, not an error of the test."""
import collections, hashlib, json, os, pathlib, queue, re, shutil, sqlite3, subprocess, sys, threading, time

P = pathlib.Path
Counter = collections.Counter
W = P(os.environ['UPW'])
SRC, BIN = W / 'src', W / 'bin'
END = float(os.environ['UP_END'])
GOBIN = os.environ['UP_GOBIN']
SYSPATH = '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin'
R = collections.namedtuple('R', 'rc out err s')


class Fail(Exception):
    pass


def say(*a):
    print(time.strftime('%T'), *a, flush=True)


def left():
    return END - time.time()


def mib(n):
    return round(n / 2**20, 1)


def short(r, n=300):
    return f'rc={r.rc} ' + ' / '.join((r.out + '\n' + r.err).split('\n'))[:n].strip(' /')


def show(label, d):
    print(label, ' '.join(f'{k}={json.dumps(v) if isinstance(v, (dict, list)) else v}' for k, v in d.items()), flush=True)


def path_without_go():
    """The system folders, without a go command in them"""
    if not shutil.which('go', path=SYSPATH):
        return SYSPATH
    d = W / 'nogo'
    if not d.exists():
        d.mkdir()
        for s in SYSPATH.split(':'):
            for f in (P(s).iterdir() if P(s).is_dir() else ()):
                if f.name not in ('go', 'gofmt') and not (d / f.name).exists():
                    (d / f.name).symlink_to(f)
    return str(d)


def quit_all():
    """stop every program of this test that still runs"""
    for p in P('/proc').iterdir():
        if p.name.isdigit():
            try:
                if os.readlink(p / 'exe').startswith(str(W)):
                    os.kill(int(p.name), 9)
            except OSError:
                pass


class Box:
    """One home folder with its own copies of the repositories"""

    def __init__(self, name, repos):
        self.d = W / name
        shutil.rmtree(self.d, ignore_errors=True)
        self.home, self.repos, self.snaps = self.d / 'home', self.d / 'repos', self.d / 'snaps'
        for p in (self.home, self.repos, self.snaps, self.d / 'tmp', self.d / 'logs'):
            p.mkdir(parents=True)
        for r in repos:
            subprocess.run(['cp', '-a', str(SRC / r), str(self.repos / r)], check=True)
        self.go, self.v, self.runs = True, None, 0
        self.path = lambda r: self.repos / r

    @property
    def store(self):
        return self.home / '.gortex/store/store.sqlite'

    @property
    def cache(self):
        return self.home / '.gortex/cache'

    def env(self, **more):
        e = {'HOME': str(self.home), 'USER': 'user', 'LOGNAME': 'user', 'LANG': 'C.UTF-8', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'TMPDIR': str(self.d / 'tmp'),
             'PATH': ':'.join([str(self.home / 'bin'), GOBIN, SYSPATH] if self.go else [str(self.home / 'bin'), path_without_go()]),
             'GOMODCACHE': str(W / 'gomod'), 'GOCACHE': str(W / 'gocache'), 'GOPATH': str(W / 'gopath'), 'GOTOOLCHAIN': 'local'}
        e.update({k: str(v) for k, v in more.items()})
        return e

    def install(self, version):
        b = self.home / 'bin'
        b.mkdir(exist_ok=True)
        shutil.copy2(BIN / version / 'gortex', b / '.next')
        os.replace(b / '.next', b / 'gortex')
        self.v = version

    def run(self, argv, timeout=120, cwd=None, **more):
        t = time.time()
        n = f'{threading.get_ident()}-{time.monotonic_ns()}'
        fo, fe = self.d / f'tmp/o{n}', self.d / f'tmp/e{n}'
        try:   # files, not pipes: a daemon that a command leaves behind must not keep this waiting
            with open(fo, 'wb') as o, open(fe, 'wb') as e:
                p = subprocess.Popen(argv, cwd=cwd or self.repos, env=self.env(**more), stdin=subprocess.DEVNULL, stdout=o, stderr=e)
                try:
                    rc = p.wait(timeout)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
                    rc = -9
            txt = lambda f: f.read_text(errors='replace')
            return R(rc, txt(fo), txt(fe) + ('' if rc != -9 else f'[stopped after {timeout} s]'), round(time.time() - t, 3))
        finally:
            fo.unlink(missing_ok=True)
            fe.unlink(missing_ok=True)

    def sh(self, cmd, **k):
        return self.run(['bash', '-c', cmd], **k)

    def call(self, tool, args, repo, timeout=120):
        return self.run(['gortex', 'call', tool, '--json', json.dumps(args), '--format', 'json', '--index', str(repo), '--quiet'], timeout=timeout, cwd=repo)

    def git(self, repo, *a):
        r = subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'gc.auto=0', *a], cwd=repo, env=self.env(), capture_output=True, text=True)
        if r.returncode:
            raise Fail(f'git {" ".join(a)}: {r.stderr.strip()[:200]}')
        return r.stdout.strip()

    def keep(self, name):
        subprocess.run(['rm', '-rf', str(self.snaps / name)], check=True)
        subprocess.run(['cp', '-a', str(self.home), str(self.snaps / name)], check=True)

    def use(self, name):
        subprocess.run(['rm', '-rf', str(self.home)], check=True)
        subprocess.run(['cp', '-a', str(self.snaps / name), str(self.home)], check=True)

    def snap(self, name):
        return self.snaps / name / '.gortex/store/store.sqlite'

    def files(self):
        d = self.store.parent
        return {f.name: mib(f.stat().st_size) for f in sorted(d.iterdir()) if f.is_file()} if d.exists() else {}


class Daemon:
    def __init__(self, box, tag, args='', limit=900, trees=(), before='', **extra):
        self.b, self.tag, self.trees = box, tag, list(trees)
        box.runs += 1
        if box.cache.exists():
            for f in box.cache.glob('daemon*.log*'):   # every start gets its own log
                shutil.move(str(f), str(box.d / 'logs' / f'{box.runs - 1:02d}-{f.name}'))
        self.pid, self.quit, self.peak, self.series, self.status, self.why, self.ready, self.m = None, False, Counter(), [], {}, {}, {}, {}
        self.t0 = time.time()
        self.th = threading.Thread(target=self.sample, daemon=True)
        self.th.start()
        self.r = box.sh(f'{before}gortex daemon start --detach {args}'.strip(), timeout=limit, **extra)
        self.up = self.at()
        while not self.r.rc and not self.pid and self.at() < self.up + 5:
            self.pid = self.pid or self.find()
            time.sleep(.05)

    def at(self):
        return round(time.time() - self.t0, 2)

    def find(self):
        home = f'HOME={self.b.home}'.encode()
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    c = (p / 'cmdline').read_bytes().split(b'\0')
                    if len(c) > 2 and c[0].endswith(b'gortex') and c[1:3] == [b'daemon', b'start']:
                        e = (p / 'environ').read_bytes().split(b'\0')
                        if home in e and b'GORTEX_DAEMON_CHILD=1' in e:
                            return int(p.name)
                except OSError:
                    pass

    def children(self):
        kids = collections.defaultdict(list)
        for p in P('/proc').iterdir():
            if p.name.isdigit():
                try:
                    kids[int((p / 'stat').read_text().rsplit(')', 1)[1].split()[1])].append(int(p.name))
                except (OSError, ValueError, IndexError):
                    pass
        out, todo = [], [self.pid]
        while todo:
            for k in kids.get(todo.pop(), ()):
                out.append(k)
                todo.append(k)
        return out

    def sample(self):
        n = 0
        while not self.quit:
            try:
                now = Counter()
                try:
                    for f in os.scandir(self.b.store.parent):
                        k = 'wal' if f.name == 'store.sqlite-wal' else 'store' if f.name == 'store.sqlite' else 'backup' if '.backup' in f.name else 'other'
                        now[k] += f.stat().st_size
                except OSError:
                    pass
                now['disk'] = sum(now.values())
                if self.pid is None and n % 2 == 0:
                    self.pid = self.find()
                if self.pid:
                    s = dict(re.findall(r'^(VmHWM|VmRSS|RssAnon):\s+(\d+)', P(f'/proc/{self.pid}/status').read_text(), re.M))
                    now['rss_top'], now['anon'] = int(s.get('VmHWM', 0)) * 1024, int(s.get('RssAnon', 0)) * 1024
                    if n % 10 == 0:
                        for k in self.children():
                            try:
                                now['helpers'] += int(re.search(r'^VmRSS:\s+(\d+)', P(f'/proc/{k}/status').read_text(), re.M)[1]) * 1024
                            except (OSError, TypeError):
                                pass
                for k, v in now.items():
                    self.peak[k] = max(self.peak[k], v)
                self.series.append((self.at(), now['wal'], now['store'], now['disk']))
            except Exception:
                pass
            n += 1
            time.sleep(.1)

    def alive(self):
        return self.pid is not None and P(f'/proc/{self.pid}').exists()

    def cpu(self):
        try:
            f = P(f'/proc/{self.pid}/stat').read_text().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except (OSError, IndexError):
            return 0

    def first_answers(self, wanted, limit=600):
        """{repository: seconds until the first right answer}, and what was said before"""
        got, said = {}, {}
        while len(got) < len(wanted) and self.at() < limit and self.alive():
            for repo, sym in wanted.items():
                if repo not in got:
                    r = self.b.call('search_symbols', {'query': sym}, self.b.path(repo), timeout=60)
                    if r.rc == 0 and f'::{sym}' in r.out:
                        got[repo] = self.at()
                    else:
                        said.setdefault(re.sub(r'[0-9.]+', 'N', (r.err or r.out).strip().replace('\n', ' '))[:230], self.at())
            time.sleep(.2)
        return got, said

    def why_not(self):
        why = {'status': [], 'repos': [], 'worktrees': []}
        r = self.b.sh('gortex daemon status --format json', timeout=60)
        try:
            s = self.status = json.loads(r.out)
        except ValueError:
            why['status'].append('no answer: ' + short(r, 160))
            s = {}
        if s:
            why['status'] += [f'{k}=false' for k in ('ready', 'enrichment_complete') if not s.get(k)]
            if s.get('warmup_incomplete'):
                why['status'].append('incomplete: ' + str(s.get('warmup_incomplete_reason'))[:100])
            if (s.get('enrichment') or {}).get('running'):
                why['status'].append('checking: ' + json.dumps(s['enrichment'])[:140])

        def walk(o, path, into):
            if isinstance(o, dict):
                for k, v in o.items():
                    if v and k in ('relations_pending', 'loading', 'rebuild_phase', 'restamp_state', 'work_outstanding'):
                        into.append(f'{path}.{k}={json.dumps(v)[:140]}')
                    walk(v, f'{path}.{k}', into)
            elif isinstance(o, list):
                for i, v in enumerate(o):
                    walk(v, f'{path}[{i}]', into)
        walk(s, 'status', why['status'])
        r = self.b.sh('gortex repos --json', timeout=60)
        try:
            walk(json.loads(r.out), 'repos', why['repos'])
        except ValueError:
            why['repos'].append('no answer: ' + short(r, 160))
        for tree, main, sym in self.trees:
            r = self.b.run(['gortex', 'repos', 'explain-view', str(tree), '--index', str(main)], timeout=60)
            if 'ready=true' not in r.out:
                q = self.b.call('search_symbols', {'query': sym}, tree, 60)
                why['worktrees'].append(f'{tree.name}: {short(r, 200)} | asked: {short(q, 120)}')
        return why

    def settle(self, name, limit=900, hold=15):
        start, okay, used, wall, parts = time.time(), None, self.cpu(), time.time(), {}
        limit = min(limit, max(45, left() - 90))
        while time.time() - start < limit:
            if not self.alive():
                self.pid = self.pid if self.pid and P(f'/proc/{self.pid}').exists() else self.find()
                if not self.pid:
                    say(name, 'THE DAEMON IS GONE', self.at())
                    return {'gone_at': self.at()}
            time.sleep(2.5)
            why, now, t = self.why_not(), self.cpu(), time.time()
            busy = (now - used) / (t - wall)
            used, wall = now, t
            why['cpu'] = [f'{busy:.0%}'] if busy > .25 else []
            for k, v in why.items():
                if v:
                    parts.pop(k, None)
                    self.why = why
                else:
                    parts.setdefault(k, round(t - self.t0, 1))
            if any(why.values()):
                okay = None
            else:
                okay = okay or t
                if t - okay >= hold:
                    return {'ready_at': round(okay - self.t0, 1), 'waited': round(okay - start, 1), 'parts': parts}
        say(name, 'NOT READY IN TIME', json.dumps({k: v[:4] for k, v in why.items() if v})[:900])
        return {'not_ready_within': round(limit), 'parts': parts, 'still': {k: v[:2] for k, v in why.items() if v}}

    def events(self):
        """[(seconds, message, fields)] of this start"""
        out = []
        for f in sorted(self.b.cache.glob('daemon*.log*')) if self.b.cache.exists() else ():
            for l in f.read_text(errors='replace').splitlines():
                if l.startswith('{'):
                    try:
                        j = json.loads(l)
                        out.append((round(float(j.get('ts', 0)) - self.t0, 2), j.get('msg', ''), j))
                    except ValueError:
                        pass
        return sorted(out, key=lambda x: x[0])

    def timeline(self):
        t = {'start_returned': self.up}
        for s, m, j in self.events():
            if m == 'daemon: backed up the store before its schema upgrade':
                t['backup_took'] = j.get('elapsed')
            elif m == 'daemon: upgrading the store schema without a backup':
                t['no_backup'] = j.get('reason')
            elif m == 'daemon: schema migration complete':
                t.setdefault('schema_steps', {})[str(j.get('version'))] = j.get('elapsed')
                t['schema_done_at'] = s
            elif m == 'daemon: graph queryable':
                t['queryable_at'] = s
            elif m == 'daemon: enrichment complete':
                t['start_work_done_at'] = s
            elif m == 'daemon: reconciled repo from snapshot':
                t.setdefault('reread', {})[j.get('prefix', '?')] = [j.get('route'), j.get('stale_files_reindexed'), round(float(j.get('elapsed') or 0), 1)]
            elif m == 'semantic enrichment starting' and j.get('provider') == 'go-types':
                t.setdefault('go_check', []).append([j.get('repo'), s])
            elif m == 'semantic enrichment complete' and j.get('provider') == 'go-types' and t.get('go_check'):
                t['go_check'][-1] += [s, {k: j.get(k) for k in ('confirmed', 'added', 'partial', 'degraded') if j.get(k)}]
        return t

    def wal_until(self, t):
        return mib(max([w for a, w, *_ in self.series if a <= t] or [0]))

    def log(self, pattern, n=12, width=330):
        hit = [(s, m, j) for s, m, j in self.events() if re.search(pattern, m + ' ' + json.dumps(j), re.I)]
        for s, m, j in hit[:n]:
            say(f'   log {s:8.2f}', m, json.dumps({k: v for k, v in j.items() if k not in ('ts', 'msg', 'level', 'caller', 'stacktrace')})[:width])
        return hit

    def stop(self, kill=False):
        if kill and self.pid:
            os.kill(self.pid, 9)
        t = time.time()
        r = self.b.sh('gortex daemon stop', timeout=300) if not kill else R(0, '', '', 0)
        while self.alive() and time.time() - t < 320:
            time.sleep(.1)
        if self.alive():
            say(self.tag, 'did not stop in time, stopped by force:', short(r))
            os.kill(self.pid, 9)
            time.sleep(1)
        self.quit = True
        self.th.join(5)
        self.took_stop = round(time.time() - t, 1)
        return r

    def sizes(self):
        return {'peak_log_MiB': mib(self.peak['wal']), 'peak_disk_MiB': mib(self.peak['disk']), 'peak_memory_MiB': mib(self.peak['rss_top']),
                'peak_own_memory_MiB': mib(self.peak['anon']), 'peak_helpers_MiB': mib(self.peak['helpers']), 'files_after_MiB': self.b.files()}


# ---- reading a store -------------------------------------------------------------------------------------------------

def ro(path):
    return sqlite3.connect(f'{P(path).resolve().as_uri()}?mode=ro', uri=True, timeout=20)


def one(path, sql, *a):
    c = ro(path)
    try:
        return c.execute(sql, a).fetchall()
    finally:
        c.close()


def version(path):
    return one(path, 'PRAGMA user_version')[0][0]


def columns(c, table):
    return [r[1] for r in c.execute(f'PRAGMA table_xinfo({table})')]


def shape(c):
    k = columns(c, 'edges')
    made = [f"nullif({x},'')" for x in ('semantic_source', 'origin') if x in k]
    return f"coalesce({','.join(made + [repr('(none)')])})", 'view_gen = 0' if 'view_gen' in k else '1 = 1'


def go_links(path):
    """links that only the Go compiler check made, in the main copy"""
    c = ro(path)
    try:
        made, main = shape(c)
        return c.execute(f"SELECT count(*) FROM edges WHERE {main} AND {made} = 'go-types'").fetchone()[0]
    finally:
        c.close()


def edges(path):
    c = ro(path)
    try:
        made, main = shape(c)
        i = sys.intern
        return {(i(f), i(t), i(k), i(p), l): i(m) for f, t, k, p, l, m in c.execute(f'SELECT from_id, to_id, kind, file_path, line, {made} FROM edges WHERE {main}')}
    finally:
        c.close()


def nodes(path):
    c = ro(path)
    try:
        main = 'view_gen = 0' if 'view_gen' in columns(c, 'nodes') else '1 = 1'
        return dict(c.execute(f'SELECT id, kind FROM nodes WHERE {main}'))
    finally:
        c.close()


def repo_of(e):
    p = e[3] or e[0]
    return p.split('/', 1)[0] if '/' in p and '::' not in p.split('/', 1)[0] else '(outside)'


def compare(title, a_path, b_path, a='upgraded', b='fresh', examples=1, limit=40):
    """Links and symbols of the main copy in two stores. Prints kind, number and an example of every difference."""
    x, y = edges(a_path), edges(b_path)
    more, less = x.keys() - y.keys(), y.keys() - x.keys()
    total = {}
    for r in sorted({repo_of(e) for e in x} | {repo_of(e) for e in y}):
        kx, ky = Counter(e[2] for e in x if repo_of(e) == r), Counter(e[2] for e in y if repo_of(e) == r)
        dm, dl = Counter(e[2] for e in more if repo_of(e) == r), Counter(e[2] for e in less if repo_of(e) == r)
        total[r] = {a: sum(kx.values()), b: sum(ky.values()), f'only_{a}': sum(dm.values()), f'only_{b}': sum(dl.values())}
        show(f'LINKS {title} {r}:', total[r])
        for k in sorted(set(dm) | set(dl), key=lambda k: -(dm[k] + dl[k])):
            print(f'      {k:24} {a} {kx[k]:7,} {b} {ky[k]:7,}   only {a} {dm[k]:5,}   only {b} {dl[k]:5,}')
    for name, some, src in ((f'only {a}', more, x), (f'only {b}', less, y)):
        by = collections.defaultdict(list)
        for e in some:
            by[(repo_of(e), e[2], src[e])].append(e)
        for (r, k, m), es in sorted(by.items(), key=lambda z: -len(z[1]))[:limit]:
            for e in sorted(es)[:examples]:
                print(f'      {name}: {r} {k} made by {m}: {len(es)}, e.g. {e[0]} -> {e[1]} @{e[3]}:{e[4]}')
    other = Counter((repo_of(e), e[2], y[e], x[e]) for e in x.keys() & y.keys() if x[e] != y[e])
    for (r, k, m1, m2), n in other.most_common(12):
        print(f'      same link, other origin: {r} {k} {b}: {m1}, {a}: {m2}: {n}')
    nx, ny = nodes(a_path), nodes(b_path)
    for name, some, src in ((f'only {a}', nx.keys() - ny.keys(), nx), (f'only {b}', ny.keys() - nx.keys(), ny)):
        by = collections.defaultdict(list)
        for n in some:
            by[src[n]].append(n)
        for k, ns in sorted(by.items(), key=lambda z: -len(z[1]))[:12]:
            print(f'      symbols {name}: {k}: {len(ns)}, e.g. {sorted(ns)[0]}')
    sys.stdout.flush()
    return {'links': total, 'more': len(more), 'less': len(less), 'other_origin': sum(other.values()),
            'symbols_more': len(nx.keys() - ny.keys()), 'symbols_less': len(ny.keys() - nx.keys())}


def pick(path, repo, ranks=(0, 2, 5, 10, 25, 60, 120)):
    """a few functions of a repository, from the most used to rarely used ones"""
    rows = one(path, "SELECT e.to_id, n.name, count(*) c FROM edges e JOIN nodes n ON n.id = e.to_id AND n.view_gen = 0 WHERE e.view_gen = 0 AND e.kind IN ('calls', 'references') "
                     "AND n.kind IN ('function', 'method') AND n.repo_prefix = ? GROUP BY 1 ORDER BY c DESC, 1", repo)
    return [(rows[i][0], rows[i][1]) for i in ranks if i < len(rows)]


def rows_of(text):
    """the rows of an answer, without times and positions in the list"""
    rows = set()

    def walk(o, key):
        if isinstance(o, dict):
            f = o.get('from') or o.get('from_id') or o.get('id') or o.get('caller')
            if isinstance(f, str) and ('/' in f or '::' in f):
                rows.add((key, f, str(o.get('to') or o.get('to_id') or ''), str(o.get('file_path') or o.get('file') or ''), str(o.get('line') or o.get('start_line') or ''), str(o.get('kind') or ''), str(o.get('origin') or '')))
            for k, v in o.items():
                walk(v, k)
        elif isinstance(o, list):
            for v in o:
                walk(v, key)
    walk(json.loads(text), '')
    return rows


def ask(d, symbols, places):
    """{(place, tool, symbol): rows or the refusal}"""
    got = {}
    for place, where in places.items():
        for sid, name in symbols:
            for tool, args in (('get_callers', {'id': sid, 'depth': 1, 'limit': 500}), ('find_usages', {'id': sid, 'limit': 500}), ('search_symbols', {'query': name, 'limit': 20})):
                r = d.b.call(tool, args, where)
                try:
                    if r.rc:
                        raise ValueError
                    got[place, tool, sid] = rows_of(r.out)
                except ValueError:
                    got[place, tool, sid] = short(r, 200)
    return got


def compare_answers(title, x, y, a='upgraded', b='fresh', limit=30):
    same = diff = origin = refused = 0
    for k in sorted(x.keys() | y.keys()):
        p, q = x.get(k), y.get(k)
        if isinstance(p, str) or isinstance(q, str):
            refused += 1
            if p != q or refused <= 3:
                print(f'      refused {k}: {a}: {p if isinstance(p, str) else len(p or ())} | {b}: {q if isinstance(q, str) else len(q or ())}')
            continue
        if p == q:
            same += 1
            continue
        cut = lambda s: {r[:6] for r in s}
        if cut(p) == cut(q):
            origin += 1
            continue
        diff += 1
        if diff <= limit:
            m, l = sorted(cut(p) - cut(q)), sorted(cut(q) - cut(p))
            f = lambda r: f'{r[0]} {r[1]} {r[5]} @{r[3]}:{r[4]}'
            print(f'      answer differs {k}: {a} {len(p)} rows, {b} {len(q)} rows; only {a} {len(m)} {f(m[0]) if m else ""}; only {b} {len(l)} {f(l[0]) if l else ""}')
    s = {'asked': len(x.keys() | y.keys()), 'same': same, 'other_origin_only': origin, 'different': diff, 'refused': refused}
    show(f'ANSWERS {title}:', s)
    return s


def records(path):
    """contract records of the main copy: {repository: {version: number}}"""
    out = collections.defaultdict(dict)
    for r, v, n in one(path, 'SELECT repo_prefix, version, count(*) FROM generation_contract_boundary_receipt WHERE view_gen = 0 GROUP BY 1, 2'):
        out[r][v.rsplit('-', 1)[-1]] = n
    return dict(out)


def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()[:16]


class Mcp:
    """A small MCP client over `gortex mcp`"""

    def __init__(self, box, client, cwd, **extra):
        self.err = open(box.d / 'tmp' / f'mcp-{time.monotonic_ns()}.err', 'w+')
        self.p = subprocess.Popen(['gortex', 'mcp'], cwd=cwd, env=box.env(**extra), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, text=True, bufsize=1)
        self.q, self.n = queue.Queue(), 0
        threading.Thread(target=lambda: [self.q.put(l) for l in self.p.stdout], daemon=True).start()
        self.hello = self.ask('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': client, 'version': '1.0'}})
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def send(self, o):
        self.p.stdin.write(json.dumps(o) + '\n')
        self.p.stdin.flush()

    def wait(self, want, timeout=90):
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = json.loads(self.q.get(timeout=1))
            except (queue.Empty, ValueError):
                if self.p.poll() is not None:
                    break
                continue
            if want(m):
                return m
        return {'error': {'message': 'no answer in time', 'exit': self.p.poll()}}

    def ask(self, method, params, timeout=90):
        self.n += 1
        n = self.n
        self.send({'jsonrpc': '2.0', 'id': n, 'method': method, 'params': params})
        return self.wait(lambda m: m.get('id') == n, timeout)

    def tool(self, name, args, timeout=90):
        """(is it an error, text)"""
        m = self.ask('tools/call', {'name': name, 'arguments': args}, timeout)
        if 'error' in m:
            return True, json.dumps(m['error'])
        r = m.get('result', {})
        t = '\n'.join(c.get('text', '') for c in r.get('content', []) if c.get('type') == 'text')
        return bool(r.get('isError')), t or json.dumps(r.get('structuredContent', r))

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(10)
        except Exception:
            self.p.kill()
        self.err.seek(0)
        return self.err.read()
END_OF_LIB
cat > $U/t/links.py <<'END_OF_CASES'
from lib import *

REPOS = ['zap', 'hono', 'fastapi', 'template']
SAVED = {'zap': ('logger.go', '\nfunc upcheckZap() int { return 0 }\n'), 'hono': ('src/hono.ts', '\nexport function upcheckHono() { return 0 }\n'),
         'fastapi': ('fastapi/applications.py', '\n\ndef upcheckFastapi():\n    return 0\n'), 'template': ('backend/app/crud.py', '\n\ndef upcheckTemplate():\n    return 0\n')}
FRESH = 'cd ~/.gortex/store && rm -f store.sqlite store.sqlite-wal store.sqlite-shm'
bad = 0


def result(ok, text):
    global bad
    bad += not ok
    print('RESULT', 'ok  ' if ok else 'BAD ', text, flush=True)


def links(path, kind='co_change'):
    return {r[:4]: round(r[4], 6) for r in one(path, 'SELECT from_id, to_id, file_path, line, confidence FROM edges WHERE view_gen = 0 AND kind = ?', kind)}


def count(name, path):
    """prints and returns the links per repository"""
    out = {k: dict(sorted(Counter(l[0].split('/', 1)[0] for l in links(path, k)).items())) for k in ('co_change', 'semantically_related')}
    show(f'COUNT {name}:', out)
    return out


def equal(title, a, b, want=True):
    x, y = links(a), links(b)
    more, less, other = x.keys() - y.keys(), y.keys() - x.keys(), [k for k in x.keys() & y.keys() if x[k] != y[k]]
    text = f'{title}: {len(x)} co_change links against {len(y)} of the fresh index, only here {len(more)}, only there {len(less)}, other strength {len(other)}'
    for name, some in (('only here', more), ('only there', less), ('other strength', other)):
        for e in sorted(some)[:4]:
            print('     ', name, e)
    result(len(y) > 1000 and (not more and not less and not other) == want, text)


def told(d, repo, file):
    """what a user gets as an answer for a file"""
    r = d.b.call('find_co_changing_symbols', {'file_path': str(d.b.path(repo) / file), 'limit': 1000, 'refresh': False}, d.b.path(repo))
    try:
        j = json.loads(r.out)
    except ValueError:
        return {'refused': short(r, 200)}
    return {'total': j.get('total'), 'note': j.get('note'), 'mining': j.get('mining_in_progress'), 'rows': sorted((x['file'], x['score'], x['count']) for x in j.get('co_changing') or [])}


def answers(d, wait=0):
    """the answers for the saved files; waits until a history that is being mined is there"""
    end = time.time() + wait
    while True:
        got = {r: told(d, r, f) for r, (f, _) in SAVED.items()}
        if time.time() > end or not any(a.get('mining') or 'refused' in a for a in got.values()):
            break
        time.sleep(1)
    show(f'ANSWERS {d.tag} at {d.at()} s:', {r: {k: v for k, v in a.items() if k != 'rows' and v is not None} for r, a in got.items()})
    return got


def watch(d, seen, stop):
    """{repository: (seconds, links)}: when the store says that its history was mined"""
    while not stop.is_set():
        try:
            for r, n in one(d.b.store, "SELECT repo_prefix, coverage FROM enrichment_state WHERE provider = '__cochange__'"):
                seen.setdefault(r, (d.at(), int(n)))
        except sqlite3.Error:
            pass
        time.sleep(.05)


def mined(d, seen):
    """how long each history took: they are mined one after the other, from the end of the start's work"""
    at, out = d.timeline().get('start_work_done_at') or 0, {}
    for r, (t, n) in sorted(seen.items(), key=lambda x: x[1]):
        out[r] = {'took_s': round(t - at, 2), 'links': n}
        at = t
    show(f'MINED {d.tag}:', {'start_work_done_at': d.timeline().get('start_work_done_at'), 'all_done_at': at, 'histories': out})
    return out


def begin(b, tag, wait=600):
    d = Daemon(b, tag)
    if d.r.rc:
        raise Fail(f'{tag} did not start: {short(d.r, 600)}')
    seen, stop = {}, threading.Event()
    threading.Thread(target=watch, args=(d, seen, stop), daemon=True).start()
    first = answers(d, wait)
    time.sleep(.5)
    stop.set()
    mined(d, seen)
    say(tag, 'settled:', json.dumps(d.settle(tag, limit=900)))
    for s, m, j in d.log('co-change', 8, 300):
        pass
    return d, first


def box(name):
    b = Box(name, REPOS)
    (b.home / '.gortex').mkdir()
    (b.home / '.gortex/config.yaml').write_text('repos:\n' + ''.join(f'  - path: {b.path(r)}\n    name: {r}\n' for r in REPOS))
    return b


def done(d, name):
    d.stop()
    d.b.keep(name)
    show(f'SIZES {name}:', {**d.sizes(), 'reread': d.timeline().get('reread')})
    return count(name, d.b.snap(name))


def filled(b, version, name):
    b.install(version)
    d, _ = begin(b, name)
    return done(d, name)


def save(d):
    """saves one file in every repository and go.mod in zap, and waits until the new functions are found"""
    for r, (f, text) in SAVED.items():
        with open(d.b.path(r) / f, 'a') as h:
            h.write(text)
    with open(d.b.path('zap') / 'go.mod', 'a') as h:
        h.write('\n// a note\n')
    for r, (_, text) in SAVED.items():
        name, t = re.search(r'upcheck\w+', text)[0], time.time()
        while time.time() - t < 180:
            q = d.b.call('search_symbols', {'query': name}, d.b.path(r), 30)
            if q.rc == 0 and f'::{name}' in q.out:
                break
            time.sleep(.5)
        else:
            raise Fail(f'{name} was not found after its save')
    say('settled after the saves:', json.dumps(d.settle('saves', limit=300, hold=10)))


def unsave(b):
    for r in REPOS:
        b.git(b.path(r), 'checkout', '-q', '--', '.')


def way_back(b, version):
    """does indexing zap by hand bring back what the upgrade lost, and is its history mined again after that?"""
    b.use(f'{version}-up')
    b.install(version)
    fresh = b.snap(f'{version}-fresh')
    of = lambda path, kind: {k: v for k, v in links(path, kind).items() if k[0].startswith('zap/')}
    d, _ = begin(b, f'{version}-by-hand', 120)
    q = b.call('index_repository', {'path': str(b.path('zap'))}, b.path('zap'), 600)
    say('index_repository:', q.s, 's', short(q, 200))
    say('settled:', json.dumps(d.settle('by hand', limit=400, hold=10)))
    done(d, f'{version}-by-hand')
    x, y = of(b.snap(f'{version}-by-hand'), 'semantically_related'), of(fresh, 'semantically_related')
    result(q.rc == 0 and x.keys() == y.keys() and len(y) > 0, f'index_repository brings the semantically_related links of zap back: {len(x)} against {len(y)} of the fresh index')
    d, _ = begin(b, f'{version}-by-hand-later', 120)
    done(d, f'{version}-by-hand-later')
    equal(f'{version}: zap indexed by hand and another start', b.snap(f'{version}-by-hand-later'), fresh)


def asker(d, repo, symbols, stop, out):
    try:
        m, n = Mcp(d.b, 'check', d.b.path(repo)), 0
        while not stop.is_set():
            sid, name = symbols[n % len(symbols)]
            for tool, args in (('search_symbols', {'query': name, 'limit': 20}), ('find_usages', {'id': sid, 'limit': 100}), ('get_callers', {'id': sid, 'depth': 2, 'limit': 100})):
                t = d.at()
                wrong, text = m.tool(tool, args)
                out.append((t, d.at() - t, tool, repo, text[:200] if wrong else None))
            n += 1
            time.sleep(.02)
        m.close()
    except Exception as e:
        out.append((d.at(), 0, 'client', repo, repr(e)))


def waiting(b, version):
    """mines all histories in a start that has nothing else to do, and asks for code meanwhile and afterwards"""
    show('HISTORY:', {r: {'commits': int(b.git(b.path(r), 'rev-list', '--count', 'HEAD')), 'files': len(b.git(b.path(r), 'ls-files').splitlines())} for r in REPOS})
    symbols = {r: pick(b.snap(f'{version}-up'), r) for r in REPOS}
    while_mining, afterwards, took = [], [], collections.defaultdict(list)
    for n in range(3):
        b.use(f'{version}-up')
        b.install(version)
        c = sqlite3.connect(b.store)
        c.execute("DELETE FROM edges WHERE kind = 'co_change'")
        c.execute("DELETE FROM enrichment_state WHERE provider = '__cochange__'")
        c.commit()
        c.close()
        d = Daemon(b, f'{version}-mine-{n + 1}')
        if d.r.rc:
            raise Fail(f'{d.tag} did not start: {short(d.r, 600)}')
        seen, stop, out = {}, threading.Event(), []
        threads = [threading.Thread(target=watch, args=(d, seen, stop), daemon=True)] + [threading.Thread(target=asker, args=(d, r, symbols[r], stop, out), daemon=True) for r in REPOS]
        for t in threads:
            t.start()
        while len(seen) < len(REPOS) and d.at() < 300:
            time.sleep(.1)
        time.sleep(20)
        stop.set()
        for t in threads:
            t.join(100)
        for r, x in mined(d, seen).items():
            took[r].append(x['took_s'])
        begun, over = d.timeline().get('start_work_done_at') or 0, max([t for t, _ in seen.values()] or [0])
        while_mining += [x for x in out if x[0] + x[1] > begun and x[0] < over]
        afterwards += [x for x in out if x[0] >= over + 1]
        result(len(seen) == len(REPOS), f'{d.tag}: every history was mined again {seen}')
        d.stop()
    show('MINING one history, seconds in three starts:', dict(took))
    worst = {}
    for name, some in (('while histories are mined', while_mining), ('afterwards', afterwards)):
        for tool in ('search_symbols', 'find_usages', 'get_callers'):
            v = sorted(x[1] for x in some if x[2] == tool) or [0]
            worst[name] = max(worst.get(name, 0), v[-1])
            print(f'QUESTIONS {name}: {tool} n={len(v)} median {v[len(v) // 2] * 1000:.0f} ms p95 {v[int(len(v) * .95)] * 1000:.0f} ms max {v[-1] * 1000:.0f} ms')
    wrong = [x for x in while_mining + afterwards if x[4]]
    for x in wrong[:5]:
        print('      refused:', x)
    result(not wrong and len(while_mining) >= 30 and worst['while histories are mined'] < 2, f"questions about the code don't wait for the mine: the slowest took {worst['while histories are mined']:.2f} s meanwhile and {worst['afterwards']:.2f} s afterwards, {len(wrong)} refused")


def through(b, version, start, want):
    """upgrades the store <start>, compares it with a fresh index, saves, starts again and compares both again"""
    b.use(start)
    b.install(version)
    d, first = begin(b, f'{version}-up')
    done(d, f'{version}-up')
    b.use(start)
    b.install(version)
    say('fresh index:', short(b.sh(FRESH)))
    d, whole = begin(b, f'{version}-fresh')
    done(d, f'{version}-fresh')
    fresh = b.snap(f'{version}-fresh')
    # what a later start says: it reads the links of the store, which has none for files that are gone
    d, later = begin(b, f'{version}-fresh-later', 120)
    d.stop()
    say('rows that only the start that mined has:', {r: len(set(whole[r].get('rows', ())) - set(later[r].get('rows', ()))) for r in REPOS})
    equal(f'{version}: {start} upgraded', b.snap(f'{version}-up'), fresh, want)
    result((first == whole) == want, f'{version}: answers at the first start after the upgrade {"equal" if first == whole else "differ from"} those of a fresh index')

    for start in (f'{version}-fresh', f'{version}-up'):
        b.use(start)
        d = Daemon(b, f'{start}-save')
        say('settled:', json.dumps(d.settle('before the saves', limit=400, hold=8)))
        save(d)
        done(d, f'{start}-saved')
        equal(f'{start}, five files saved', b.snap(f'{start}-saved'), fresh, want)
        d, again = begin(b, f'{start}-again', 120)
        served = [j.get('file_relations') for _, m, j in d.events() if 'served from persisted edges' in m]
        done(d, f'{start}-again')
        result((again == later) == want, f'{start}: answers after the saves and another start {"equal" if again == later else "differ from"} those of the fresh index')
        if want:
            result(len(served) == 1, f'{start}: the start after the saves mined nothing again {served}')
        unsave(b)


if __name__ == '__main__':
    try:
        b = box('co')
        if sys.argv[1] == 'fix':
            filled(b, 'v0.64.14', 'old')
            through(b, 'new', 'old', True)
            waiting(b, 'new')
            way_back(b, 'new')
        else:
            filled(b, 'v0.64.13', 'older')
            filled(b, 'v0.64.14', 'older-up')
            b.use('older')
            b.sh(FRESH)
            old = filled(b, 'v0.64.14', 'old')
            equal('v0.64.13 upgraded to v0.64.14', b.snap('older-up'), b.snap('old'), False)
            d = Daemon(b, 'old-save')
            say('settled:', json.dumps(d.settle('before the saves', limit=400, hold=8)))
            before = answers(d)
            save(d)
            answers(d)
            done(d, 'old-saved')
            equal('v0.64.14, five files saved', b.snap('old-saved'), b.snap('old'), False)
            d, after = begin(b, 'old-again', 60)
            done(d, 'old-again')
            result(all(a['total'] == 0 and not a['note'] for a in after.values()), 'v0.64.14: after the saves and another start the answer for the saved files is empty, without a note')
            unsave(b)
            through(b, 'base', 'old', False)
    except Exception as e:
        import traceback
        traceback.print_exc()
        result(False, f'stopped: {e!r}')
    quit_all()
    sys.exit(bad > 0)
END_OF_CASES
python3 $U/t/links.py "$1" 2>&1; r=$?
[ $r = 0 ] || failed=1
}

case $PART in
1) tests ;;
2) daemons fix ;;
3) daemons control ;;
4) indexer ;;
esac
say "end of part $PART after $(clock), failed=$failed"
exit $failed
