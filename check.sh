#!/usr/bin/env bash
# TestIdleRetirementBurstBatchesSmallGenerations failed once on a busy machine: a transaction has 25 ms for further generations, and
# one alone had used them up. The test now raises the time budgets, so that the speed of the machine does not decide.
# Part 1: 200 runs with -race beside a load on every processor and on the disk, after 40 runs of the test as it was, for comparison.
# The changed test must still fail when nothing is batched.
# Part 2: the other tests about retirement in both packages with -race, then vet and lint.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
old=75c686ded55d22fa82c110cbb2f5c618ddc31c04
new=44c939c1ea88d235db979d26578a2c186fb046cf
for c in $old $new; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
work=${RUNNER_TEMP:-/tmp}/burst
mkdir -p "$work"
test=TestIdleRetirementBurstBatchesSmallGenerations package=internal/indexer
race='-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false'
bad=0

if [ "${PART:-1}" = 1 ]; then
	for side in old new; do
		git worktree add -q --detach "$work/$side" "${!side}" || exit 1
		(cd "$work/$side/$package" && go test $race -c -o "$work/$side.test" .) || { echo "RESULT BAD  $side does not build"; exit 1; }
	done
	sed -i '/quantumCtx = store_sqlite.WithRetirementCompanions(/d' "$work/new/$package/checkout_deferred_retirement_service.go"
	git -C "$work/new" diff --quiet && { echo 'RESULT BAD  nothing was removed'; exit 1; }
	(cd "$work/new/$package" && go test $race -c -o "$work/none.test" .) || { echo 'RESULT BAD  the version without batching does not build'; exit 1; }
	git -C "$work/new" checkout -q -- .
	one() { # <program> <tree>
		(cd "$work/$2/$package" && "$work/$1.test" -test.timeout 5m -test.count=1 -test.v -test.run "^$test\$" > "$work/$1.txt" 2>&1) && grep -q "^--- PASS: $test" "$work/$1.txt"
	}
	for i in $(seq $((2 * $(nproc)))); do (while :; do :; done) & done
	(while :; do dd if=/dev/zero of="$work/fill" bs=1M count=400 conv=fsync 2>/dev/null; done) &
	sleep 20
	for side in old new; do
		runs=200; [ $side = old ] && runs=40
		failed=0 start=$SECONDS
		for i in $(seq $runs); do one $side $side || { failed=$((failed + 1)); grep -m1 -A3 'Error:' "$work/$side.txt" || tail -5 "$work/$side.txt"; }; done
		echo "$side: $failed of $runs runs failed, $((SECONDS - start)) s, load $(cut -d' ' -f1 /proc/loadavg) on $(nproc) processors"
	done
	[ $failed = 0 ] && echo 'RESULT ok   200 runs of the changed test pass' || { echo "RESULT BAD  the changed test failed $failed times"; bad=1; }
	wrong=0
	for i in $(seq 10); do if one none new || ! grep -q 'took its own transaction' "$work/none.txt"; then wrong=$((wrong + 1)); tail -5 "$work/none.txt"; fi; done
	[ $wrong = 0 ] && echo 'RESULT ok   it fails in 10 of 10 runs when nothing is batched' || { echo "RESULT BAD  without the batching $wrong of 10 runs did not fail as expected"; bad=1; }
	kill $(jobs -p) 2>/dev/null
fi

if [ "${PART:-1}" = 2 ]; then
	git checkout -q --detach "$new" || exit 1
	packages='./internal/graph/store_sqlite ./internal/indexer'
	if go test $race -count=1 -timeout 60m -v -run 'Retire|Quantum|Burst' $packages > "$work/out.txt" 2>&1; then echo "RESULT ok   $(grep -c '^--- PASS' "$work/out.txt") tests about retirement pass"
	else echo 'RESULT BAD  tests about retirement fail'; grep -E '^(--- FAIL|FAIL|panic)' "$work/out.txt" | head; grep -m3 -A8 'Error:' "$work/out.txt" | head -30; bad=1; fi
	go vet $packages && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
	go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=30m $packages > "$work/lint.txt" 2>&1 && echo 'RESULT ok   lint' || { echo 'RESULT BAD  lint'; tail -30 "$work/lint.txt"; bad=1; }
fi
[ $bad = 0 ] && echo 'RESULT ok'
exit $bad
