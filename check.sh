#!/usr/bin/env bash
# Batch tests that failed now and then on a loaded machine: before the change and with it, three times alone and
# then six copies at once on one processor each.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=${RUNNER_TEMP:-/tmp}/batch
mkdir -p "$work"
tests='^(TestBatchWaitApplicabilityDoesNotExemptRejectedOrUnobservedRoutes|TestBatchAcknowledgementOriginalExecutionDuplicateEvictionAndRestart|TestBatchRollbackRequiresLiveHeldRecoveryPaths|TestBatchForwardWritesKeepTransactionAsOnlySourceAuthority|TestBatchSourceOperationsKeepHeldAuthorityThroughTerminalization|TestAtomicBatchLifecycleRecoveryRollsBackPartialMove|TestAtomicBatchLifecycleInvalidDigestAndOverlapRefused|TestPrepareBatchJournalRequiresExplicitExistenceState|TestAtomicBatchLifecycleAliasedPathsRefused|TestAtomicBatchMovesAndDeletesWholeFiles|TestAtomicBatchLifecyclePreconditionsWriteNothing|TestAtomicBatchLifecycleRollbackRestoresSources|TestAtomicBatchLifecycleRejectsSymlinkSource|TestAtomicBatchLifecycleIdempotentRetry|TestAtomicBatchLifecycleUsesDurableWriterForCreatedDestination|TestAtomicBatchLifecycleCommitsCreationsBeforeRemovals|TestValidateBatchCreateTargetRejectsLateDestination|TestBatchFileObservationRealHandlerCommitAndFailedWriter|TestBatchFileObservationRealRollbackRejectsSuccessfulWriter|TestBatchFileObservationRealReadmissionCannotReplaceOriginalTicket|TestBatchFileObservationActualAdmissionRefusesEarlyPublisher|TestBatchEvidenceV2NormalizedReplaceAll|TestBatchEvidenceV2LineEndings|TestBatchEvidenceV2MaskBudgetAcrossFiles|TestBatchEvidenceExactLimitAndUTF8Insertions|TestBatchEvidenceExplicitOmissions|TestBatchMutationSetCompleteFrontierReadmission|TestAtomicBatchReplayRecoversUntrackedPublication|TestBatchMutationSetUnsupportedAndSingleKeepPointAdmission|TestBatchMutationSetAdmissionErrorDoesNotSplitCommittedFrontier|TestAtomicBatchDurabilityOrderAndDirectoryDeduplication|TestAtomicBatchPreparedJournalSyncFailureWritesNoTargets|TestAtomicBatchTargetDirectorySyncFailureRollsBackDurably|TestAtomicBatchTerminalManifestFailureRetainsRecoveryBackups|TestAtomicBatchCommitJournalWarningSurvivesPublication|TestAtomicBatchRecoveryConflictRetainsBackup|TestAtomicBatchEditFileThroughSymlinkPreservesTargetPermissions|TestAtomicBatchSameFileIsSequentialAndIdempotent|TestAtomicBatchConcurrentIdempotencyWritesOnce|TestAtomicBatchSnapshotIsolatedFromCommitInProgress|TestAtomicBatchPreflightFailureWritesNothing|TestAtomicBatchCommitFailureRollsBackEveryFile|TestAtomicBatchCancellationBoundaries|TestAtomicBatchPendingSettlerJoinsBackgroundDrain|TestAtomicBatchTestServerJoinsSettlerBeforeCleanup|TestAtomicBatchDurableRecovery|TestAcknowledgementBatchForwardDurabilityAndSetFallback|TestAcknowledgementBatchFailedForwardWriteExcludesRollbackAndJournal|TestAcknowledgementBatchAdmissionKeepsOriginalSchedulerContext|TestAcknowledgementBatchMoveDeleteCountsForwardCallsOnly|TestAtomicBatchResponseAndStatusExposeOnlyBoundedTimingReference|TestEditOperationBatchRollbackAndCommittedJournalWarning|TestEditOperationRealBatchDetachedOriginalAndDuplicate|TestAtomicBatchSerializesConcurrentFileEdits|TestDurableBatchReleasesWholeFrontierBeforePublicationWait|TestAtomicBatch.*|TestBatch.*)$'
known='TestAtomicBatchACKDuringWatcherlessWarmup|TestAtomicBatchPendingGraphReceiptCompletesWithoutDuplicateAdmission'
bad=0
go vet ./internal/mcp && echo 'RESULT ok   vet' || { echo 'RESULT BAD  vet'; bad=1; }
go test -c -o "$work/after.test" ./internal/mcp || exit 1
git worktree add -q --detach "$work/before" HEAD^^ && (cd "$work/before" && go test -c -o "$work/before.test" ./internal/mcp) || exit 1
git log -1 --format='before: %h %s' HEAD^^
failures() { grep -hE '^\s*--- FAIL|^panic' "$@" | sed 's/ (.*//' | sort | uniq -c; }
for side in before after; do
	dir=$PWD/internal/mcp
	[ $side = before ] && dir=$work/before/internal/mcp
	for i in 1 2 3; do (cd "$dir" && "$work/$side.test" -test.run "$tests" -test.v -test.timeout 10m > "$work/$side-alone-$i.txt" 2>&1); done
	echo "== $side, alone: $(grep -hc '^--- PASS' "$work/$side-alone-1.txt") tests pass in the first run; failures in three runs:"
	failures "$work/$side"-alone-*.txt
	start=$SECONDS
	for i in 1 2 3 4 5 6; do (cd "$dir" && GOMAXPROCS=1 "$work/$side.test" -test.run "$tests" -test.count=10 -test.timeout 40m > "$work/$side-loaded-$i.txt" 2>&1) & done
	wait
	echo "== $side, six at once, ten rounds each ($((SECONDS - start)) s), failures:"
	failures "$work/$side"-loaded-*.txt
done
others=$(grep -hE '^\s*--- FAIL|^panic' "$work"/after-*.txt | grep -vcE "$known")
if [ "$others" = 0 ]; then echo 'RESULT ok   with the change only the two known tests can fail'; else echo "RESULT BAD  $others other failures with the change"; bad=1; fi
go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 && "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/mcp/... > "$work/lint.txt" 2>&1 && echo 'RESULT ok   lint' || { echo 'RESULT BAD  lint'; tail -30 "$work/lint.txt"; bad=1; }
exit $bad
