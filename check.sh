export PART=2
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
base=45bdfe14132e5c825b48996a12efef4783aace3f
mc=internal/mcp; ix=internal/indexer; cg=cmd/gortex
late='^(TestRepositoryAddedDuringStartupGetsItsLinks|TestStartupWithoutLateRepositoryRepeatsNoPass|TestStartupStoppedBeforeALateRepositoryIsDone|TestTwoRepositoriesAddedDuringStartup)$'
compile_all() { go list -test ./... > /dev/null; }
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
if [ "$PART" = 1 ]; then
  step "list every test package" compile_all
  step "gofmt" fmt
  step "vet command" go vet ./$cg
  step "vet indexer, first half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard1 ./$ix
  step "vet indexer, second half" go vet -tags gortex_indexer_sharded,gortex_indexer_shard2 ./$ix
  tests "command: repositories added during the start, five times" ./$cg 40m "$late" -count=5
  # Counter-proof: the same tests without the change. All but the one without an added repository must fail.
  mkdir -p /tmp/without && git archive "$base" | tar -x -C /tmp/without && cp $cg/daemon_warmup_late_repos_test.go /tmp/without/$cg/
  say "counter-proof: the same tests on the base"
  (cd /tmp/without && go test "${race[@]}" -count=1 -timeout 30m -run "$late" -v ./$cg 2>&1 | grep -E '^(=== RUN|--- |    --- |ok|FAIL|panic|.*cannot|.*undefined)' | tee /tmp/without.txt)
  for t in TestRepositoryAddedDuringStartupGetsItsLinks TestStartupStoppedBeforeALateRepositoryIsDone TestTwoRepositoriesAddedDuringStartup; do step "fails without the change: $t" grep -q "^--- FAIL: $t " /tmp/without.txt; done
  step "passes without the change: TestStartupWithoutLateRepositoryRepeatsNoPass" grep -q '^--- PASS: TestStartupWithoutLateRepositoryRepeatsNoPass ' /tmp/without.txt
  step "install the linter" go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0
  step "lint" env GOMEMLIMIT=9GiB "$(go env GOPATH)/bin/golangci-lint" run --timeout 30m ./$ix/... ./$cg/...
  tests "command: start, loads, untracks, first copies" ./$cg 60m "^($(names $cg/daemon_warmup*_test.go $cg/daemon_state*_test.go $cg/daemon_startup*_test.go $cg/daemon_failed_repo*_test.go $cg/daemon_held*_test.go $cg/daemon_controller*_test.go $cg/warmup_*_test.go))\$"
else
  tests "indexer: batch mode, owed passes, resolve, recovery" ./$ix 60m "^($(grep -lE 'BeginParallelBatch|EndBatch|ResetBatch|beginDeferredPasses|RunDeferredPasses|RunPreEnrichResolve|ResolveRecoveredRepo|StartupLinksPending|RelationsPending|warmResolution|RepoWorkDeferredPasses' $ix/*_test.go | xargs grep -hoE '^func (Test[A-Za-z0-9_]+)' | awk '{print $2}' | grep -v '^TestMain$' | sort -u | paste -sd'|' -))\$"
  tests "indexer: whole-tree check" ./$ix 20m '^TestDeltaWriterCapabilityChecklistIsComplete$'
  tests "resolver: version" ./internal/resolver 20m '^TestResolverVersionIsPinned$'
  step "vet mcp, first half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard1 ./$mc
  step "vet mcp, second half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard2 ./$mc
  tests "mcp: whole-tree checks" ./$mc 20m '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
  tests "mcp: deletes, answers during the start" ./$mc 40m "^($(names $mc/unresolved_references*_test.go $mc/safe_delete*_test.go $mc/tools_safe_delete*_test.go $mc/warmup*_test.go))\$"
fi
finish
