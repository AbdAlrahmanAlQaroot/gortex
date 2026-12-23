#!/usr/bin/env bash
# When is a failed rebuild of contract records tried again? Shows that the new
# tests pass, also several times in a row, and fail without the change they
# belong to ("without" compiles the package again with the change taken out,
# go build -overlay). PART 2 runs all contract tests of internal/indexer,
# internal/graph and internal/contracts, PART 3 repeats the test that depends
# on timing and checks the tests of the messages in the same way.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d)
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
before=746e96d19785d982e2910d4c55bfa7d06675ab7d
reconcile=internal/indexer/contract_baseline_reconcile.go
scheduler=internal/indexer/contract_analysis_scheduler.go
bad=0

overlay() { printf '{"Replace":{"%s":"%s"}}' "$PWD/$2" "$work/$1/$2" > "$work/$1.json"; }

# old NAME COMMIT FILE...: overlay NAME has the files as they were at COMMIT.
old() {
	local name=$1 commit=$2 separator='' file
	shift 2
	{
		printf '{"Replace":{'
		for file in "$@"; do
			mkdir -p "$work/$name/$(dirname "$file")"
			git show "$commit:$file" > "$work/$name/$file" || exit 2
			printf '%s"%s":"%s"' "$separator" "$PWD/$file" "$work/$name/$file"
			separator=,
		done
		printf '}}'
	} > "$work/$name.json"
}

# edit NAME FILE TEXT REPLACEMENT: replaces TEXT, which must occur exactly
# once, in overlay NAME of FILE.
edit() {
	local copy="$work/$1/$2"
	mkdir -p "$(dirname "$copy")"
	[ -e "$copy" ] || cp "$2" "$copy"
	python3 - "$copy" "$3" "$4" <<'PY' || exit 2
import sys
path, text, replacement = sys.argv[1:]
data = open(path, encoding="utf-8").read()
if data.count(text) != 1:
    sys.exit(f"{path}: the text occurs {data.count(text)} times")
open(path, "w", encoding="utf-8").write(data.replace(text, replacement))
PY
	overlay "$1" "$2"
}

# build LABEL BINARY PACKAGE [OVERLAY]
build() {
	echo "== building $3 $1 ($(date -u +%T))"
	if go test -c "${flags[@]}" ${4:+-overlay "$work/$4.json"} -o "$2" "$3"; then return 0; fi
	echo "RESULT BAD  the build failed: $3 $1"
	bad=1
	return 1
}

# run WANT TIMES LABEL BINARY PACKAGE TEST: WANT is passes, fails, or any
# (then the outcome is only reported).
run() {
	local want=$1 times=$2 label=$3 binary=$4 package=$5 test=$6 got='did not run' code mark=ok log="$work/run.log"
	(cd "$package" && "$binary" -test.run "^$test\$" -test.v -test.count="$times" -test.timeout=${limit:-20m}) > "$log" 2>&1
	code=$?
	if grep -q "^--- FAIL: $test " "$log"; then
		got=fails
	elif [ $code = 0 ] && [ "$(grep -c "^--- PASS: $test " "$log")" = "$times" ]; then
		got=passes
	fi
	if [ "$want" = any ]; then
		mark=info
	elif [ "$got" != "$want" ]; then
		mark=BAD
		bad=1
	fi
	printf 'RESULT %-4s %-22s %-7s %sx %s\n' "$mark" "$label" "$got" "$times" "$test"
	grep -E "^ *--- (PASS|FAIL): $test" "$log" | sed 's/^/       /' | head -20
	if [ "$got" != passes ]; then
		grep -nE 'Error:|Error Trace|Messages:|_test\.go:[0-9]+: |^panic|DATA RACE|expected *:|actual *:' "$log" | head -40
		echo "::group::full output of $test"
		head -n 2000 "$log"
		echo "::endgroup::"
	fi
}

# all PACKAGE PATTERN: runs the matching tests of a package together.
all() {
	local tests passed failed skipped
	echo "== $1, tests named $2 ($(date -u +%T))"
	go test "${flags[@]}" -count=1 -timeout=70m -run "$2" -v "$1" > "$work/all.log" 2>&1
	local code=$?
	passed=$(grep -c '^--- PASS' "$work/all.log") failed=$(grep -c '^--- FAIL' "$work/all.log") skipped=$(grep -c '^--- SKIP' "$work/all.log")
	tests="tests named $2: $passed passed, $failed failed, $skipped skipped ($(date -u +%T))"
	if [ $code != 0 ]; then
		bad=1
		echo "RESULT BAD  $1, $tests"
		grep -nE '^ *--- FAIL|^panic|DATA RACE|^FAIL|build failed|\.go:[0-9]+:[0-9]+: ' "$work/all.log" | head -60
		echo "::group::full output of $1"
		tail -n 6000 "$work/all.log"
		echo "::endgroup::"
	else
		echo "RESULT ok   $1, $tests"
	fi
}

pause=(TestContractBaselinePausesAfterAJobThatFailedForNoFile TestContractBaselinePauseHoldsForAWaitingRequest)
overtaken=TestContractBaselinePausesAfterTooManyOvertakenJobs
follow=TestContractBaselineOvertakenByASaveIsFollowedByAnother
earlier=(TestContractReceiptsOfAnEarlierReleaseAreRebuiltOnce TestContractReceiptThatCannotBeRenewedOrdersNoSecondRebuild
	TestContractFailureEnvelopeOfAnEarlierReleaseIsRenewed TestContractRepairDoesNotRetryAReceiptItCannotRenew
	TestContractBaselineWithAnUnreadableFileAndACurrentReceipt TestContractBaselineJobWaitsForASlot
	TestContractBaselinePausesAfterAJobThatChangedNothing TestContractBaselinePanicReleasesItsSlotAndWaiters)

case ${PART:-0} in
1)
	package=./internal/indexer
	edit pause $reconcile 'hold.until = time.Now().Add(contractBaselinePause)' 'hold.until = time.Time{}'
	edit limit $reconcile 'limit = contractBaselineOvertakenMax' 'limit = 1 << 30'
	old follow $before $scheduler
	# The last result is read before the request waits for its admission.
	edit lock $reconcile $'\t\toptions.BaselineAdmissionMu.Lock()\n' \
		$'\t\tjobsMu.Lock()\n\t\trunning, last := jobs[repo], holds[repo]\n\t\tjobsMu.Unlock()\n\t\tif !running && last.stands(ctx, options, repo) {\n\t\t\treturn false, nil\n\t\t}\n\t\toptions.BaselineAdmissionMu.Lock()\n'
	edit lock $reconcile $'\t\t\treturn false, err\n\t\t}\n\t\tjobsMu.Lock()\n\t\trunning, last := jobs[repo], holds[repo]\n' \
		$'\t\t\treturn false, err\n\t\t}\n\t\tjobsMu.Lock()\n\t\trunning = jobs[repo]\n'
	edit lock $reconcile $'\t\tif last.stands(ctx, options, repo) {\n\t\t\tcountContractBaseline(' \
		$'\t\tif false {\n\t\t\tcountContractBaseline('
	if build 'with the change' "$work/with.test" $package; then
		for test in "${pause[@]}" $overtaken $follow; do run passes 5 'with the change' "$work/with.test" $package "$test"; done
		for test in "${earlier[@]}"; do run passes 3 'with the change' "$work/with.test" $package "$test"; done
	fi
	if build 'without the pause' "$work/without.test" $package pause; then
		for test in "${pause[@]}"; do run fails 1 'without the pause' "$work/without.test" $package "$test"; done
	fi
	if build 'without the limit' "$work/without.test" $package limit; then
		run fails 1 'without the limit' "$work/without.test" $package $overtaken
	fi
	if build 'checked too early' "$work/without.test" $package lock; then
		run fails 1 'checked too early' "$work/without.test" $package "${pause[1]}"
	fi
	if build 'without the follow-up' "$work/without.test" $package follow; then
		run fails 1 'without the follow-up' "$work/without.test" $package $follow
		run any 1 'without the follow-up' "$work/without.test" $package "${pause[0]}"
	fi
	;;
2)
	echo "== vet ($(date -u +%T))"
	if go vet "${flags[@]}" ./internal/indexer; then echo "RESULT ok   vet"; else
		echo "RESULT BAD  vet"
		bad=1
	fi
	all ./internal/contracts Test
	all ./internal/graph Contract
	all ./internal/graph/store_sqlite Contract
	all ./internal/indexer Contract
	;;
3)
	if build 'with the change' "$work/with.test" ./internal/indexer; then
		limit=70m run passes 300 'many times' "$work/with.test" ./internal/indexer $follow
	fi
	# The messages that name the file without a usable record, in the commit that
	# added them, and the files as they were before it.
	git worktree add --detach "$work/named" 6b24953e6f2619bec768b686a6704a8b74d43269 > /dev/null 2>&1 || exit 2
	cd "$work/named" || exit 2
	old unnamed 0a9b5970be5debdf7c5655038206b36eb132a5ae internal/contracts/load_from_graph_checked.go internal/graph/contract_file_projection.go internal/graph/contract_repo_projection.go internal/graph/store_sqlite/contract_repo_projection.go internal/indexer/contract_capture_receipt_facts.go internal/indexer/contract_followup_capture.go
	while read -r package tests; do
		if build 'with the messages' "$work/with.test" "$package"; then
			for test in $tests; do run passes 1 'with the messages' "$work/with.test" "$package" "$test"; done
		fi
		if build 'without the messages' "$work/without.test" "$package" unnamed; then
			for test in $tests; do run fails 1 'without the messages' "$work/without.test" "$package" "$test"; done
		fi
	done <<'LIST'
./internal/contracts TestCheckedContractRegistryNamesTheEdgeWithoutAContract
./internal/graph TestContractIDProjectionNamesTheEdgeWithoutASource
./internal/indexer TestContractCaptureNamesAReceiptOfAnEarlierVersion TestContractCaptureLeavesAnOlderBaselineToTheRebuild TestContractCaptureReportsAnAbsentRowOnlyForAFileOnDisk TestContractLinkedCaptureReportsAnAbsentPrimaryRowAndRefuses TestContractCaptureKeepsRefusingASettledFirstReceiptAsIncomplete
LIST
	;;
*)
	echo "PART must be 1 to 3"
	exit 2
	;;
esac
echo "== done ($(date -u +%T))"
if [ $bad = 0 ]; then echo "RESULT all as expected"; else echo "RESULT something is not as expected"; fi
exit $bad
