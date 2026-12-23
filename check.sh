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
mc=internal/mcp
compile_all() { go list -test ./... > /dev/null; }
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
step "list every test package" compile_all
step "gofmt" fmt
step "vet mcp, first half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard1 ./$mc
step "vet mcp, second half" go vet -tags gortex_mcp_sharded,gortex_mcp_shard2 ./$mc
step "vet analysis" go vet ./internal/analysis
p=$(names $mc/detect*_test.go $mc/change_analysis*_test.go $mc/change_golden*_test.go $mc/analysis_diff*_test.go $mc/relation_freshness*_test.go $mc/impact*_test.go $mc/tool_deadline*_test.go $mc/contract_core_read_error*_test.go $mc/contract_core_exclusion*_test.go)
tests "mcp: detect, change analysis, freshness, deadlines" ./$mc 40m "^($p)\$"
tests "mcp: shared runs, ten times" ./$mc 30m '^(TestDetectSingleFlight.*|TestDetectFingerprint.*|TestDiffPrediction.*)$' -count=10
tests "mcp: whole-tree checks" ./$mc 20m '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
tests "analysis: diffs" ./internal/analysis 20m '^Test.*(Diff|Hunk|Untracked|Impact).*$'
finish
