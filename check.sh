#!/bin/bash
# The text search in a linked worktree: the first one after a daemon restart, and one while the worktree is built again.
# The tests.
set -uo pipefail
bad=0
PY=python3 race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
[ "${RUNNER_OS:-}" = Windows ] && PY=python race=()
base=042ba02dbed203c502f6248f81b85f67c9e8772b
say() { echo "== $(date -u +%T) $*"; }
step() { local n=$1; shift; say "$n"; if "$@"; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi; }
names() { echo "^($(grep -hoE '^func (Test[A-Za-z0-9_]+)' "$@" | awk '{print $2}' | sort -u | grep -v '^TestMain$' | paste -sd'|' -))\$"; }
# tests <label> <package> <timeout> <run pattern> [flags...]
tests() {
  local n=$1 p=$2 t=$3 r=$4; shift 4
  say "$n"
  go test ${race[@]+"${race[@]}"} -count=1 "$@" -timeout "$t" -run "$r" -json "$p" > out.json 2> err.txt
  local rc=$?
  $PY - "$n" "$rc" <<'PY'
import json, sys
label, rc = sys.argv[1], sys.argv[2]
status, out, took, other = {}, {}, {}, []
for line in open('out.json', encoding='utf-8', errors='replace'):
    try:
        e = json.loads(line)
    except ValueError:
        other.append(line.rstrip()); continue
    t = e.get('Test')
    if e.get('Action') == 'output':
        out.setdefault(t, []).append(e.get('Output', ''))
    elif t and e.get('Action') in ('pass', 'fail', 'skip'):
        if status.get(t) != 'fail':
            status[t] = e['Action']
        took[t] = max(took.get(t, 0), e.get('Elapsed', 0))
top = {t: s for t, s in status.items() if '/' not in t}
count = lambda s: sum(1 for v in top.values() if v == s)
print(f"{label}: exit {rc}, passed {count('pass')}, failed {count('fail')}, skipped {count('skip')}")
print('  longest: ' + ', '.join(f'{t} {took[t]:.1f} s' for t in sorted(top, key=took.get, reverse=True)[:6]))
show = lambda t, n: print(''.join(out.get(t, []))[-n:].encode('ascii', 'replace').decode())
for t, s in sorted(status.items()):
    if s == 'fail':
        print(f"--- FAILED {t}"); show(t, 6000)
for t in sorted((set(out) - {None}) - set(status)):
    print(f"--- NO RESULT {t}"); show(t, 3000)
if rc != '0':
    show(None, 6000)
    print('\n'.join(other)[-3000:].encode('ascii', 'replace').decode())
    print(open('err.txt', encoding='utf-8', errors='replace').read()[-6000:].encode('ascii', 'replace').decode())
PY
  if [ $rc = 0 ]; then echo "OK   $n"; else echo "FAIL $n"; bad=1; fi
}
finish() { say "result: $bad"; exit $bad; }
ix=internal/indexer mc=internal/mcp
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
if [ "$PART" = 1 ]; then
  [ "${RUNNER_OS:-}" = Windows ] || step "gofmt" fmt
  step "vet" go vet ./$ix ./$mc
  tests "the new tests, five times" ./$ix 30m "$(names $ix/checkout_text_first_look_test.go)" -count=5
  tests "a route that keeps changing, five times" ./$ix 30m "$(names $ix/checkout_text_changing_route_test.go)" -count=5
  tests "a commit while parked, five times" ./$mc 30m "$(names $mc/view_search_text_parked_commit_test.go)" -count=5
  tests "the view the answer is read through, five times" ./$mc 30m "$(names $mc/view_search_text_first_look_test.go)" -count=5
  tests "the tests for text search, parking and base changes" ./$ix 60m "$(names $ix/checkout_text_*_test.go $ix/checkout_park_test.go $ix/checkout_primary_install_race_test.go $ix/checkout_coordinator_cap_test.go $ix/checkout_selection_priority_test.go $ix/checkout_modes_test.go)"
  tests "the tests for searches in worktrees" ./$mc 60m "$(names $mc/view_search*_test.go $mc/view_request*_test.go $mc/view_bytes_coherence*_test.go $mc/tools_search_text*_test.go $mc/source_request*_test.go)"
  finish
fi
