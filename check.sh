# Shared part of the check scripts; pasted into each one.
set -uo pipefail
bad=0
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
say() { echo "== $(date -u +%T) $*"; }
step() { local n=$1; shift; say "$n"; if "$@"; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi; }
names() { grep -hoE '^func (Test[A-Za-z0-9_]+)' "$@" 2>/dev/null | awk '{print $2}' | sort -u | grep -v '^TestMain$' | paste -sd'|' -; }
# tests <label> <package> <timeout> <run pattern> [flags...]
tests() {
  local n=$1 p=$2 t=$3 r=$4; shift 4
  say "$n"
  go test "${race[@]}" -count=1 "$@" -timeout "$t" -run "$r" -json "$p" > /tmp/out.json 2> /tmp/err.txt
  local rc=$?
  python3 - "$n" "$rc" <<'PY'
import json, sys
label, rc = sys.argv[1], sys.argv[2]
status, out = {}, {}
other = []
for line in open('/tmp/out.json', errors='replace'):
    try:
        e = json.loads(line)
    except ValueError:
        other.append(line.rstrip()); continue
    t = e.get('Test')
    if e.get('Action') == 'output':
        out.setdefault(t, []).append(e.get('Output', ''))
    elif t and e.get('Action') in ('pass', 'fail', 'skip'):
        status[t] = e['Action']
top = {t: s for t, s in status.items() if '/' not in t}
count = lambda s: sum(1 for v in top.values() if v == s)
print(f"{label}: exit {rc}, passed {count('pass')}, failed {count('fail')}, skipped {count('skip')}")
for t, s in sorted(status.items()):
    if s == 'fail':
        print(f"--- FAILED {t}")
        print(''.join(out.get(t, []))[-6000:])
started = set(out) - {None}
for t in sorted(started - set(status)):
    print(f"--- NO RESULT {t}")
    print(''.join(out.get(t, []))[-3000:])
if rc != '0':
    print(''.join(out.get(None, []))[-6000:])
    print('\n'.join(other)[-3000:])
    print(open('/tmp/err.txt', errors='replace').read()[-6000:])
PY
  if [ $rc = 0 ]; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi
}
finish() { say "result: $bad"; exit $bad; }
st=internal/graph/store_sqlite; cg=cmd/gortex; ix=internal/indexer
base=746e96d19785d982e2910d4c55bfa7d06675ab7d
compile_all() { go list -test ./... > /dev/null; }
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
# The new test must fail when a step keeps its size.
without() {
  sed -i 's/r\.batch = nextSweepBatch(limit, int64(removed), time\.Since(started))/_, r.batch = started, limit/' $st/startup_orphan_advance.go
  git diff --stat | cat
  [ -n "$(git diff --name-only)" ] || return 1
  go test -count=1 -timeout 10m -run '^TestStartupOrphanShrinksAStepThatRanOutOfTime$' ./$st > /tmp/without.txt 2>&1
  local rc=$?
  git checkout -q -- $st
  grep -E 'Messages|--- |^(ok|FAIL)' /tmp/without.txt | head
  [ $rc != 0 ] && grep -q 'repeats a step that cannot end in time' /tmp/without.txt
}
step "list every test package" compile_all
step "gofmt" fmt
step "vet store and command" go vet ./$st ./$cg
tests "store: steps of the purge, ten times" ./$st 30m "^($(names $st/startup_orphan*_test.go))\$" -count=10
step "store: the new test fails without the new sizes" without
tests "store: purge, untrack, base drain, retirement, outstanding work" ./$st 60m "^($(names $st/store_purge*_test.go $st/purge_cancel*_test.go $st/repository_base_drain*_test.go $st/repository_untrack*_test.go $st/repo_work*_test.go $st/retirement*_test.go $st/payload_generation*_test.go $st/payload_retirement*_test.go))\$"
tests "command: cleanup after the start, five times" ./$cg 30m "^($(names $cg/daemon_orphan*_test.go))\$" -count=5
tests "indexer: cleanup" ./$ix 30m "^($(names $ix/startup_orphan*_test.go))\$"
finish
