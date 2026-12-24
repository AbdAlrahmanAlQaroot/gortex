#!/usr/bin/env bash
# A combined branch: does everything still compile together, and do the tables
# and version numbers that several changes touch still fit?
# The full test suite runs in the pull request itself.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
bad=0
step() {
	local name=$1 log start=$SECONDS code
	shift
	log=$(mktemp)
	"$@" > "$log" 2>&1
	code=$?
	if [ $code = 0 ]; then
		echo "RESULT ok   $name ($((SECONDS - start)) s)"
	else
		echo "RESULT BAD  $name: exit $code ($((SECONDS - start)) s)"
		head -n 300 "$log"
		bad=1
	fi
}
formatted() {
	local base files out
	git fetch -q --no-tags origin main || return 2
	base=$(git merge-base HEAD^ FETCH_HEAD) || return 2
	files=$(git diff --name-only --diff-filter=d "$base" HEAD^ -- '*.go' | grep -v '/testdata/')
	echo "$(printf '%s\n' "$files" | grep -c .) changed Go files"
	[ -z "$files" ] && return 0
	out=$(printf '%s\n' "$files" | xargs gofmt -l) || return 1
	[ -z "$out" ] || { echo "not formatted:"; echo "$out"; return 1; }
}
tests() {
	local package=$1 pattern=$2 log
	log=$(mktemp)
	go test "${flags[@]}" -count=1 -v -run "$pattern" "$package" > "$log" 2>&1
	local code=$? passed
	passed=$(grep -c '^--- PASS' "$log")
	grep -E '^--- |^ok|^FAIL' "$log" >&2
	if [ $code != 0 ] || [ "$passed" = 0 ]; then
		echo "RESULT BAD  $package $pattern: exit $code, $passed passed"
		grep -vE '^=== |store_sqlite: |^--- PASS' "$log" | grep -B 40 -A 6 -E -- '--- FAIL|^panic:|DATA RACE|^#|: undefined' | head -n 300
		bad=1
	else
		echo "RESULT ok   $package $pattern: $passed passed"
	fi
}
git log -1 --format='tested commit %H %s' HEAD^
step 'every package loads (go list -test)' bash -c 'go list -test ./... > /dev/null'
step 'formatting' formatted
step 'go vet of all packages' go vet "${flags[@]}" ./...
for half in 1 2; do
	step "go vet of internal/indexer, half $half" go vet "${flags[@]}" -tags "gortex_indexer_sharded gortex_indexer_shard$half" ./internal/indexer
done
tests ./internal/resolver '^TestResolverVersionIsPinned$'
tests ./internal/mcp '^(TestClosedTools.*|TestContractCoreCapabilityTable.*)$'
tests ./internal/indexer '^TestDeltaWriterCapabilityChecklistIsComplete$'
# The tests of the changes in this branch.
tests ./cmd/gortex '^(TestLaunchdReload.*|TestRunTrack.*|TestAgentsRenderGolden)$'
tests ./internal/mcp '^(TestAcquireAnalyzeAdmission.*|TestAbandonedExpensiveAnalysis.*|TestAnalysisBusyReply.*|TestExpensiveAnalyze.*|TestCancelledHolder.*|TestDeadCodeWorkspace.*|TestAnalyzeDeadCode.*|TestLocalizationInProgress.*|TestResolveFilePath.*|TestArgRead.*)$'
tests ./internal/graph/store_sqlite '^(TestHotspotPreparationReads.*|TestWholeStoreScans.*)$'
tests ./internal/indexer '^TestFold.*$'
tests ./internal/hooks 'Antigravity'
tests ./internal/agents/antigravity '.'
tests ./bench/load '^TestEditConsumer.*$'
# The tests of long calls, shared change checks, worktree searches and safe cuts.
tests ./cmd/gortex '^(TestServiceEnv.*|TestDispatcherWrappers.*)$'
tests ./internal/daemon '^(TestToolBudget.*|TestLong.*|TestMCPToolCallBudget|TestLaunchRequest.*|TestPrepareDispatchContext.*|TestDaemonRefusal.*)$'
tests ./internal/analysis '^TestDiffIdentity.*$'
tests ./internal/llm/agent '^TestRunReports.*$'
tests ./internal/graph/store_sqlite '^TestReindex.*$'
tests ./internal/indexer '^(TestActivationAdmitted.*|TestSetPrimary.*|TestSearch.*|TestDormant.*|TestCheckoutSearch.*)$'
tests ./internal/mcp '^(TestDetect.*|TestDiffPrediction.*|TestBoundTool.*|TestFastTool.*|TestFacadeCalls.*|TestAnalyzeBudget.*|TestAsk.*|TestLongCall.*|TestCallProgress.*|TestToolLatency.*|TestLoggedCall.*|TestRetrieval.*|TestIndexHealthRefresh.*|TestSearchText.*|TestCheckoutTextUnserved.*)$'
# The tests of the changes that came after the first combined check.
tests ./scripts/ci-result '.'
tests ./internal/indexer '^(TestNamingWorker.*|TestIdentityBudget.*|TestWarmupSerialRetry.*)$'
tests ./internal/parser/languages '^TestPy.*$'
tests ./internal/resolver '^(TestCrossRepo.*|TestPropertyCrossRepo.*|TestFn.*|TestFullPassForgets.*|TestInterleaved.*)$'
tests ./internal/indexer '^(TestStaleLangs.*|TestExtractorVersion.*|TestSaveKeeps.*|Test.*Cancelled.*|TestDirectBuildRecords.*|TestPostResolve.*|Test.*Parked.*|TestSaveWithPassed.*|TestBodyAfter.*|TestOvertaken.*|TestContinuousEdits.*|TestImpactBetween.*|TestFinishedCatchup.*|TestSav.*Dataflow.*|TestArgumentStarts.*|TestReplacingDetached.*|TestWorkingTreeLayers.*|Test.*TestEdges.*|TestMarkTest.*)$'
# The tests of a repository that is being removed, a refused write at startup
# and argument links into another module.
tests ./cmd/gortex '^(Test.*Untrack.*|TestStartupGraph.*|TestRefusedStartup.*|TestLostArgument.*|TestIncompleteStartup.*|TestCheckouts.*)$'
tests ./internal/graph/store_sqlite '^TestRebindOutlasts.*$'
tests ./internal/serverstack '^TestShutdownDoes.*$'
tests ./internal/resolver '^TestGoModule.*$'
tests ./internal/indexer '^TestGo.*(Module|Argument).*$'
# The tests of a base_ref without a scope, the name search in a new worktree and
# the build a save had to wait for.
tests ./internal/mcp '^(TestBaseRefSelects.*|TestSourcesOtherThan.*|TestRequestDiffScope.*|TestDetectTarget.*|TestDiffContext.*|TestSourceName.*|TestSourceSearch.*|TestChangeFile.*|TestReview.*|TestCritique.*)$'
tests ./internal/indexer '^(TestByteMutation.*|TestStoppedBuild.*)$'
# Paged edge reads stop at a row-id window.
tests ./internal/graph/store_sqlite '^(TestAnalysisEdgePages.*|TestUnresolvedEdgePage.*|TestUnresolvedIterator.*|TestReadUnresolved.*|TestEdgesLight.*|Test.*RowIDWindow.*|TestGenerationScan.*)$'
# The links of the git history stay when a file is read again.
tests ./internal/cochange '.'
tests ./internal/graph '^TestDeltaWriter.*$'
tests ./internal/graph/store_sqlite '^TestReplaceFiles.*$'
tests ./internal/indexer '^TestSaveKeepsTheLinksOfTheGitHistory$'
tests ./internal/mcp '^(TestEveryRepositoryIsMined.*|TestAFailedMine.*|Test.*CoChange.*)$'
# Every test that was added or changed since the last combined version.
since=98cdcc36f77ecb518ecd633da887f04636b80485
if git cat-file -e "$since^{commit}"; then
	git diff "$since" HEAD^ -- '*_test.go' > "$RUNNER_TEMP/tests.diff"
	python3 - "$RUNNER_TEMP/tests.diff" > "$RUNNER_TEMP/tests.txt" <<'PY'
import collections, re, sys
package, found = None, collections.defaultdict(set)
for line in open(sys.argv[1], errors='replace'):
    if line.startswith('+++ '):
        package = line[6:].strip().rsplit('/', 1)[0]
    match = re.match(r'^(?:\+|@@.*@@ )func (Test\w+)\(', line)
    if match and package:
        found[package].add(match.group(1))
for package in sorted(found):
    print(package, '^(' + '|'.join(sorted(found[package])) + ')$')
PY
	while read -r package pattern; do
		tests "./$package" "$pattern"
	done < "$RUNNER_TEMP/tests.txt"
else
	echo "RESULT BAD  the last combined version is not in the history"
	bad=1
fi
[ $bad = 0 ] && echo 'RESULT all good' || echo 'RESULT something failed'
exit $bad
