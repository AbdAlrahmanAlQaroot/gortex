#!/bin/bash
# A base that has to be read again waits for commit layers too; the commit below that lets it wait for pending contract inputs. The tests on Windows.
# The version with both changes is the commit below this branch's own one.
# Part 1: vet, the new tests, their neighbours, the first half of the indexer. Part 2: its second half. Part 3: the tools. Part 4: the command.
set -uo pipefail
export LC_ALL=C
step() { echo "== $(date '+%T') $*"; }
go version; echo "$(nproc) processors"; git log --format='  %h %s' -2 'HEAD^'
T=$(mktemp -d); X=./internal/indexer; bad=0
result() { echo "RESULT Windows, $1: $2"; [ "$2" = "${2#FAIL}" ] || bad=1; }
green() { # name, least number of passed tests, arguments
  local n=$1 least=$2 t=$SECONDS; shift 2
  go test -v -count=1 "$@" > $T/out.txt 2>&1; local rc=$? p; p=$(grep -c '^ *--- PASS' $T/out.txt)
  if [ $rc = 0 ] && [ "$p" -ge "$least" ]; then result "$n" "PASS, $p passed, $(grep -c '^ *--- SKIP' $T/out.txt) skipped, $((SECONDS-t)) s"
  else result "$n" "FAIL, code $rc, $p passed, $((SECONDS-t)) s"; grep -E '^ *--- FAIL|^FAIL|panic:' $T/out.txt | head -40; grep -nE -B25 -A12 '^ *--- FAIL|panic:|\[build failed\]|^[^ ]+\.go:[0-9]+:[0-9]+:' $T/out.txt | cut -c1-600 | head -300; fi
}
complete() { # group of the runner of a pull request
  local t=$SECONDS; step "$1"
  TEST_TARGET=windows-latest TEST_WINDOWS=true TEST_RACE=false GORTEX_TEST_DEEP=0 go run ./scripts/ci-test --partition "$1" > $T/out.txt 2>&1; local rc=$?
  if [ $rc = 0 ]; then result "complete package, $1" "PASS, $(grep -c -- '--- PASS' $T/out.txt) tests listed as passed, $((SECONDS-t)) s"
  else result "complete package, $1" "FAIL, code $rc: $(grep -oE -- '--- FAIL: [^ ]+' $T/out.txt | sort -u | cut -c11- | tr '\n' ' ')"
    grep -vE 'store_sqlite: |^=== (RUN|PAUSE|CONT)|"level":"(debug|info)"' $T/out.txt | grep -B 40 -A 6 -E -- '--- FAIL|panic:' | cut -c1-600 | tail -n 400; fi
}
case $PART in
1)
  step "vet"; go vet $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the new tests"
  green "a base that is read again waits for a layer, three times" 15 -count=3 $X -run '^TestClaimedBaseReparseStartsAfterACommitLayer$'
  green "the copy waits for the contract inputs, three times" 40 -count=3 $X -run '^Test(ClaimedBaseCopyWaitsForContractInputs|ContractInputsNeverHoldSomebodyWhoWaits|PendingContractInputsAreRenewedUntilTheirRebuildEnds|BaseRightAfterTheFirstIndexIsCopied|ClaimedBaseWaitsEndWithTheBuild)$'
  step "their neighbours"
  green "the base, its copy and its waits" 60 $X -run 'ClaimedBase|ClaimedInitialCopy|DedicatedBase|InitialBase|BaseCopy|WaitForACommitLayer|ContractStuck|PendingContract'
  complete indexer:1/2 ;;
2) complete indexer:2/2 ;;
3) complete mcp ;;
4) step "the command"; green "the whole command package" 400 -timeout 60m ./cmd/gortex ;;
esac
step "end, code $bad"; exit $bad
