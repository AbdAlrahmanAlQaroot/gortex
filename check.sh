#!/bin/bash
# The first base of a repository waits for pending contract inputs. The version with the change is the commit below this branch's own one.
# Part 1: format, vet, the new tests, the same without parts of the change, linter. Part 2: every test of the indexer that has to do with bases, layers and the contract repair.
# Part 3: the command with whole daemons, and the tests of the tools that have to do with worktrees and contracts.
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
if [ "$PART" = 1 ]; then
  step "format"
  out=$(git diff --name-only "$OLD" "$NEW" -- '*.go' | xargs gofmt -l); [ -z "$out" ] && result format PASS || result format "FAIL, $out"
  step "vet"; go vet $X > $T/vet.txt 2>&1 && result vet PASS || { result vet FAIL; head -40 $T/vet.txt; }
  step "the new tests"
  green "the new tests, race" 14 "${RACE[@]}" $X -run "$ALL"
  grep -E '^ *--- ' $T/out.txt
  green "the same five times, race" 70 "${RACE[@]}" -count=5 $X -run "$ALL"
  step "without the wait"; change $B 'if renewed && why == copyRefusedByPendingInputs {' 'if false && renewed && why == copyRefusedByPendingInputs {'
  red "without the wait" "$N $N/they_are_accepted_while_it_waits $N/their_rebuild_fails $N/the_wait_reaches_its_limit $E $E/initial_committed_base_copy_waits_for_the_contract_inputs $F" $X -run "$ALL"; git checkout -q HEAD -- .
  step "pending inputs refuse before everything else"; change $B 'if refusal != "" && !inputsPending {' 'if refusal != "" {'
  red "pending inputs refuse before everything else" "$N $N/the_main_checkout_has_a_change" $X -run "$ALL"; git checkout -q HEAD -- .
  step "asked after the plan"
  change $B '		renewed := request.InputsRenewed != nil && request.InputsRenewed()
' ''
  change $B '		if renewed && why == copyRefusedByPendingInputs {' '		if renewed := request.InputsRenewed != nil && request.InputsRenewed(); renewed && why == copyRefusedByPendingInputs {'
  red "asked after the plan" "$N $N/they_are_accepted_while_the_copy_is_planned" $X -run "$ALL"; git checkout -q HEAD -- .
  step "a failed rebuild counts as renewing"
  change $C '	r.logRepair(repo, viewmetrics.ContractRepairPendingHeader, nil, err)
	state.settled.Store(true)' '	r.logRepair(repo, viewmetrics.ContractRepairPendingHeader, nil, err)
	state.settled.Store(err == nil)'
  change $C 'state.settled.Store(state.headerBackoff > 0)' 'state.settled.Store(false)'
  red "a failed rebuild counts as renewing" "$R" $X -run "$ALL"; git checkout -q HEAD -- .
  step "a repair that has not looked yet does not count"; change $C '(state == nil || !state.settled.Load())' 'state != nil && !state.settled.Load()'
  red "a repair that has not looked yet does not count" "$R" $X -run "^$R\$"; git checkout -q HEAD -- .
  step "somebody who waits is held"; change internal/indexer/dedicated_base_startup.go 'return p.mayWait(req) && p.lifecycle' 'return p.lifecycle'
  red "somebody who waits is held" "$H" $X -run "$ALL"; git checkout -q HEAD -- .
  step "linter"
  export GOMEMLIMIT=9GiB; v=$(sed -n '/golangci-lint-action/,/args:/s/^ *version: *v//p' .github/workflows/ci.yml); n="golangci-lint-$v-linux-amd64"
  if (cd $T && for f in "$n.tar.gz" "golangci-lint-$v-checksums.txt"; do curl -sSfLO --retry 5 "https://github.com/golangci/golangci-lint/releases/download/v$v/$f" || exit 1; done && grep " $n.tar.gz\$" "golangci-lint-$v-checksums.txt" | sha256sum -c - && tar xzf "$n.tar.gz") &&
     "$T/$n/golangci-lint" run --timeout=30m $X/... > $T/lint.txt 2>&1; then result "linter $v" PASS; else result "linter $v" FAIL; tail -40 $T/lint.txt; fi
elif [ "$PART" = 2 ]; then
  step "related tests of the indexer"
  green "related tests of the indexer, race" 368 "${RACE[@]}" -timeout 75m $X -run 'Base|CommitLayer|StuckRepair|HeaderRepair|PendingHeader|InitialCopy|Publisher|ContractRepair|BareOwner'
  grep -E '^ *--- PASS' $T/out.txt | sed -E 's/.*: ([^ ]+) \(([0-9.]+)s\)/\2 \1/' | sort -rn | head -12
else
  step "the command"
  green "the whole command package" 500 -timeout 60m ./cmd/gortex
  grep -E '^ *--- PASS' $T/out.txt | sed -E 's/.*: ([^ ]+) \(([0-9.]+)s\)/\2 \1/' | sort -rn | head -12
  step "the tools"
  green "tests of the tools for worktrees, bases and contracts" 100 -timeout 60m ./internal/mcp -run 'Worktree|Base|BareOwner|Contract|ViewMutation'
fi
step "end, code $bad"; exit $bad
