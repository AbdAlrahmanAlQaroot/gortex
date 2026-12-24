#!/usr/bin/env bash
# TestIdleRetirementBurstBatchesSmallGenerations failed once on a busy machine. Here it runs beside a load on every processor and
# on the disk, 40 times as it was and 40 times with the change. The changed test must still fail when nothing is batched.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
old=1d24b8c7a36c01ea960627d791f73e252e77a34d
new=e567082e5968850c65a757d92670c1bd44a04562
test=TestIdleRetirementBurstBatchesSmallGenerations package=internal/indexer
work=${RUNNER_TEMP:-/tmp}/burst
mkdir -p "$work"
bad=0
for c in $old $new; do git cat-file -e "$c" 2>/dev/null || git fetch -q origin "$c" || { echo "no commit $c"; exit 1; }; done
for side in old new; do
	git worktree add -q --detach "$work/$side" "${!side}" || exit 1
	(cd "$work/$side/$package" && go test -c -o "$work/$side.test" .) || { echo "RESULT BAD  $side does not build"; exit 1; }
done
service=$work/new/$package/checkout_deferred_retirement_service.go
sed -i '/quantumCtx = store_sqlite.WithRetirementCompanions(/d' "$service"
(cd "$work/new/$package" && go test -c -o "$work/none.test" .) || { echo 'RESULT BAD  the version without batching does not build'; exit 1; }
git -C "$work/new" checkout -q -- .
one() { (cd "$work/$2/$package" && timeout 10m "$work/$1.test" -test.timeout 9m -test.count=1 -test.v -test.run "^$test\$" > "$work/$1.txt" 2>&1); }
if one none new; then echo 'RESULT BAD  it passes when nothing is batched'; bad=1; else grep -q 'took its own transaction' "$work/none.txt" && echo 'RESULT ok   it fails when nothing is batched' || { echo 'RESULT BAD  it fails for another reason'; tail -20 "$work/none.txt"; bad=1; }; fi
for i in $(seq 8); do (while :; do :; done) & done
(while :; do dd if=/dev/zero of="$work/fill" bs=1M count=400 conv=fsync 2>/dev/null; done) &
for side in old new; do
	failed=0 start=$SECONDS
	for i in $(seq 40); do one $side $side || { failed=$((failed + 1)); grep -m1 -A3 'Error:' "$work/$side.txt"; }; done
	echo "$side: $failed of 40 runs failed, $((SECONDS - start)) s"
	[ $side = old ] || [ $failed = 0 ] && continue
	echo 'RESULT BAD  the changed test fails'; bad=1
done
kill $(jobs -p) 2>/dev/null
(cd "$work/new" && go vet ./$package/) && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
[ $bad = 0 ] && echo 'RESULT ok'
exit $bad
