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
base=746e96d19785d982e2910d4c55bfa7d06675ab7d
mc=internal/mcp; ix=internal/indexer; st=internal/graph/store_sqlite; cg=cmd/gortex; dm=internal/daemon
compile_all() { go list -test ./... > /dev/null; }
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
if [ "$PART" = 1 ]; then
  step "list every test package" compile_all
  step "gofmt" fmt
  step "vet command, daemon and store" go vet ./$cg ./$dm ./internal/graph ./$st
  tests "store: cleanup steps, purge, untrack, outstanding work" ./$st 40m "^($(names $st/startup_orphan*_test.go $st/repository_base_drain*_test.go $st/repository_untrack*_test.go $st/store_purge*_test.go $st/purge_cancel*_test.go $st/repo_work*_test.go))\$"
  tests "command: cleanup after the start, ten times" ./$cg 30m "^($(names $cg/daemon_orphan*_test.go))\$" -count=10
  tests "command: start, first copies, loads, untracks" ./$cg 60m "^($(names $cg/daemon_warmup*_test.go $cg/daemon_startup*_test.go $cg/daemon_held*_test.go $cg/daemon_known*_test.go $cg/daemon_initial*_test.go $cg/daemon_dedicated*_test.go $cg/daemon_compact*_test.go $cg/daemon_failed_repo*_test.go $cg/daemon_prefix_collision*_test.go $cg/daemon_freshness*_test.go))\$"
  tests "command: status" ./$cg 30m "^($(names $cg/daemon_status*_test.go $cg/daemon_controller*_test.go))\$"
else
  step "vet indexer, first half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard1 ./$ix
  step "vet indexer, second half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard2 ./$ix
  tests "indexer: cleanup, lifecycle, repository lanes" ./$ix 60m "^($(names $ix/startup_orphan*_test.go $ix/output_generation_authority*_test.go $ix/checkout_lifecycle*_test.go $ix/repository_*_test.go $ix/bare_owner*_test.go))\$"
  tests "indexer: whole-tree check" ./$ix 20m '^TestDeltaWriterCapabilityChecklistIsComplete$'
  tests "resolver: version" ./internal/resolver 20m '^TestResolverVersionIsPinned$'
  step "vet mcp, first half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard1 ./$mc
  step "vet mcp, second half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard2 ./$mc
  tests "mcp: whole-tree checks" ./$mc 20m '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
  tests "mcp: every test file that the batch changes" ./$mc 60m "^($(git diff --name-only --diff-filter=AM "$base" HEAD -- $mc | grep _test.go | xargs grep -hoE '^func (Test[A-Za-z0-9_]+)' | awk '{print $2}' | sort -u | paste -sd'|' -))\$"
fi
finish
