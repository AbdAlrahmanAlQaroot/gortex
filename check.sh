#!/bin/bash
# #2741 merged into the last bundle: a Go import binds to its module, not to a folder with the same last name.
# Part 1: its tests, counter-check, the related tests of both packages, vet, formatting.
# Parts 2 to 5: where the Go imports of a real project lead before and after the change, compared with `go list`.
set -uo pipefail
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
bad=0
say(){ if [ "$1" = 0 ]; then echo "RESULT ok $2"; else echo "RESULT BAD $2"; bad=1; fi; }
grep -m1 'model name' /proc/cpuinfo
new=$(git rev-parse HEAD^) old=$(git rev-parse HEAD^^1)
git log --no-walk --format='%h %s' "$old" "$new"
git merge-base --is-ancestor 9d46329b513575771c48980dc40b7a62f98ca432 "$new" || { echo "RESULT BAD the change is not in the tested commit"; exit 1; }
git merge-base --is-ancestor 9d46329b513575771c48980dc40b7a62f98ca432 "$old" && { echo "RESULT BAD the change is in the older commit too"; exit 1; }
if [ "${PART:-1}" = 1 ]; then
  [ -z "$(gofmt -l internal/indexer internal/resolver)" ]; say $? formatting
  go vet ./internal/indexer ./internal/resolver ./internal/mcp; say $? "go vet"
  tests='TestGoImportBindsOnlyToItsModule|TestGoImportOfTrackedRepositoryIgnoresOwnFolder|TestGoImportBindingSurvivesIncrementalBuild|TestGoPackageOwnershipUsesFullImmutableManifestAuthority|TestGoPackageOwnershipCancellationPublishesNoPartialMap|TestGoPackageOwnershipFollowsReplacementsAndWorkspace'
  go test -race -count=3 -run "^($tests)\$" -v ./internal/indexer > new.log 2>&1; code=$?
  n=$(grep -cE '^--- PASS' new.log); [ $code = 0 ] && [ "$n" = 18 ]; say $? "the tests of the change, 3 times each, $n of 18 passed"
  [ $code = 0 ] || grep -B 30 -- '--- FAIL' new.log | tail -80
  go test -race -timeout 40m ./internal/resolver > resolver.log 2>&1; code=$?; tail -2 resolver.log
  [ $code = 0 ] || grep -E '^\s*--- FAIL|panic:' resolver.log | head -20; say $code "all tests of internal/resolver"
  go test -timeout 50m -run 'Go|Import|Module|Ownership|Workspace|Argument|Package|Cross|Late|Start|Rebind|Incremental' -v ./internal/indexer > indexer.log 2>&1; code=$?
  [ $code = 0 ] || grep -E '^\s*--- FAIL|panic:' indexer.log | head -20; say $code "the related tests of internal/indexer, $(grep -cE '^--- PASS' indexer.log) passed"
  git checkout -q "$old" -- internal/indexer/go_package_ownership_indexer.go internal/resolver/go_package_ownership.go && git rm -q --cached internal/indexer/go_build_context.go && rm internal/indexer/go_build_context.go
  go test -run '^(TestGoImportBindsOnlyToItsModule|TestGoImportOfTrackedRepositoryIgnoresOwnFolder)$' -v ./internal/indexer > counter.log 2>&1
  f=$(grep -cE '^ +--- FAIL' counter.log) g=$(grep -cE '^--- FAIL' counter.log); [ "$g" = 2 ]; say $? "without the change $g of 2 tests fail, $f cases"
  [ "$g" = 2 ] || tail -40 counter.log
  [ $bad = 0 ] && echo "RESULT all good"; exit $bad
fi
case $PART in
  2) project=prometheus/prometheus at=09044a3c117f4690a75518ae0ef591a9c7181939 ;;
  3) project=zzet/gortex at=$new ;;
  4) project=open-telemetry/opentelemetry-collector at=1e2d244b90460b3b4360c9708497de487edf46bd ;;
  5) project=kubernetes/kubernetes at=9edcffcde5595e8a5b1a35f88c421764e575afce ;;
esac
out=${RUNNER_TEMP:-/tmp}/imports; mkdir -p "$out/project"; root=$out/project
git -C "$root" init -q && git -C "$root" fetch -q --depth 1 "https://github.com/$project" "$at" && git -C "$root" checkout -q --detach FETCH_HEAD || { echo "RESULT BAD fetch of $project"; exit 1; }
git -C "$root" log -1 --format="$project %h %cs"
echo "go.mod files $(git -C "$root" ls-files | grep -cE '(^|/)go\.mod$'), go.work files $(git -C "$root" ls-files | grep -cE '(^|/)go\.work$'), replace lines $(git -C "$root" ls-files | grep -E '(^|/)go\.(mod|work)$' | sed "s|^|$root/|" | xargs cat | grep -c '=>')"
go build -o "$out/after" ./cmd/gortex || { echo "RESULT BAD build after"; exit 1; }
git worktree add -q --detach "$out/src" "$old" && (cd "$out/src" && go build -o "$out/before" ./cmd/gortex) || { echo "RESULT BAD build before"; exit 1; }
cat > "$out/index.py" <<'EOF'
# usage: index.py <program> <project> <folder>   indexes a project with a daemon, without the type checker, and leaves the store
import json, os, signal, subprocess, sys, time
program, project, folder = sys.argv[1:4]
for d in ('home', 'config/gortex', 'cache', 'data', 'runtime', 'tmp'):
    os.makedirs(f'{folder}/{d}')
subprocess.run(['cp', '-R', project, f'{folder}/repo'], check=True)
env = {k: v for k, v in os.environ.items() if not k.startswith(('GORTEX_', 'GIT_', 'GITHUB_', 'RUNNER_', 'ACTIONS_', 'CGO_')) and k not in ('GOFLAGS', 'PART')}
env.update(HOME=f'{folder}/home', XDG_CONFIG_HOME=f'{folder}/config', XDG_CACHE_HOME=f'{folder}/cache', XDG_DATA_HOME=f'{folder}/data',
           XDG_RUNTIME_DIR=f'{folder}/runtime', TMPDIR=f'{folder}/tmp', GORTEX_DAEMON_SOCKET=f'{folder}/d.sock', GORTEX_GO_TYPES='0',
           GORTEX_DAEMON_PIDFILE=f'{folder}/daemon.pid', GORTEX_DAEMON_LOGFILE=f'{folder}/daemon.log', GORTEX_POTION_DOWNLOAD='0')
with open(f'{folder}/config/gortex/config.yaml', 'w') as f:
    json.dump({'repos': [{'path': f'{folder}/repo', 'name': 'corpus'}]}, f)
log, tick = f'{folder}/stderr.log', os.sysconf('SC_CLK_TCK')
daemon = subprocess.Popen([program, 'daemon', 'start', '--backend-path', f'{folder}/store.db'], cwd=folder, env=env,
                          stdout=open(f'{folder}/stdout.log', 'w'), stderr=open(log, 'w'))
began, last, busy, done = time.time(), 0, time.time(), False
while time.time() - began < 70 * 60:
    time.sleep(1)
    if daemon.poll() is not None:
        print(open(log, errors='replace').read()[-3000:])
        sys.exit(f'ended with {daemon.returncode}')
    fields = open(f'/proc/{daemon.pid}/stat').read().rsplit(')', 1)[1].split()
    used = (int(fields[11]) + int(fields[12])) / tick
    if used - last > .1:
        busy = time.time()
    last = used
    done = 'daemon: enrichment complete' in open(log, errors='replace').read()
    if done and time.time() - busy > 20:
        break
print(f'TIME {"finished" if done else "NOT finished"} after {busy - began:.0f} s, {last:.0f} s of processor time')
daemon.send_signal(signal.SIGTERM)
daemon.wait(timeout=300)
sys.exit(not done)
EOF
cat > "$out/compare.py" <<'EOF'
# usage: compare.py <project> before=<store> after=<store>
# The right folder of an import is what `go list` says in the module of the importing file.
import collections, os, re, sqlite3, subprocess, sys
project = os.path.realpath(sys.argv[1])
stores = dict(a.split('=', 1) for a in sys.argv[2:])
Counter, isfile, join, dirname = collections.Counter, os.path.isfile, os.path.join, os.path.dirname
say = lambda *a: print(*a, flush=True)
text = {}


def lines(file):
    if file not in text:
        try:
            text[file] = open(join(project, file), encoding='utf-8', errors='replace').read().split('\n')
        except OSError:
            text[file] = []
    return text[file]


def module(file):
    d = dirname(file)
    while d and not isfile(join(project, d, 'go.mod')):
        d = dirname(d)
    return d


def imported(file, line):
    """(alias, path) of the import on a line"""
    row = lines(file)[line - 1] if 0 < line <= len(lines(file)) else ''
    m = re.match(r'\s*(?:import\s+)?([\w.]+\s+)?"([^"]+)"', row)
    return ((m.group(1) or '').strip(), m.group(2)) if m else None


cut = lambda s: s[7:] if s.startswith('corpus/') else s
OUT = ('external', 'stdlib::', 'dep::', 'builtin::', 'module::', 'ext::', 'unresolved::')
outside = lambda to: to.startswith(OUT) or '::external' in to
rows, calls = {}, {}
for name, store in stores.items():
    c = sqlite3.connect(f'file:{store}?mode=ro', uri=True)
    rows[name] = collections.defaultdict(set)
    for to, file, line in c.execute("select to_id, file_path, line from edges where kind = 'imports' and file_path like '%.go'"):
        file = cut(file)
        if '/testdata/' not in file and imported(file, line):
            rows[name][file, line].add(cut(to))
    calls[name] = collections.defaultdict(set)
    for to, file, line in c.execute("select to_id, file_path, line from edges where kind = 'calls' and file_path like '%.go'"):
        calls[name][cut(file), line, cut(to).split('::')[-1].rsplit('.', 1)[-1]].add(cut(to))
wanted = collections.defaultdict(set)
for places in rows.values():
    for file, line in places:
        wanted[module(file)].add(imported(file, line)[1])
# Imports for the calls below are looked up in the same table.
for file in {f for places in calls.values() for f, _, _ in places}:
    for n, row in enumerate(lines(file)[:400], 1):
        if '"' in row and imported(file, n):
            wanted[module(file)].add(imported(file, n)[1])
truth = {}
for m, paths in wanted.items():
    paths = sorted(p for p in paths if p != 'C')
    for k in range(0, len(paths), 200):
        r = subprocess.run(['go', 'list', '-e', '-f', '{{.ImportPath}}|{{.Dir}}|{{.Standard}}', *paths[k:k + 200]], cwd=join(project, m), capture_output=True, text=True,
                           env={k: v for k, v in os.environ.items() if k not in ('GOFLAGS', 'CGO_CFLAGS', 'CGO_CXXFLAGS')} | {'GOTOOLCHAIN': 'auto'})
        for row in r.stdout.split('\n'):
            if row.count('|') == 2:
                path, folder, _ = row.split('|')
                folder = os.path.relpath(os.path.realpath(folder), project) if folder else '..'
                truth[m, path] = None if folder.startswith('..') or folder.split('/')[0] == 'vendor' or '/vendor/' in folder else folder.removeprefix('.')
        if r.returncode:
            say(f'go list in {m or "."}: exit {r.returncode}', r.stderr[-300:].replace('\n', ' '))
say(f'COUNTS {len(truth)} pairs of module and import path, {sum(v is not None for v in truth.values())} of them in the project')


def verdict(file, line, targets):
    want = truth.get((module(file), imported(file, line)[1]), '?')
    if want == '?':
        return 'not known to go list'
    inside = {dirname(t.split('::')[0]) for t in targets if not outside(t)}
    if want is None:
        return 'outside, linked into the project' if inside else 'outside, right'
    return 'inside, right' if inside == {want} else 'inside, right and wrong' if want in inside else 'inside, wrong folder' if inside else 'inside, LOST'


judged = {n: {p: verdict(*p, t) for p, t in places.items()} for n, places in rows.items()}
for name in stores:
    say(f'COUNTS {name}: {len(judged[name])} imports;', ', '.join(f'{k}: {v}' for k, v in sorted(Counter(judged[name].values()).items())))
before, after = judged['before'], judged['after']
moves = Counter((before.get(p, 'no link'), after.get(p, 'no link')) for p in before.keys() | after.keys() if before.get(p) != after.get(p))
for (a, b), n in moves.most_common():
    say(f'MOVED {n}: {a} -> {b}')
shown = Counter()
for p in sorted(before.keys() | after.keys()):
    move = before.get(p, 'no link'), after.get(p, 'no link')
    if move[0] != move[1] and shown[move] < (40 if 'right' in move[0] and move[0] != 'inside, right and wrong' else 5):
        shown[move] += 1
        say(f'EXAMPLE {move[0]} -> {move[1]} | {p[0]}:{p[1]} {imported(*p)[1]} | {sorted(rows["before"].get(p, ()))[:2]} | {sorted(rows["after"].get(p, ()))[:2]}')
worse = sum(n for (a, b), n in moves.items() if a in ('inside, right', 'outside, right'))


def package(file, line, name):
    """The right folder of a call alias.Name( on this line, '?' if it can't be told from the text"""
    row = lines(file)[line - 1] if 0 < line <= len(lines(file)) else ''
    aliases = set(re.findall(r'(?<![\w.)\]])(\w+)\.' + re.escape(name) + r'\b', row))
    if len(aliases) != 1:
        return '?'
    alias, found = aliases.pop(), set()
    for n, text in enumerate(lines(file)[:400], 1):
        i = imported(file, n) if '"' in text else None
        if i:
            last = [x for x in i[1].split('/') if not re.fullmatch(r'v\d+', x)][-1:]
            if i[0] == alias or not i[0] and last and alias in (last[0], last[0].removeprefix('go-'), last[0].removesuffix('-go'), re.sub(r'\.v\d+$', '', last[0])):
                found.add(truth.get((module(file), i[1]), '?'))
    return found.pop() if len(found) == 1 else '?'


changes, examples = Counter(), Counter()
places = calls['before'].keys() | calls['after'].keys()
by_line = collections.defaultdict(lambda: ([], []))
for p in places:
    a, b = calls['before'].get(p, set()), calls['after'].get(p, set())
    if a != b:
        want = package(*p)
        folder = lambda ts: {dirname(t.split('::')[0]) for t in ts if not outside(t)}
        state = lambda ts: 'no link' if not ts else '?' if want == '?' else (('right' if not folder(ts) else 'WRONG') if want is None else ('right' if folder(ts) == {want} else 'WRONG' if folder(ts) else 'open or outside'))
        key = state(a), state(b)
        changes[key] += 1
        if examples[key] < 12:
            examples[key] += 1
            say(f'CALL {key[0]} -> {key[1]} | {p[0]}:{p[1]} {p[2]} | {sorted(a)[:2]} | {sorted(b)[:2]}')
say(f'COUNTS calls before {sum(map(len, calls["before"].values()))}, after {sum(map(len, calls["after"].values()))}; changed places:', ', '.join(f'{a} -> {b}: {n}' for (a, b), n in changes.most_common()) or 'none')
good = lambda j: sum(v in ('inside, right', 'outside, right') for v in j.values())
say(f'RESULT {"ok" if not worse and good(after) >= good(before) and len(after) else "BAD"} imports right before {good(before)}, after {good(after)} of {len(after)}; right before and not after: {worse}; calls right before and not after: {sum(n for (a, b), n in changes.items() if a == "right" and b != "right")}')
sys.exit(bool(worse) or not after)
EOF
for name in before after; do
  python3 -I "$out/index.py" "$out/$name" "$root" "$out/index-$name" > "$out/$name.txt" 2>&1; code=$?
  tail -3 "$out/$name.txt" | cut -c1-600 | sed "s/^TIME /TIME $name: /"; say $code "$project, index $name"
  rm -rf "$out/index-$name/repo"
done
[ $bad = 0 ] && { python3 -I "$out/compare.py" "$root" "before=$out/index-before/store.db" "after=$out/index-after/store.db" || bad=1; }
[ $bad = 0 ] && echo "RESULT $project: all good"; exit $bad
