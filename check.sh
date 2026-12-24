#!/bin/bash
# The text search in a linked worktree: a finished index stays valid when the main checkout's graph is written during the build and its list of files is the same.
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
# red <label> <run pattern>: these tests, and all their cases, have to fail now
red() {
  local n=$1 r=$2
  say "has to fail: $n"
  go test ${race[@]+"${race[@]}"} -count=1 -timeout 15m -run "$r" -json ./$ix > out.json 2> err.txt
  if $PY - <<'PY'
import json, sys
status, out = {}, []
for line in open('out.json', encoding='utf-8', errors='replace'):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if e.get('Test') and e.get('Action') in ('pass', 'fail', 'skip'):
        status[e['Test']] = e['Action']
    if e.get('Action') == 'output' and ('Error:' in e.get('Output', '') or 'expected' in e.get('Output', '')):
        out.append(e['Output'].strip())
leaves = [t for t in status if not any(o.startswith(t + '/') for o in status)]
for t in sorted(leaves):
    print(f'  {status[t]}: {t}')
print('  ' + ' | '.join(out[:6])[:600].encode('ascii', 'replace').decode())
if not leaves:
    print(open('err.txt', encoding='utf-8', errors='replace').read()[-3000:].encode('ascii', 'replace').decode())
sys.exit(0 if leaves and all(status[t] == 'fail' for t in leaves) else 1)
PY
  then echo "OK   fails without it: $n"; else echo "FAIL does not fail without it: $n"; bad=1; fi
  git checkout -q HEAD -- $ix
}
finish() { say "result: $bad"; exit $bad; }
ix=internal/indexer mc=internal/mcp
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
# The linter, in the version the CI uses.
lint() (
  dir=$(mktemp -d)
  version=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml)
  name="golangci-lint-$version-linux-amd64"
  cd "$dir" || exit 1
  for f in "$name.tar.gz" "golangci-lint-$version-checksums.txt"; do
    curl -sSfLO "https://github.com/golangci/golangci-lint/releases/download/v$version/$f" || exit 1
  done
  grep " $name.tar.gz\$" "golangci-lint-$version-checksums.txt" | sha256sum -c - && tar xzf "$name.tar.gz" || exit 1
  cd "$OLDPWD" || exit 1
  GOMEMLIMIT=9GiB "$dir/$name/golangci-lint" run --timeout=15m ./$ix/... ./$mc/...
)
if [ "$PART" = 1 ]; then
  [ "${RUNNER_OS:-}" = Windows ] || step "gofmt" fmt
  [ "${RUNNER_OS:-}" = Windows ] || step "golangci-lint" lint
  step "vet" go vet ./$ix ./$mc
  tests "writes in the main checkout during the build, five times" ./$ix 30m "$(names $ix/checkout_text_enriched_test.go)" -count=5
  tests "a route that keeps changing, five times" ./$ix 30m "$(names $ix/checkout_text_changing_route_test.go)" -count=5
  tests "the tests for text search, parking and base changes" ./$ix 60m "$(names $ix/checkout_text_*_test.go $ix/checkout_park_test.go $ix/checkout_primary_install_race_test.go $ix/checkout_coordinator_cap_test.go $ix/checkout_selection_priority_test.go $ix/checkout_modes_test.go $ix/checkout_committed_parent_test.go $ix/dependent_pin*_test.go)"
  tests "the tests for searches in worktrees" ./$mc 60m "$(names $mc/view_search*_test.go $mc/view_request*_test.go $mc/view_bytes_coherence*_test.go $mc/tools_search_text*_test.go $mc/source_request*_test.go)"
  # HEAD is this script, HEAD~1 the check of the list after a build
  git checkout -q HEAD~2 -- $ix/checkout_text_search.go $ix/checkout_text_restart.go
  red "the index stays valid when only the graph changed" '^TestTextIndexStaysValidWhileTheMainCheckoutIsEnriched$'
  $PY - $ix/checkout_text_search.go <<'PY'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
old = 'if !slices.Equal(now.paths(), paths) {'
assert s.count(old) == 1
open(sys.argv[1], 'w', encoding='utf-8', newline='\n').write(s.replace(old, 'if false && !slices.Equal(now.paths(), paths) {'))
PY
  red "the index is built again when the list changed" '^TestTextIndexIsBuiltAgainWhenTheListOfFilesHasChanged$'
  finish
fi
