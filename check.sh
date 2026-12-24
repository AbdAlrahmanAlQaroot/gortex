#!/bin/bash
# Checks how a daemon start gets over writes that its store refused.
# Part 1: a refused resolve pass is repeated at once, a refused write of the
# dataflow step after it only for its files.
# Part 2: the same with two commits more, which repeat the derived steps as well.
# Part 3: part 1 merged into the branch it is meant for.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
BASE=746e96d19785d982e2910d4c55bfa7d06675ab7d
FIRST=607466dc1500ec6b25e91d3e99bf311f8ff0f847
NEXT=b96515137e68481531924b0c379de863e217a0cd
case $PART in
1) git worktree add -q --detach "$RUNNER_TEMP/first" $FIRST && cd "$RUNNER_TEMP/first" || exit 1 ;;
3) git worktree add -q --detach "$RUNNER_TEMP/merged" $NEXT && cd "$RUNNER_TEMP/merged" && git -c user.name=check -c user.email=check@example.com merge -q --no-edit $FIRST || exit 1; BASE=$NEXT ;;
esac
RACE=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
OUT=$RUNNER_TEMP/out; mkdir -p "$OUT"
failed=0
say() { echo "RESULT $*"; }
clock() { printf '%dm%02ds' $((SECONDS / 60)) $((SECONDS % 60)); }
# passes <what> <command...>: the command has to succeed.
passes() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "ok   $what ($(clock)): $(grep -c '^ *--- PASS' "$OUT/last.txt") passed, $(tail -n 1 "$OUT/last.txt" | cut -c1-120)"
  else
    say "BAD  $what ($(clock))"; failed=1
    echo "--- what failed"; grep -nE '^ *--- FAIL|^FAIL|^panic|^fatal error|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$OUT/last.txt" | cut -c1-400 | head -n 100
    echo "--- why"; grep -nE '_test\.go:[0-9]+:|Error Trace:|Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-1500 | head -n 120
    echo "--- end of the output"; tail -n 60 "$OUT/last.txt" | cut -c1-900
  fi
}
# breaks <what> <command...>: the command has to fail in a test, not in the build.
breaks() {
  local what=$1; shift
  if "$@" >"$OUT/last.txt" 2>&1; then say "BAD  without $what ($(clock)): still passes"; failed=1
  elif grep -q '^ *--- FAIL' "$OUT/last.txt"; then say "ok   without $what ($(clock)): fails"
  else say "BAD  without $what ($(clock)): no test failed"; failed=1; tail -n 40 "$OUT/last.txt"; fi
  grep -E '^ *--- (FAIL|PASS)' "$OUT/last.txt" | sort | uniq -c | head -n 40
  grep -E 'Error:|Messages:|expected|actual' "$OUT/last.txt" | cut -c1-300 | head -n 24
}
# swap <file> <old> <new>: replaces a text that has to be there exactly once.
swap() {
  python3 - "$@" <<'PY' || { say "BAD  $1 has changed"; failed=1; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, text.count(old), old)
open(path, 'w').write(text.replace(old, new))
PY
  git diff --stat | head -n 1
}
undo() { git checkout -q -- internal cmd; }

same='^TestRefusedStartupWriteLeavesTheSameGraph$'
late='^TestIncompleteStartupWaitsForTheDerivedLinks$'
once='^TestLostArgumentLinksAreReportedOncePerPass$'
exact='^TestStartupGraphComparisonSeesEveryOtherDifference$'
new='^(TestRefusedStartupWriteLeavesTheSameGraph|TestIncompleteStartupWaitsForTheDerivedLinks|TestLostArgumentLinksAreReportedOncePerPass|TestStartupGraphComparisonSeesEveryOtherDifference|TestWarmupCompletionAfterResolveFailure)$'
test=cmd/gortex/daemon_warmup_refused_write_test.go
red() { local what=$1 tests=$2; breaks "$what" go test "${RACE[@]}" -v -count=1 -timeout=20m -run "$tests" ./cmd/gortex; undo; }
lint() {
  local url=https://github.com/golangci/golangci-lint/releases/download/v2.14.0 tar=golangci-lint-2.14.0-linux-amd64.tar.gz
  (mkdir -p "$OUT/lint" && cd "$OUT/lint" && curl -sSfLO $url/$tar && curl -sSfLO $url/golangci-lint-2.14.0-checksums.txt &&
    grep " $tar\$" golangci-lint-2.14.0-checksums.txt | sha256sum -c - && tar xzf $tar --strip-components=1)
  GOFLAGS="${RACE[*]}" passes "golangci-lint of $*" "$OUT/lint/golangci-lint" run --timeout=20m "$@"
}
daemon() {
  mapfile -t files < <(git diff --name-only --diff-filter=d "$BASE" HEAD -- '*.go')
  printf 'changed: %s\n' "${files[@]}"
  unformatted=$(gofmt -s -l "${files[@]}")
  if [ -z "$unformatted" ]; then say "ok   gofmt"; else say "BAD  gofmt $unformatted"; gofmt -s -d $unformatted; failed=1; fi
  passes "the daemon's tests compile" go test "${RACE[@]}" -c -o "$OUT/daemon.test" ./cmd/gortex
  passes "the new daemon tests, 5 times" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.count=5 -test.timeout=20m -test.run '$new'"
}
related() {
  passes "related daemon tests" bash -c "cd cmd/gortex && '$OUT/daemon.test' -test.v -test.timeout=40m -test.run 'Warmup|Startup|Refus|DaemonHealth|Readiness|Shutdown|Teardown|InitStore|IndexRepoForInit|BareRoot|GlobalWork'"
  passes "go vet" go vet "${RACE[@]}" ./cmd/gortex
}

case $PART in
1)
  daemon
  swap internal/indexer/dataflow.go 'if len(refusedFiles) > 0 {' 'if len(refusedFiles) < 0 {'
  red "the second try of the dataflow step" "$same"
  swap internal/indexer/dataflow.go 'complete = refusedRebinds(g) == refusedBefore' '_ = refusedBefore'
  red "the report of a refused second try" "$once"
  swap cmd/gortex/daemon_warmup_completion.go $'\treturn pass(ctx)\n' $'\treturn err\n'
  red "the repeated pass" "$same"
  related
  lint ./cmd/gortex/
  ;;
2)
  daemon
  swap cmd/gortex/daemon_state.go 'state.multiIndexer.FailOnRefusedWrite("derive links at startup", func() {' 'func(steps func()) error { steps(); return nil }(func() {'
  red "the report of the derived steps" "$same"
  swap cmd/gortex/daemon_state.go $'\tif derivedErr != nil {\n' $'\tif derivedErr != nil && ctx.Err() != nil {\n'
  red "the incomplete end after a second refusal of a derived step" "$late"
  related
  lint ./cmd/gortex/
  ;;
3)
  daemon
  related
  passes "a rebind waits out the store's index build" go test "${RACE[@]}" -v -count=3 -timeout=20m -run 'IndexBuild|Reindex' ./internal/graph/store_sqlite
  passes "the resolver compiles, go vet" go vet "${RACE[@]}" ./internal/resolver/ ./internal/serverstack/ ./internal/graph/store_sqlite/
  for half in 1 2; do
    passes "go vet, indexer half $half" go vet "${RACE[@]}" -tags "gortex_indexer_sharded,gortex_indexer_shard$half" ./internal/indexer/
  done
  ;;
esac
say "end of part $PART after $(clock), failed=$failed"
exit $failed
