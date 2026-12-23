#!/usr/bin/env bash
# Shows for a few fixes that their tests pass with the fix and fail without it.
# "Without" compiles the package again with the fix taken out (go build -overlay);
# the checkout itself stays as it is. PART selects the fixes to look at.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
top=$PWD
work=$(mktemp -d)
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
bad=0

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

# edit NAME FILE TEXT REPLACEMENT: overlay NAME has FILE with TEXT, which it
# must have exactly once, replaced.
edit() {
	mkdir -p "$work/$1/$(dirname "$2")"
	python3 - "$2" "$work/$1/$2" "$3" "$4" <<'PY' || exit 2
import sys
source, target, text, replacement = sys.argv[1:]
data = open(source, encoding="utf-8").read()
if data.count(text) != 1:
    sys.exit(f"{source}: the text occurs {data.count(text)} times")
open(target, "w", encoding="utf-8").write(data.replace(text, replacement))
PY
	printf '{"Replace":{"%s":"%s"}}' "$PWD/$2" "$work/$1/$2" > "$work/$1.json"
}

# run WANT BINARY PACKAGE TEST: runs one test in its own process. WANT is
# passes, fails, or any (then the outcome is only reported).
run() {
	local want=$1 binary=$2 package=$3 test=$4 got='did not run' code log="$work/run.log"
	(cd "$package" && "$binary" -test.run "^$test\$" -test.v -test.count=1 -test.timeout=15m) > "$log" 2>&1
	code=$?
	if grep -q "^--- FAIL: $test " "$log"; then
		got=fails
	elif [ $code = 0 ] && grep -q "^--- PASS: $test " "$log"; then
		got=passes
	fi
	local mark=ok
	if [ "$want" = any ]; then
		mark=info
	elif [ "$got" != "$want" ]; then
		mark=BAD
		bad=1
	fi
	printf 'RESULT %-4s %-24s %-7s %s %s\n' "$mark" "$label" "$got" "$package" "$test"
	if [ "$got" != passes ]; then
		grep -nE '^ *--- FAIL|Error:|Error Trace|Messages:|_test\.go:[0-9]+: |^panic|not equal|expected *:|actual *:' "$log" | head -40
		echo "::group::full output of $test"
		head -n 1500 "$log"
		echo "::endgroup::"
	fi
}

# with PACKAGE TEST...: the tests pass with the fix.
with() {
	local package=$1 test
	shift
	label='with the fix'
	echo "== building $package with the fix ($(date -u +%T))"
	if ! go test -c "${flags[@]}" -o "$work/with.test" "$package"; then
		echo "RESULT BAD  the build failed: $package"
		bad=1
		return
	fi
	for test in "$@"; do run passes "$work/with.test" "$package" "$test"; done
}

# without NAME PACKAGE TEST...: the tests fail with overlay NAME. A test
# written as any:TEST is only reported.
without() {
	local name=$1 package=$2 test want
	shift 2
	label="without $name"
	echo "== building $package without $name ($(date -u +%T))"
	if ! go test -c "${flags[@]}" -overlay "$work/$name.json" -o "$work/without.test" "$package"; then
		echo "RESULT BAD  the build failed: $package without $name"
		bad=1
		return
	fi
	for test in "$@"; do
		want=fails
		case $test in any:*) want=any ;; esac
		run "$want" "$work/without.test" "$package" "${test#any:}"
	done
}

links=(TestSaveDropsWhatATypeNoLongerImplements TestWorktreeSaveDropsWhatATypeNoLongerImplements TestSaveDropsAConfirmedLinkOnlyWhenItIsDisproved)
modules=(TestSavedGoModKeepsItsDependencies)
calls=(TestSaveKeepsAmbiguousMethodCallsUnresolved)
config=(TestMissingExtendedConfigDoesNotRepeatBuilds TestCommitLayerDeclaresAnIgnoredExtendedConfig TestMissingParentsOfCountsOnlyWrittenScriptFiles)

case ${PART:-0} in
1)
	# Links to an interface a type no longer implements.
	old links 6d1b4621a27fdfe0dbc48d72b4f0f265052c9013 internal/indexer/file_meta.go internal/indexer/incremental_batch.go internal/indexer/member_links.go internal/resolver/inference_declared_cleanup.go
	# The dependencies of a saved go.mod.
	edit modules internal/indexer/incremental_contracts.go \
		'plan.Files = append(plan.Files, idx.restoreGoModDependencies(graphPath, src, dependencies)...)' \
		'_ = dependencies'
	# Calls that several methods of the same repository could answer.
	old calls 761bcf8b4dd931d6e011cca8ea93e0b76919f12c internal/resolver/cross_repo.go
	with ./internal/indexer "${links[@]}" "${modules[@]}" "${calls[@]}" TestSaveKeepsCrossRepositoryCalls
	without links ./internal/indexer "${links[@]}"
	without modules ./internal/indexer "${modules[@]}"
	without calls ./internal/indexer "${calls[@]}" any:TestSaveKeepsCrossRepositoryCalls
	verdicts=(TestCrossRepoResolveAll_SameRepoNameStaysUnresolved TestCrossRepoResolveAll_SameRepoMethodNameStaysUnresolved)
	with ./internal/resolver "${verdicts[@]}" TestPropertyCrossRepoResolutionSameRepoVerdict
	without calls ./internal/resolver "${verdicts[@]}" any:TestPropertyCrossRepoResolutionSameRepoVerdict
	;;
2)
	# An extended config that is ignored by git or missing.
	edit lookup internal/parser/tsalias/tsalias.go \
		'return nearest == nil || len(nearest.DirPrefix) <= len(dir)' \
		'return nearest == nil || len(dir) >= 0'
	edit reuse internal/indexer/builder_generation.go \
		'row.Reason == graphview.ReasonExtendedConfigMissing' \
		'row.Reason == "off"'
	edit mark internal/indexer/resolution_inputs.go \
		$'\tif inputs == nil {\n\t\treturn nil\n\t}\n\tvar out []tsalias' \
		$'\tif inputs == nil || len(plan.indexed) >= 0 {\n\t\treturn nil\n\t}\n\tvar out []tsalias'
	with ./internal/parser/tsalias TestMissesFollowsTheAliasLookup
	without lookup ./internal/parser/tsalias TestMissesFollowsTheAliasLookup
	with ./internal/indexer "${config[@]}"
	without reuse ./internal/indexer TestMissingExtendedConfigDoesNotRepeatBuilds TestCommitLayerDeclaresAnIgnoredExtendedConfig
	without mark ./internal/indexer "${config[@]}"
	with ./internal/mcp TestIgnoredExtendedConfigIsMarkedOnCallersAndUsages
	without mark ./internal/mcp TestIgnoredExtendedConfigIsMarkedOnCallersAndUsages
	;;
3)
	# Contract records that an earlier release wrote: their rebuild.
	rebuild=(TestContractReceiptsOfAnEarlierReleaseAreRebuiltOnce TestContractReceiptThatCannotBeRenewedOrdersNoSecondRebuild
		TestContractFailureEnvelopeOfAnEarlierReleaseIsRenewed TestContractRepairDoesNotRetryAReceiptItCannotRenew
		TestContractBaselineWithAnUnreadableFileAndACurrentReceipt TestContractBaselineJobWaitsForASlot
		TestContractBaselinePausesAfterAJobThatChangedNothing)
	old rebuild 6b24953e6f2619bec768b686a6704a8b74d43269 internal/indexer/contract_analysis_scheduler.go internal/indexer/contract_baseline_reconcile.go internal/indexer/contract_capture_receipt_facts.go internal/indexer/contract_stuck_repair.go
	with ./internal/indexer "${rebuild[@]}"
	without rebuild ./internal/indexer "${rebuild[@]}"
	# The messages that name the file, in the commit that added them.
	git worktree add --detach "$work/messages" 6b24953e6f2619bec768b686a6704a8b74d43269 > /dev/null 2>&1 || exit 2
	cd "$work/messages" || exit 2
	messages=(TestContractCaptureNamesAReceiptOfAnEarlierVersion TestContractCaptureLeavesAnOlderBaselineToTheRebuild
		TestContractCaptureReportsAnAbsentRowOnlyForAFileOnDisk TestContractLinkedCaptureReportsAnAbsentPrimaryRowAndRefuses
		TestContractCaptureKeepsRefusingASettledFirstReceiptAsIncomplete)
	old messages 0a9b5970be5debdf7c5655038206b36eb132a5ae internal/contracts/load_from_graph_checked.go internal/graph/contract_file_projection.go internal/graph/contract_repo_projection.go internal/graph/store_sqlite/contract_repo_projection.go internal/indexer/contract_capture_receipt_facts.go internal/indexer/contract_followup_capture.go
	with ./internal/contracts TestCheckedContractRegistryNamesTheEdgeWithoutAContract
	without messages ./internal/contracts TestCheckedContractRegistryNamesTheEdgeWithoutAContract
	with ./internal/graph TestContractIDProjectionNamesTheEdgeWithoutASource
	without messages ./internal/graph TestContractIDProjectionNamesTheEdgeWithoutASource
	with ./internal/indexer "${messages[@]}"
	without messages ./internal/indexer "${messages[@]}"
	cd "$top" || exit 2
	;;
*)
	echo "PART must be 1, 2 or 3"
	exit 2
	;;
esac
echo "== done ($(date -u +%T))"
if [ $bad = 0 ]; then echo "RESULT all as expected"; else echo "RESULT something is not as expected"; fi
exit $bad
