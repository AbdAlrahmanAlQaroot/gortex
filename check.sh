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
# One test about the reset of the write-ahead log failed once next to its neighbours:
# TestWriterTurnOutlastsOneOfTheOverlappingReads/read_fits. The same group, in turn on the commit before the changes and on this one.
st=internal/graph/store_sqlite
base=746e96d19785d982e2910d4c55bfa7d06675ab7d
here=$PWD
git worktree add -q --detach "$RUNNER_TEMP/base" $base || exit 1
group="^($(names $st/store_purge*_test.go $st/purge_cancel*_test.go $st/repository_base_drain*_test.go $st/repository_untrack*_test.go $st/repo_work*_test.go $st/retirement*_test.go $st/payload_generation*_test.go $st/payload_retirement*_test.go))\$"
for i in 1 2 3 4; do
  cd "$RUNNER_TEMP/base" && tests "before the changes, round $i" ./$st 20m "$group" -count=1
  cd "$here" && tests "this commit, round $i" ./$st 20m "$group" -count=1
done
finish
