#!/bin/bash
# A base that has to be read again waits for commit layers too. The version with the change is the commit below this branch's own one; the one
# below that lets the base wait for pending contract inputs and is part of the test.
# Part 1: format, vet, the tests of both waits, the same without the change, linter. Parts 2 to 4: the complete packages of the indexer and
# the tools, with the runner of a pull request. Part 5: the command with whole daemons.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
echo "processor: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-), $(nproc) of them"; go version
NEW=$(git rev-parse 'HEAD^'); OLD=$(git rev-parse 'HEAD~2'); T=$(mktemp -d); X=./internal/indexer; bad=0
git log --format='  %h %s' --no-walk=unsorted "$NEW" "$OLD"
RACE=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
result() { echo "RESULT $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
around() { grep -E '^ *--- FAIL|^FAIL|panic:' "$1" | head -40; echo "---- the output around the failures"; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|DATA RACE|^[^ ]+\.go:[0-9]+:[0-9]+:' "$1" | cut -c1-600 | head -300; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed, $((SECONDS-t)) s"; around $T/out.txt; fi
}
red() { # name, the tests that must fail and no others, arguments
  local n=$1 want=$2 got; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; got=$(grep -oE '^ *--- FAIL: [^ ]+' $T/out.txt | sed 's/.*: //' | sort | tr '\n' ' ')
  want=$(echo $want | tr ' ' '\n' | sort | tr '\n' ' ')
  if [ "$got" = "$want" ]; then result "$n" "PASS, exactly the expected tests fail"; else result "$n" "FAIL"; echo "  expected: $want"; echo "  got:      $got"; tail -80 $T/out.txt | cut -c1-600; fi
  grep -E '^ *(Error|Error Trace|Messages):|_test.go:[0-9]+: ' $T/out.txt | cut -c1-260 | sort | uniq -c | head -24
}
change() { # file, old text, new text
  python3 - "$@" <<'Y'
import pathlib, sys
f, old, new = sys.argv[1:]
p = pathlib.Path(f); s = p.read_text()
assert s.count(old) == 1, (f, old, s.count(old))
p.write_text(s.replace(old, new))
Y
}
N=TestClaimedBaseCopyWaitsForContractInputs; E=TestClaimedBaseWaitsEndWithTheBuild; F=TestBaseRightAfterTheFirstIndexIsCopied
R=TestPendingContractInputsAreRenewedUntilTheirRebuildEnds; H=TestContractInputsNeverHoldSomebodyWhoWaits
ALL="^($N|$E|$F|$R|$H|TestClosingARepositoryReleasesItsBaseCopy)\$"
B=internal/indexer/builder_dedicated_claimed.go; C=internal/indexer/contract_stuck_repair.go
P=TestClaimedBaseReparseStartsAfterACommitLayer
LAYER="^($P|TestClaimedBaseCopyStartsAfterACommitLayer|TestClaimedBaseCopyWaitForCommitLayersIsBounded|$E|TestWaitForACommitLayerNeverHoldsSomebodyWhoWaits|TestClosingARepositoryReleasesItsBaseCopy|TestClaimedBaseReasonNamesYield|TestClaimedInitialCopy.*|TestClaimedBaseCopyRetriesBeforeReparse)\$"
case $PART in
1)
  step "format"
  out=$(git diff --name-only "$OLD~1" "$NEW" -- '*.go' | xargs gofmt -l); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
  step "vet"; go vet $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the tests of the waits"
  green "the new test, race" 5 "${RACE[@]}" $X -run "^$P\$"
  grep -E '^ *--- ' $T/out.txt
  green "the new test ten times, race" 50 "${RACE[@]}" -count=10 $X -run "^$P\$"
  green "all tests of the wait for a layer and of the retries, race" 20 "${RACE[@]}" $X -run "$LAYER"
  green "all tests of the wait for the contract inputs, race" 14 "${RACE[@]}" $X -run "$ALL"
  step "only the copy waits"; change $B 'if !resume && request.HeldBy != nil' 'if takeCopy && request.HeldBy != nil'
  red "only the copy waits" "$P $P/the_main_checkout_has_a_change $P/its_change_is_gone_after_the_wait $P/the_layer_is_not_finished_in_time $P/every_copy_gave_way" $X -run "$LAYER"; git checkout -q HEAD -- .
  step "linter"
  export GOMEMLIMIT=9GiB; v=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml); n="golangci-lint-$v-linux-amd64"
  if (cd $T && for f in "$n.tar.gz" "golangci-lint-$v-checksums.txt"; do curl -sSfLO --retry 5 "https://github.com/golangci/golangci-lint/releases/download/v$v/$f" || exit 1; done && grep " $n.tar.gz\$" "golangci-lint-$v-checksums.txt" | sha256sum -c - && tar xzf "$n.tar.gz") &&
     "$T/$n/golangci-lint" run --timeout=30m $X/... > $T/lint.txt 2>&1; then result "linter $v" PASS; else result "linter $v" FAIL; tail -40 $T/lint.txt; fi ;;
2|3|4)
  groups=(indexer:1/2 indexer:2/2 mcp); group=${groups[$((PART-2))]}; t=$SECONDS
  step "$group"
  TEST_RACE=true GORTEX_TEST_DEEP=1 go run ./scripts/ci-test --partition "$group" > $T/out.txt 2>&1; rc=$?
  if [ $rc = 0 ]; then result "complete package, $group" "PASS, $(grep -c -- '--- PASS' $T/out.txt) tests listed as passed, $((SECONDS-t)) s"
  else result "complete package, $group" "FAIL, code $rc: $(grep -oE -- '--- FAIL: [^ ]+' $T/out.txt | sort -u | cut -c11- | tr '\n' ' ')"
    grep -vE 'store_sqlite: |^=== (RUN|PAUSE|CONT)|"level":"(debug|info)"' $T/out.txt | grep -B 40 -A 6 -E -- '--- FAIL|panic:|DATA RACE' | cut -c1-600 | tail -n 400; fi ;;
5)
  step "the command"
  green "the whole command package" 500 -timeout 60m ./cmd/gortex
  grep -E '^ *--- PASS' $T/out.txt | sed -E 's/.*: ([^ ]+) \(([0-9.]+)s\)/\2 \1/' | sort -rn | head -12 ;;
esac
step "end, code $bad"; exit $bad
