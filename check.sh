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
base=3f3461353eda7fd2fde139bdf2a7c42465002e15
cg=cmd/gortex
fmt() { local f; f=$(git diff --name-only --diff-filter=AM "$base" HEAD -- '*.go' | xargs gofmt -d); echo "$f"; [ -z "$f" ]; }
new='TestUntrackOfflineUnknownPathLeavesConfigUnchanged TestUntrackOfflineUnresolvablePrefixLeavesConfigUnchanged TestUntrackOfflineConfigRemovalLogIsExactlyOnce TestRunUntrackRepeatIsNotTracked TestRunUntrackPrefixOfTrackedRepository TestUntrackConfiguredRootNeedsLoadedProof'
same='TestUntrackOfflineRemovesOnlyTrackedAbsolutePath TestRunUntrackConfiguredUnloadedReloads'
either() { echo "^($(echo "$@" | tr ' ' '|'))\$"; }

# The real program in a terminal: exit codes, texts and the banner.
session() (
  label=$1 bin=$2 w=/tmp/s-$1
  mkdir -p "$w"/{home,run,out} "$w"/repos/{api,web} "$w"/plain/nested "$w"/outer/inner
  export HOME=$w/home XDG_CONFIG_HOME=$w/home/config XDG_DATA_HOME=$w/home/data XDG_CACHE_HOME=$w/home/cache XDG_STATE_HOME=$w/home/state
  export GORTEX_AUTOSTART=off GORTEX_DAEMON_SOCKET=$w/run/s GORTEX_DAEMON_PIDFILE=$w/run/p TERM=xterm COLUMNS=200
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  for r in repos/api repos/web outer outer/inner; do
    printf 'package main\n\nfunc main() {}\n' > "$w/$r/main.go"
    git -C "$w/$r" init -q -b main && git -C "$w/$r" add main.go && git -C "$w/$r" commit -q -m first
  done
  printf 'package plain\n' > "$w/plain/a.go"; printf 'package nested\n' > "$w/plain/nested/b.go"
  run() {
    echo "[$label] \$ gortex $*" | sed "s#$w#~#g"
    script -qec "timeout --foreground 120 $bin $*" /dev/null < /dev/null | sed -E -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\r//g' -e '/^ *$/d' -e "s#$w#~#g" -e 's/^/    /'
    echo "    exit code ${PIPESTATUS[0]}"
  }
  listed() { grep -c "$w/$1\$" "$XDG_CONFIG_HOME"/gortex/config.yaml; }
  gone() { for _ in $(seq 150); do [ "$(listed "$1")" = 0 ] && break; sleep 0.2; done; echo "    config lists ~/$1: $(listed "$1") times"; }
  cd "$w/out" || exit 1
  echo "[$label] ##### without a daemon"
  run track "$w/repos/api"; run track "$w/repos/web"
  run untrack "$w/repos/api"; run untrack "$w/repos/api"; run untrack api; run untrack web; run untrack "$w/repos/webb"
  echo "[$label] ##### with a daemon"
  "$bin" daemon start --detach > /dev/null 2>&1; echo "    start: $?"
  run track "$w/repos/api" --wait
  run untrack api
  run untrack "$w/repos/api" --confirm; gone repos/api
  run untrack "$w/repos/api" --confirm; run untrack api --confirm
  run untrack "$w/repos/api" --confirm --format json
  echo "[$label] ##### a plain folder inside a tracked folder, both tracked"
  run track "$w/plain" --wait; run track "$w/plain/nested" --wait
  run untrack "$w/plain/nested" --confirm; gone plain/nested
  run untrack "$w/plain/nested" --confirm; sleep 3; gone plain/nested; echo "    config lists ~/plain: $(listed plain) times"
  echo "[$label] ##### a repository inside a tracked repository, both tracked"
  run track "$w/outer" --wait; run track "$w/outer/inner" --wait
  run untrack "$w/outer/inner" --confirm; gone outer/inner
  run untrack "$w/outer/inner" --confirm; echo "    config lists ~/outer: $(listed outer) times"
  "$bin" daemon stop > /dev/null 2>&1
  echo "[$label] config at the end:"; sed "s#$w#~#g" "$XDG_CONFIG_HOME"/gortex/config.yaml | head -30
)

if [ "$PART" = 1 ]; then
  step "gofmt" fmt
  step "vet" go vet ./$cg
  tests "the changed tests, ten times" ./$cg 30m "$(either $new $same)" -count=10
  step "build" go build -o /tmp/new ./$cg
  say "counter-proof: the same tests without the change"
  git checkout -q "$base" -- $cg/track.go
  go test "${race[@]}" -count=1 -timeout 30m -run "$(either $new $same)" -v ./$cg > /tmp/without.txt 2>&1
  grep -E '^(--- |ok|FAIL|panic)|Error:|repository not found|cannot use|undefined' /tmp/without.txt | cut -c1-200 | head -60
  for t in $new; do step "fails without the change: $t" grep -q "^--- FAIL: $t " /tmp/without.txt; done
  for t in $same; do step "passes without the change: $t" grep -q "^--- PASS: $t " /tmp/without.txt; done
  step "build without the change" go build -o /tmp/old ./$cg
  git checkout -q HEAD -- $cg/track.go
  say "a session with the real program, without the change"; session before /tmp/old
  say "a session with the real program, with the change"; session after /tmp/new
  step "install the linter" go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0
  step "lint" env GOMEMLIMIT=9GiB "$(go env GOPATH)/bin/golangci-lint" run --timeout 30m ./$cg/...
else
  tests "the whole command package" ./$cg 100m '.'
fi
finish
