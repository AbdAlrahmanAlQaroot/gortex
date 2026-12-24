# The untrack and track tests on Windows. The first run of this check had one red test,
# TestRunTrackConfiguredCollisionReachesDaemonAuthority, because of the short spelling of
# the temporary folder (RUNNER~1). This run shows whether that is so without the change too.
set -uo pipefail
base=3f3461353eda7fd2fde139bdf2a7c42465002e15
cg=cmd/gortex
changed='^(TestUntrackOfflineUnknownPathLeavesConfigUnchanged|TestUntrackOfflineUnresolvablePrefixLeavesConfigUnchanged|TestUntrackOfflineConfigRemovalLogIsExactlyOnce|TestRunUntrackRepeatIsNotTracked|TestRunUntrackPrefixOfTrackedRepository|TestUntrackConfiguredRootNeedsLoadedProof|TestUntrackOfflineRemovesOnlyTrackedAbsolutePath|TestRunUntrackConfiguredUnloadedReloads)$'
collision='^TestRunTrackConfiguredCollisionReachesDaemonAuthority$'
bad=0
say() { echo "== $(date -u +%T) $*"; }
run() { # <label> <pattern> <count>
  say "$1"
  go test -count="$3" -timeout 40m -run "$2" -v ./$cg > out.txt 2>&1; rc=$?
  grep -E '^ *--- |^(ok|FAIL|panic)' out.txt | sed -E 's/ \([0-9.]+s\)//; s/[0-9.]+s$//' | sort | uniq -c | cut -c1-160 | head -120
  [ $rc = 0 ] || grep -vE 'store_sqlite: |^(=== |\{)|--- PASS' out.txt | cut -c1-600 | tail -60
  return $rc
}
want() { if [ "$1" = "$2" ]; then echo "OK   $3"; else echo "FAIL $3"; bad=1; fi; }
result() { if "$@"; then r=pass; else r=fail; fi; }
result run "the changed tests, five times" "$changed" 5; want $r pass "changed tests"
echo "temporary folder: short form in $TEMP, then $RUNNER_TEMP"
old_tmp=$TMP old_temp=$TEMP
export TMP=$RUNNER_TEMP TEMP=$RUNNER_TEMP
result run "every untrack and track test, temporary folder as in CI" 'Untrack|TestRunTrack|TestTrack' 1; want $r pass "untrack and track tests"
export TMP=$old_tmp TEMP=$old_temp
say "without the change: the whole command package from the base"
git checkout -q "$base" -- $cg
result run "the collision test without the change, short temporary folder" "$collision" 1; want $r fail "the collision test is red without the change too"
git checkout -q HEAD -- $cg; git checkout -q "$base" -- $cg/track.go
result run "the changed tests without the change" "$changed" 1; want $r fail "changed tests are red without the change"
git checkout -q HEAD -- $cg
say "result: $bad"; exit $bad
