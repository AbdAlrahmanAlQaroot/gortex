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
  go test "${race[@]}" "$@" -count=1 -timeout "$t" -run "$r" -json "$p" > /tmp/out.json 2> /tmp/err.txt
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
base=746e96d19785d982e2910d4c55bfa7d06675ab7d
ix=internal/indexer; mc=internal/mcp
if [ "$PART" = 1 ]; then
  compile_all() { go list -test ./... > /dev/null; }
  fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -l); echo "$f"; [ -z "$f" ]; }
  step "list every test package" compile_all
  step "gofmt" fmt
  step "vet indexer, first half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard1 ./$ix
  step "vet mcp, first half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard1 ./$mc
  p=$(names $ix/checkout_primary*_test.go $ix/checkout_text*_test.go $ix/checkout_coordinator_cap*_test.go $ix/checkout_lifecycle*_test.go $ix/checkout_idle*_test.go $ix/checkout_park*_test.go $ix/checkout_untrack*_test.go $ix/dependent_pin*_test.go $ix/base_advancement_fanout*_test.go $ix/startup_admission*_test.go)
  tests "indexer: worktree search, coordinators, primary, untrack" ./$ix 40m "^($p|TestDeltaWriterCapabilityChecklistIsComplete)\$"
else
  step "vet indexer, second half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard2 ./$ix
  step "vet mcp, second half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard2 ./$mc
  p=$(names $mc/view_search*_test.go $mc/view_bytes*_test.go $mc/view_request*_test.go $mc/explore_source_literal*_test.go $mc/search_symbols_content*_test.go)
  tests "mcp: search and views" ./$mc 40m "^($p)\$"
  tests "mcp: whole-tree checks" ./$mc 20m '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
  tests "resolver version" ./internal/resolver 10m '^TestResolverVersionIsPinned$'
fi
finish
