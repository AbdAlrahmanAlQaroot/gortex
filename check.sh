#!/bin/bash
# After a save or a start that reads files again, an argument could be linked to a function of another module or of the
# standard library that only has the name of the called one. Part 1: the tests of a fix, also without parts of it, and
# lint. Parts 2, 3 and 4: all links of three repositories before and after the fix, in a new index, after an upgrade
# that reads every file again, after a save and after a start with a changed file, and the times.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/links
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=() plain=ok

step() { # <name> <command...>: runs it, shows the end of its output, or the failures
  local name=$1 from=$SECONDS
  shift
  echo "===== $name"
  if "$@" > "$work/step.log" 2>&1; then
    tail -n 25 "$work/step.log"
    plain=ok
    echo "RESULT ok: $name ($((SECONDS - from)) s)"
  else
    plain=bad
    failed+=("$name")
    grep -nE -- '--- FAIL|^FAIL|^panic|DATA RACE|\.go:[0-9]+:[0-9]+: ' "$work/step.log" | head -80
    grep -v 'store_sqlite: ' "$work/step.log" > "$work/step.txt"
    grep -A40 'Error Trace' "$work/step.txt" | head -160
    tail -n 60 "$work/step.txt"
    echo "RESULT FAILED: $name ($((SECONDS - from)) s)"
  fi
}

without() { # <file> <text> <replacement> <package> <tests>: the tests must fail when this part of the change is gone
  local from=$SECONDS
  [ $plain = ok ] || { echo "RESULT skipped, the tests fail without it: $1: \"$2\""; return; }
  cp "$1" "$work/kept"
  python3 - "$1" "$2" "$3" <<'PY' || { failed+=("change $1"); return; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, old, text.count(old))
open(path, 'w').write(text.replace(old, new))
PY
  if go test -count=1 -run "$5" "$4" > "$work/without.log" 2>&1; then
    [ -n "${MAYBE:-}" ] || failed+=("without: $2")
    echo "RESULT NOT NOTICED: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
  elif grep -q -- '--- FAIL' "$work/without.log"; then
    echo "RESULT noticed: $1: \"$2\" -> \"$3\" ($((SECONDS - from)) s)"
    grep -- '--- FAIL' "$work/without.log" | head -12
    grep -A12 'Error Trace' "$work/without.log" | head -14
  else
    failed+=("without: $2")
    echo "RESULT did not run: $1: \"$2\" -> \"$3\""
    tail -n 30 "$work/without.log"
  fi
  cp "$work/kept" "$1"
}


vet() { # with each half's tag
  go build ./... || return 1
  for n in 1 2; do
    go vet -tags "gortex_indexer_sharded gortex_indexer_shard$n" ./internal/indexer/... || return 1
  done
}

lint() {
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || return 1
  "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/indexer/... ./internal/resolver/...
}

only() { # <patches...>: the published state with only these changes
  git reset -q --hard && git clean -fdq internal
  for p in "$@"; do
    git apply --index "$work/$p.patch" || { failed+=("patch $p"); return 1; }
  done
  echo "===== only: $*"
  git diff --cached --stat | tail -n 12
}

cat > "$work/base.patch" <<'PATCH_END'
diff --git a/internal/config/gitignore_excludes.go b/internal/config/gitignore_excludes.go
index 9e1b1f044..cc2670f02 100644
--- a/internal/config/gitignore_excludes.go
+++ b/internal/config/gitignore_excludes.go
@@ -216,11 +216,14 @@ func gitConfigFiles(gitRoot string) []string {
 	dotGit := filepath.Join(gitRoot, ".git")
 	if info, err := os.Lstat(dotGit); err == nil && info.Mode().IsRegular() {
 		if target, ok := readGitDirPointerFile(dotGit); ok {
-			out = append(out, filepath.Join(target, "config"))
-			// config.worktree exists only for a linked worktree, which is
-			// exactly what a commondir file marks.
-			if _, ok := readCommonDirFile(target); ok {
+			// A linked worktree shares the repository config in the common
+			// dir, with its own config.worktree layered on top. A submodule's
+			// .git file has no commondir and keeps its config in target.
+			if common, ok := readCommonDirFile(target); ok {
+				out = append(out, filepath.Join(common, "config"))
 				out = append(out, filepath.Join(target, "config.worktree"))
+			} else {
+				out = append(out, filepath.Join(target, "config"))
 			}
 			return out
 		}
diff --git a/internal/config/gitignore_excludes_test.go b/internal/config/gitignore_excludes_test.go
index 683534051..851df4c96 100644
--- a/internal/config/gitignore_excludes_test.go
+++ b/internal/config/gitignore_excludes_test.go
@@ -236,6 +236,31 @@ func TestEffectiveExclude_LinkedWorktreeUsesCommonDirInfoExclude(t *testing.T) {
 		"the per-worktree info/ directory is not consulted")
 }
 
+// A linked worktree's `.git` file points at a per-worktree gitdir that has no
+// config of its own; git reads the shared config in the common dir.
+func TestEffectiveExclude_LinkedWorktreeHonoursCommonConfigCoreExcludesFile(t *testing.T) {
+	main := t.TempDir()
+	mkGitRepo(t, main)
+	ignoreFile := filepath.Join(main, "common-ignore")
+	require.NoError(t, os.WriteFile(ignoreFile, []byte("/from-common-config/\n"), 0o644))
+	setCoreExcludesFile(t, main, ignoreFile)
+
+	gitDir := filepath.Join(main, ".git", "worktrees", "wt")
+	require.NoError(t, os.MkdirAll(gitDir, 0o755))
+	require.NoError(t, os.WriteFile(filepath.Join(gitDir, "commondir"), []byte("../..\n"), 0o644))
+	worktree := t.TempDir()
+	require.NoError(t, os.WriteFile(filepath.Join(worktree, ".git"),
+		[]byte("gitdir: "+gitDir+"\n"), 0o644))
+
+	got, ok := coreExcludesFileSetting(worktree)
+	require.True(t, ok, "core.excludesFile from common config must be seen")
+	require.Equal(t, ignoreFile, got)
+
+	cm := newTestConfigManager(t)
+	cm.LoadWorkspaceConfig("r", worktree)
+	require.True(t, excludeMatcher(t, cm, "r").MatchRel("from-common-config/x.go"))
+}
+
 // `respect_gitignore: false` opts out of the whole layer, the extra sources
 // included: the flag says "do not read git's ignore files", not "read fewer".
 func TestEffectiveExclude_RespectGitignoreFalseSkipsExtraSources(t *testing.T) {
diff --git a/internal/indexer/builder_dedicated_claimed.go b/internal/indexer/builder_dedicated_claimed.go
index 68fc9e769..391d93385 100644
--- a/internal/indexer/builder_dedicated_claimed.go
+++ b/internal/indexer/builder_dedicated_claimed.go
@@ -912,8 +912,10 @@ func (b *SparseGenerationBuilder) claimedBaseCopyPlan(
 		return false, none, "generation zero indexed a dirty working tree"
 	case state.ExtractorVersions == "" || extractorVersions == "":
 		return false, none, "generation zero recorded no extractor versions"
-	case state.ExtractorVersions != extractorVersions && !b.claimedContractCopyPolicy(ctx, state, extractorVersions):
-		return false, none, "generation zero was indexed by different extractor versions"
+	case state.ExtractorVersions != extractorVersions:
+		if refusal := b.claimedContractCopyRefusal(ctx, state, extractorVersions); refusal != "" {
+			return false, none, refusal
+		}
 	}
 	// A cut-short replacement, or a resolve or contract pass that never
 	// ran, leaves a freshness row that does not describe generation zero's
diff --git a/internal/indexer/builder_dedicated_contract_copy.go b/internal/indexer/builder_dedicated_contract_copy.go
index e10558f7c..c65bf7bba 100644
--- a/internal/indexer/builder_dedicated_contract_copy.go
+++ b/internal/indexer/builder_dedicated_contract_copy.go
@@ -2,7 +2,7 @@ package indexer
 
 import (
 	"context"
-	"fmt"
+	"errors"
 
 	"github.com/zzet/gortex/internal/graph"
 	"github.com/zzet/gortex/internal/graph/store_sqlite"
@@ -12,27 +12,43 @@ import (
 // installed-producer marker. A current complete primary census can certify
 // that separate policy: the copy carries its actual receipts and actor.
 // Existing ready generations still require the exact full policy identity.
-func (b *SparseGenerationBuilder) claimedContractCopyPolicy(ctx context.Context, state graph.RepoIndexState, desired string) bool {
+// The returned reason is why the copy is refused, empty when it is not.
+func (b *SparseGenerationBuilder) claimedContractCopyRefusal(ctx context.Context, state graph.RepoIndexState, desired string) string {
 	if b.contractCoreRuntime == nil || desired != b.extractorVersionsFingerprint() || state.ExtractorVersions != extractorVersionsFingerprint() {
-		return false
+		return "generation zero was indexed by different extractor versions"
+	}
+	err := claimedContractCopyBaseline(ctx, b.Store.AtGeneration(generationZero), state.RepoPrefix)
+	switch {
+	case err == nil:
+		return ""
+	case errors.Is(err, errCopiedContractInputPending):
+		return "generation zero has no accepted contract inputs"
+	case errors.Is(err, errCopiedContractCensusMissing):
+		return "generation zero has no certified contract receipts"
+	default:
+		return "generation zero contract state is unreadable"
 	}
-	return claimedContractCopyBaseline(ctx, b.Store.AtGeneration(generationZero), state.RepoPrefix) == nil
 }
 
+var (
+	errCopiedContractInputPending  = errors.New("indexer: copied primary contract input is not accepted")
+	errCopiedContractCensusMissing = errors.New("indexer: copied primary contract census is not certified")
+)
+
 func claimedContractCopyBaseline(ctx context.Context, handle *store_sqlite.Store, repo string) error {
 	state, found, err := handle.ContractInputStateContext(ctx, repo, "")
 	if err != nil {
 		return err
 	}
 	if !found || !state.Accepted || state.InputVersion != contractCoreInputVersion || state.InputFingerprint == "" {
-		return fmt.Errorf("indexer: copied primary contract input is not accepted")
+		return errCopiedContractInputPending
 	}
 	baseline, err := handle.ContractBoundaryReceiptBaselineContext(ctx, repo, "")
 	if err != nil {
 		return err
 	}
 	if baseline == nil || baseline.Version != contractBoundaryReceiptVersion || baseline.Fingerprint == "" {
-		return fmt.Errorf("indexer: copied primary contract census is not certified")
+		return errCopiedContractCensusMissing
 	}
 	return nil
 }
diff --git a/internal/indexer/builder_dedicated_contract_copy_test.go b/internal/indexer/builder_dedicated_contract_copy_test.go
index 72b203de8..794a1ce45 100644
--- a/internal/indexer/builder_dedicated_contract_copy_test.go
+++ b/internal/indexer/builder_dedicated_contract_copy_test.go
@@ -60,7 +60,13 @@ func TestClaimedAsyncBaseCopiesCertifiedPrimaryWithoutReparse(t *testing.T) {
 }
 
 func TestClaimedAsyncBaseRefusesUncertifiedOrForeignPrimaryPolicy(t *testing.T) {
-	for _, kind := range []string{"legacy", "pending", "accepted_without_census", "extractor_changed", "runtime_absent"} {
+	for kind, want := range map[string]string{
+		"legacy":                  "generation zero has no accepted contract inputs",
+		"pending":                 "generation zero has no accepted contract inputs",
+		"accepted_without_census": "generation zero has no certified contract receipts",
+		"extractor_changed":       "generation zero was indexed by different extractor versions",
+		"runtime_absent":          "generation zero was indexed by different extractor versions",
+	} {
 		t.Run(kind, func(t *testing.T) {
 			ctx := context.Background()
 			b, req, _ := asyncClaimedCopyFixture(t)
@@ -88,8 +94,9 @@ func TestClaimedAsyncBaseRefusesUncertifiedOrForeignPrimaryPolicy(t *testing.T)
 			}
 			empty, err := b.Store.AtManagedGeneration(1)
 			require.NoError(t, err)
-			copy, _, _ := b.claimedBaseCopyPlan(ctx, empty, req.RootPath, req.RepoPrefix, req.Identity.TreeOID, req.Identity.ExtractorVersions, true, "")
+			copy, _, reason := b.claimedBaseCopyPlan(ctx, empty, req.RootPath, req.RepoPrefix, req.Identity.TreeOID, req.Identity.ExtractorVersions, true, "")
 			require.False(t, copy, "policy proof must not bless a legacy, pending, missing-baseline or mismatched source")
+			require.Equal(t, want, reason)
 		})
 	}
 }
diff --git a/internal/indexer/dataflow.go b/internal/indexer/dataflow.go
index 87ed22a66..e51b6ab29 100644
--- a/internal/indexer/dataflow.go
+++ b/internal/indexer/dataflow.go
@@ -2,6 +2,7 @@ package indexer
 
 import (
 	"context"
+	"slices"
 	"sort"
 	"strings"
 	"sync/atomic"
@@ -142,7 +143,9 @@ func liftDataflowParams(ctx context.Context, g graph.Store, logger *zap.Logger)
 		refusedFiles = appendUniqueSorted(nil, refusedFiles...)
 		again := time.Now()
 		refusedBefore := refusedRebinds(g)
-		materializeDataflowParamsForFilesInGraph(g, refusedFiles)
+		if err := materializeDataflowParamsForFilesInGraph(ctx, g, refusedFiles); err != nil {
+			return false, err
+		}
 		complete = refusedRebinds(g) == refusedBefore
 		logger.Warn("dataflow: the store refused a write; lifted the links of its files again",
 			zap.Int("files", len(refusedFiles)),
@@ -161,25 +164,61 @@ func liftDataflowParams(ctx context.Context, g graph.Store, logger *zap.Logger)
 	return complete, nil
 }
 
+// dataflowFilesPerHold bounds the files materialized under one hold of the
+// store's resolve mutex, which a save waits for. A whole repository can come
+// here after an upgrade and take a minute or more in all.
+const dataflowFilesPerHold = 32
+
 // materializeDataflowParamsForFilesInGraph materializes arg_of / returns_to
 // edges recorded in graphPaths against g without requiring a repository
 // Indexer. It acquires g.ResolveMutex() to serialize writes on shared stores
-// and releases it before returning.
-func materializeDataflowParamsForFilesInGraph(g graph.Store, graphPaths []string) {
+// and releases it after every dataflowFilesPerHold files, where it also stops
+// when ctx is cancelled.
+func materializeDataflowParamsForFilesInGraph(ctx context.Context, g graph.Store, graphPaths []string) error {
+	return materializeDataflowInHolds(ctx, g, graphPaths, callDataflowEdgesAt)
+}
+
+// materializeArgumentsIntoFilesInGraph materializes the arg_of edges that end
+// at a function declared in graphPaths, whichever file records them. When a
+// file is parsed again and a parameter changed, the arguments other files pass
+// to it go back to the function (argOfIntoSurvivingOwner).
+func materializeArgumentsIntoFilesInGraph(ctx context.Context, g graph.Store, graphPaths []string) error {
+	return materializeDataflowInHolds(ctx, g, graphPaths, argumentsAtFunctionsOf)
+}
+
+func materializeDataflowInHolds(ctx context.Context, g graph.Store, graphPaths []string, read func(graph.Store, []string) []*graph.Edge) error {
 	if g == nil {
-		return
+		return nil
 	}
-	graphPaths = appendUniqueSorted(nil, graphPaths...)
-	if len(graphPaths) == 0 {
-		return
+	for paths := range slices.Chunk(appendUniqueSorted(nil, graphPaths...), dataflowFilesPerHold) {
+		if err := ctx.Err(); err != nil {
+			return err
+		}
+		func() {
+			g.ResolveMutex().Lock()
+			defer g.ResolveMutex().Unlock()
+			rewriteDataflowBatch(g, read(g, paths))
+		}()
 	}
-	g.ResolveMutex().Lock()
-	defer g.ResolveMutex().Unlock()
-	for start := 0; start < len(graphPaths); start += deletedBatchFiles {
-		end := min(start+deletedBatchFiles, len(graphPaths))
-		paths := graphPaths[start:end]
-		rewriteDataflowBatchLegs(g, callDataflowEdgesAt(g, paths), nil, nil)
+	return nil
+}
+
+// argumentsAtFunctionsOf returns the arg_of edges that end at a function
+// declared in paths, and not at one of its parameters.
+func argumentsAtFunctionsOf(g graph.Store, paths []string) []*graph.Edge {
+	var ids []string
+	for _, nodes := range g.GetFileNodesByPaths(paths) {
+		for _, node := range nodes {
+			if node != nil && (node.Kind == graph.KindFunction || node.Kind == graph.KindMethod) {
+				ids = append(ids, node.ID)
+			}
+		}
 	}
+	var edges []*graph.Edge
+	for _, incoming := range graph.InEdgesByNodeIDsOfKinds(g, ids, []graph.EdgeKind{graph.EdgeArgOf}) {
+		edges = append(edges, incoming...)
+	}
+	return edges
 }
 
 // callDataflowEdgesAt returns the arg_of / returns_to edges recorded in paths.
diff --git a/internal/indexer/import_evidence_incremental_test.go b/internal/indexer/import_evidence_incremental_test.go
index dd2041ca9..e44b183e2 100644
--- a/internal/indexer/import_evidence_incremental_test.go
+++ b/internal/indexer/import_evidence_incremental_test.go
@@ -1156,7 +1156,7 @@ func TestImportEvidence_LocalRequireRenamedDestructuringAndMember(t *testing.T)
 				{From: argFrom, To: "src/lib/foo/index.js::foo", Kind: graph.EdgeArgOf, FilePath: "src/app/caller.js", Line: 1, Meta: map[string]any{"arg_position": 0}},
 			},
 		)
-		materializeDataflowParamsForFilesInGraph(g, []string{"src/app/caller.js"})
+		require.NoError(t, materializeDataflowParamsForFilesInGraph(t.Context(), g, []string{"src/app/caller.js"}))
 		var gotArgOf []string
 		for _, e := range g.GetOutEdges(argFrom) {
 			if e != nil && e.Kind == graph.EdgeArgOf {
diff --git a/internal/indexer/incremental_watcher_batch.go b/internal/indexer/incremental_watcher_batch.go
index 13ca880ad..876c179dc 100644
--- a/internal/indexer/incremental_watcher_batch.go
+++ b/internal/indexer/incremental_watcher_batch.go
@@ -1742,7 +1742,7 @@ func (mi *MultiIndexer) planIncrementalRepoResolution(
 					}
 				}
 				if len(foreignPostCrossRepo) > 0 {
-					materializeDataflowParamsForFilesInGraph(mi.graph, foreignPostCrossRepo)
+					_ = materializeDataflowParamsForFilesInGraph(context.Background(), mi.graph, foreignPostCrossRepo)
 					byOwner := make(map[string][]string)
 					var owners []string
 					for _, f := range foreignPostCrossRepo {
diff --git a/internal/indexer/multi.go b/internal/indexer/multi.go
index 93703dd85..c926a274d 100644
--- a/internal/indexer/multi.go
+++ b/internal/indexer/multi.go
@@ -97,6 +97,7 @@ type MultiIndexer struct {
 	graph                    graph.Store
 	relationsPending         atomic.Bool                        // restart batch has not published its shared resolver tail
 	startupLinksPending      atomic.Bool                        // restart batch has parsed files whose references no resolve has bound
+	startReboundFiles        map[string]struct{}                // files whose waiting calls the startup bound; only its own task uses it
 	recoveryRelationsPending atomic.Int32                       // recovered failed repos awaiting ResolveRecoveredRepo publication
 	boundRecoveryRelations   map[string]*boundRecoveryRelations // guarded by mu; releases pending debt on untrack or replacement
 	contractCoreRuntime      atomic.Pointer[ContractCoreRuntimeHooks]
@@ -2428,11 +2429,18 @@ func (mi *MultiIndexer) RunPreEnrichResolveFiles(ctx context.Context, files []st
 		}
 		incomingRefused = admission.Refused
 		if !incomingRefused {
-			stats := mi.runMasterResolveFiles(files, true)
-			if stats != nil && (len(stats.DroppedFiles) != 0 || stats.WriteRefused) {
-				return fmt.Errorf("%w: warm binding write did not apply; %d caller edges need retry", resolver.ErrReindexWriteRefused, len(stats.DroppedFiles))
+			if stats := mi.runMasterResolveFiles(files, true); stats != nil {
+				incomingRefused = stats.IncomingAdmissionRefused
+				// Kept if a later step fails: the pass that repeats this one
+				// finds these calls bound already.
+				if mi.startReboundFiles == nil {
+					mi.startReboundFiles = make(map[string]struct{}, len(stats.ReboundFiles))
+				}
+				maps.Copy(mi.startReboundFiles, stats.ReboundFiles)
+				if len(stats.DroppedFiles) != 0 || stats.WriteRefused {
+					return fmt.Errorf("%w: warm binding write did not apply; %d caller edges need retry", resolver.ErrReindexWriteRefused, len(stats.DroppedFiles))
+				}
 			}
-			incomingRefused = stats != nil && stats.IncomingAdmissionRefused
 		}
 		if incomingRefused {
 			mi.logger.Info("startup resolve: incoming references of the changed files exceed the exact-pass bound; running the whole-graph pass",
@@ -2478,9 +2486,56 @@ func (mi *MultiIndexer) RunPreEnrichResolveFiles(ctx context.Context, files []st
 	if err := context.Cause(ctx); err != nil {
 		return err
 	}
+	// Answers about calls and references do not wait for the rest.
+	mi.CompleteStartupLinks()
+	if !incomingRefused {
+		// The whole-graph pass does this itself (runMasterResolveHookedContext).
+		if err := mi.materializeStartDataflow(ctx, files); err != nil {
+			return err
+		}
+	}
+	mi.startReboundFiles = nil
 	return finishWarmResolutions(pending)
 }
 
+// materializeStartDataflow links arguments to parameters and results to the
+// called functions after a start resolved only files. Parsing a file again
+// leaves both at the function, in the file itself and in the callers of a
+// function whose parameters changed. So do the files whose waiting calls the
+// resolve bound. After a refused write the step runs once more by itself, as the
+// whole-graph pass does.
+func (mi *MultiIndexer) materializeStartDataflow(ctx context.Context, files []string) error {
+	started := time.Now()
+	recorded := appendUniqueSorted(files, slices.Collect(maps.Keys(mi.startReboundFiles))...)
+	if len(recorded) == 0 {
+		return nil
+	}
+	link := func() (complete bool, err error) {
+		refusedBefore := refusedRebinds(mi.graph)
+		if err := materializeDataflowParamsForFilesInGraph(ctx, mi.graph, recorded); err != nil {
+			return false, err
+		}
+		if err := materializeArgumentsIntoFilesInGraph(ctx, mi.graph, files); err != nil {
+			return false, err
+		}
+		return refusedRebinds(mi.graph) == refusedBefore, nil
+	}
+	complete, err := link()
+	if err == nil && !complete {
+		mi.logger.Warn("startup resolve: the store refused a write; linking the arguments again")
+		complete, err = link()
+	}
+	if err != nil {
+		return err
+	}
+	if !complete {
+		return fmt.Errorf("link arguments to parameters: %w", resolver.ErrReindexWriteRefused)
+	}
+	mi.logger.Info("startup resolve: arguments linked to parameters",
+		zap.Int("files", len(recorded)), zap.Duration("elapsed", time.Since(started)))
+	return nil
+}
+
 // afterDeferredGoModSnapshot and beforeDeferredGoModWrite are test
 // observation points: between the drain's registry snapshot and its first
 // repository, and inside one repository's admitted step before it writes.
diff --git a/internal/indexer/pre_enrich_refusal_fallback_test.go b/internal/indexer/pre_enrich_refusal_fallback_test.go
index fbc76584a..5074b727a 100644
--- a/internal/indexer/pre_enrich_refusal_fallback_test.go
+++ b/internal/indexer/pre_enrich_refusal_fallback_test.go
@@ -92,6 +92,11 @@ func TestRunPreEnrichResolveFilesFallsBackOnIncomingRefusal(t *testing.T) {
 			} else {
 				require.Equal(t, 1, exactPasses)
 			}
+			linked := 1
+			if tc.refuseSame || tc.refuseFrom > 0 {
+				linked = 0 // the whole-graph pass has done it
+			}
+			require.Equal(t, linked, logs.FilterMessage("startup resolve: arguments linked to parameters").Len())
 		})
 	}
 }
diff --git a/internal/indexer/repository_mutation_coordinator.go b/internal/indexer/repository_mutation_coordinator.go
index fb98c8442..ec2dbce68 100644
--- a/internal/indexer/repository_mutation_coordinator.go
+++ b/internal/indexer/repository_mutation_coordinator.go
@@ -2264,6 +2264,9 @@ func (idx *Indexer) withOutputGenerationSource(
 	if err != nil {
 		return err
 	}
+	// Begin was the last wait; what follows is the work.
+	ctx, endWork := laneWorkContext(ctx)
+	defer endWork()
 	current := idx
 	if idx.contractCoreRuntime.Load() != nil && entry != OutputEntryRepositoryTopology {
 		// Point/watch doors use the live executor after acquiring their lane.
diff --git a/internal/indexer/start_argument_links_test.go b/internal/indexer/start_argument_links_test.go
new file mode 100644
index 000000000..2825b18cf
--- /dev/null
+++ b/internal/indexer/start_argument_links_test.go
@@ -0,0 +1,282 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard1
+
+package indexer
+
+import (
+	"context"
+	"errors"
+	"fmt"
+	"maps"
+	"path/filepath"
+	"slices"
+	"strings"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+	"go.uber.org/zap"
+
+	"github.com/zzet/gortex/internal/config"
+	"github.com/zzet/gortex/internal/graph"
+	"github.com/zzet/gortex/internal/graph/store_sqlite"
+	"github.com/zzet/gortex/internal/resolver"
+	"github.com/zzet/gortex/internal/search"
+)
+
+// startWorkspace is a daemon's view of some repositories in one workspace, from
+// one start to the next.
+type startWorkspace struct {
+	t     *testing.T
+	repos []config.RepoEntry
+	store graph.Store
+	mi    *MultiIndexer
+	// repeats counts the resolves repeated because the store refused a write.
+	repeats int
+}
+
+// newStartWorkspace starts on an empty store, so every file is parsed and the
+// whole graph is resolved. files are named <repository>/<path>.
+func newStartWorkspace(t *testing.T, files map[string]string) *startWorkspace {
+	t.Helper()
+	w := &startWorkspace{t: t, store: builderOpenStore(t, "links")}
+	roots := make(map[string]string)
+	for _, name := range slices.Sorted(maps.Keys(files)) {
+		repo, rel, _ := strings.Cut(name, "/")
+		if roots[repo] == "" {
+			roots[repo] = t.TempDir()
+			w.repos = append(w.repos, config.RepoEntry{Name: repo, Path: roots[repo], Workspace: "shared"})
+		}
+		writeFileMk(t, filepath.Join(roots[repo], filepath.FromSlash(rel)), files[name])
+	}
+	w.open()
+	w.mi.BeginParallelBatch()
+	require.NoError(t, w.mi.RunRepositoryTopologyBatch(t.Context(), func(ctx context.Context) error {
+		for _, repo := range w.repos {
+			if _, err := w.mi.TrackRepoCtx(ctx, repo); err != nil {
+				return err
+			}
+		}
+		return nil
+	}))
+	require.NoError(t, w.mi.RunPreEnrichResolve(t.Context(), nil, nil))
+	require.True(t, w.mi.RunDeferredPassesAllResult(t.Context()).CrossRepoComplete)
+	w.mi.EndBatch()
+	return w
+}
+
+func (w *startWorkspace) open() {
+	w.t.Helper()
+	cfg := &config.GlobalConfig{Repos: w.repos}
+	cfg.SetConfigPath(filepath.Join(w.t.TempDir(), "config.yaml"))
+	require.NoError(w.t, cfg.Save())
+	manager, err := config.NewConfigManager(cfg.ConfigPath())
+	require.NoError(w.t, err)
+	mi := NewMultiIndexer(w.store, newTestRegistry(), search.NewNull(), manager, zap.NewNop())
+	w.t.Cleanup(func() { require.NoError(w.t, mi.Close(context.Background())) })
+	w.mi = mi
+}
+
+// restart stops, writes one file and starts again, which parses and resolves
+// that file only. ready runs when the first answers are possible.
+func (w *startWorkspace) restart(name, content string, ready func()) {
+	w.t.Helper()
+	mtimes := make(map[string]map[string]int64)
+	for _, repo := range w.repos {
+		mtimes[repo.Name] = w.mi.FileMtimes(repo.Name)
+	}
+	require.NoError(w.t, w.mi.Close(context.Background()))
+	changed, rel, _ := strings.Cut(name, "/")
+	at := slices.IndexFunc(w.repos, func(repo config.RepoEntry) bool { return repo.Name == changed })
+	bumpMtime(w.t, filepath.Join(w.repos[at].Path, filepath.FromSlash(rel)), content)
+	w.open()
+	w.mi.BeginParallelBatch()
+	plans := make(map[string]DerivedInvalidationPlan)
+	require.NoError(w.t, w.mi.RunRepositoryTopologyBatch(w.t.Context(), func(ctx context.Context) error {
+		for _, repo := range w.repos {
+			result, err := w.mi.ReconcileRepoCtx(ctx, repo, mtimes[repo.Name])
+			if err != nil {
+				return err
+			}
+			if result != nil && result.StaleFileCount > 0 {
+				require.False(w.t, result.FullRetrack)
+				plans[repo.Name] = result.DerivedInvalidation
+			}
+		}
+		return nil
+	}))
+	require.Equal(w.t, []string{changed}, slices.Collect(maps.Keys(plans)))
+	require.Equal(w.t, []string{name}, plans[changed].Files)
+	err := w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+	if errors.Is(err, resolver.ErrReindexWriteRefused) {
+		w.repeats++
+		err = w.mi.RunPreEnrichResolveFiles(w.t.Context(), plans[changed].Files, ready)
+	}
+	require.NoError(w.t, err)
+	require.True(w.t, w.mi.RunDeferredPassesAllResult(w.t.Context()).CrossRepoComplete)
+	w.mi.ResetBatch()
+	w.mi.RunIncrementalDerivedPasses(w.t.Context(), plans)
+}
+
+// links are the calls with the ways their arguments and results take.
+func (w *startWorkspace) links() []string {
+	var out []string
+	for _, e := range w.store.AllEdges() {
+		switch e.Kind {
+		case graph.EdgeCalls, graph.EdgeArgOf, graph.EdgeReturnsTo, graph.EdgeValueFlow:
+			out = append(out, fmt.Sprintf("%s -%s-> %s @%s:%d", e.From, e.Kind, e.To, e.FilePath, e.Line))
+		}
+	}
+	slices.Sort(out)
+	return out
+}
+
+// A start that parses and resolves only the file changed since the last one
+// leaves the arguments and results of calls as a new index does: at the
+// parameters and at the called function. That holds for the calls in the file
+// and for those of other files into it.
+func TestStartLinksArgumentsOfChangedFiles(t *testing.T) {
+	const (
+		mod  = "module example.org/app\n\ngo 1.24\n"
+		use  = "package app\n\nfunc Use(n int) int {\n\tm := near(n)\n\treturn m\n}\n"
+		near = "package app\n\nfunc near(v int) int { return v }\n"
+	)
+	one := map[string]string{"app/go.mod": mod, "app/use.go": use, "app/near.go": near}
+	two := map[string]string{
+		"app/go.mod":  mod,
+		"app/near.go": near,
+		"app/use.go":  "package app\n\nimport \"example.org/lib/far\"\n\nfunc Use(n int) int {\n\tm := near(n)\n\tk := far.Far(m)\n\treturn k\n}\n",
+		"lib/go.mod":  "module example.org/lib\n\ngo 1.24\n", "lib/far/far.go": "package far\n\nfunc Far(w int) int { return w }\n",
+		"lib/far/near.go": "package far\n\nfunc near() {}\n",
+	}
+	// Not just a comment: a file with unchanged definitions keeps its links.
+	const again = "\nfunc Again(n int) int { return near(n) }\n"
+	const linked = "app/use.go::Use#param:n -arg_of-> app/near.go::near#param:v @app/use.go:"
+	// Changed parameters take the results from the callers until their own files
+	// are saved, after a save as well (#2776).
+	const lost = "app/near.go::near -returns_to-> app/use.go::Use#local:m@+2 @app/use.go:4"
+	for name, tc := range map[string]struct {
+		files         map[string]string
+		file, content string
+		want          string
+		lost          string // the link of a new index that the start loses
+	}{
+		"calling file":              {one, "app/use.go", use + again, linked, ""},
+		"called file":               {one, "app/near.go", near + "\nfunc more() {}\n", linked, ""},
+		"parameter renamed":         {one, "app/near.go", "package app\n\nfunc near(w int) int { return w }\n", strings.Replace(linked, "param:v", "param:w", 1), lost},
+		"function written later":    {map[string]string{"app/go.mod": mod, "app/use.go": use, "app/near.go": "package app\n"}, "app/near.go", near, linked, ""},
+		"calling file of two":       {two, "app/use.go", two["app/use.go"] + again, linked, ""},
+		"called file of the second": {two, "lib/far/far.go", "package far\n\nfunc Far(x int) int { return x }\n", "app/use.go::Use#local:m@+2 -arg_of-> lib/far/far.go::Far#param:x @app/use.go:7", ""},
+	} {
+		t.Run(name, func(t *testing.T) {
+			w := newStartWorkspace(t, tc.files)
+			started := false
+			w.restart(tc.file, tc.content, func() {
+				started = true
+				if tc.file != "app/use.go" {
+					return
+				}
+				// The first answers do not wait for this step.
+				require.False(t, slices.ContainsFunc(w.links(), func(link string) bool {
+					return strings.Contains(link, "-arg_of-> app/near.go::near#param:")
+				}))
+			})
+			require.True(t, started)
+			files := maps.Clone(tc.files)
+			files[tc.file] = tc.content
+			fresh := newStartWorkspace(t, files).links()
+			for _, want := range []string{tc.want, "app/near.go::near -returns_to-> "} {
+				require.True(t, slices.ContainsFunc(fresh, func(link string) bool { return strings.HasPrefix(link, want) }), "a new index has no %s:\n%s", want, strings.Join(fresh, "\n"))
+			}
+			if tc.lost != "" {
+				require.Contains(t, fresh, tc.lost)
+				fresh = slices.DeleteFunc(fresh, func(link string) bool { return link == tc.lost })
+			}
+			require.Equal(t, fresh, w.links())
+		})
+	}
+}
+
+// refusingLinkStore refuses the first writes that lead an argument on to its
+// parameter or a result to its function, as a store does whose writer stays busy.
+type refusingLinkStore struct {
+	*store_sqlite.Store
+	refuse, refused int64
+	refusing        func()
+}
+
+func (s *refusingLinkStore) RefusedRebinds() int64 { return s.refused }
+
+func (s *refusingLinkStore) ReindexEdges(batch []graph.EdgeReindex) {
+	if s.refused < s.refuse && slices.ContainsFunc(batch, func(r graph.EdgeReindex) bool {
+		return r.Edge.Kind == graph.EdgeReturnsTo || r.Edge.Kind == graph.EdgeArgOf && strings.Contains(r.Edge.To, "#param:")
+	}) {
+		s.refused++
+		s.refusing()
+		return
+	}
+	s.Store.ReindexEdges(batch)
+}
+
+// A refused write is not lost: the step repeats it by itself, and if that is
+// refused as well, the start resolves its files again. The repeated resolve finds
+// the call of the unchanged file bound already and must still link its result. The
+// other links are complete by then, so nothing that needs only them waits.
+func TestStartLinksArgumentsAfterRefusedWrites(t *testing.T) {
+	const near = "package app\n\nfunc near(v int) int { return v }\n"
+	files := map[string]string{
+		"app/go.mod":  "module example.org/app\n\ngo 1.24\n",
+		"app/use.go":  "package app\n\nfunc Use(n int) int {\n\tm := near(n)\n\treturn m\n}\n",
+		"app/near.go": "package app\n",
+	}
+	written := maps.Clone(files)
+	written["app/near.go"] = near
+	fresh := newStartWorkspace(t, written).links()
+	// Each try writes the links of the calls first and then those into the file.
+	for name, tc := range map[string]struct {
+		refuse  int64
+		repeats int
+	}{"one": {1, 0}, "both tries": {4, 1}} {
+		t.Run(name, func(t *testing.T) {
+			w := newStartWorkspace(t, files)
+			store := &refusingLinkStore{Store: w.store.(*store_sqlite.Store), refuse: tc.refuse}
+			store.refusing = func() { require.False(t, w.mi.StartupLinksPending()) }
+			w.store = store
+			w.restart("app/near.go", near, func() {
+				if w.repeats == 0 {
+					require.True(t, w.mi.StartupLinksPending())
+				}
+			})
+			require.Equal(t, tc.refuse, store.refused)
+			require.Equal(t, tc.repeats, w.repeats)
+			require.Equal(t, fresh, w.links())
+		})
+	}
+}
+
+// cancellingStore cancels a context at the first read of the nodes of files.
+type cancellingStore struct {
+	graph.Store
+	cancel context.CancelFunc
+	read   int
+}
+
+func (s *cancellingStore) GetFileNodesByPaths(paths []string) map[string][]*graph.Node {
+	s.read += len(paths)
+	s.cancel()
+	return s.Store.GetFileNodesByPaths(paths)
+}
+
+// A whole repository can need the step after an upgrade. A save waits for one
+// group of files at most, and a stop for no more either.
+func TestStartLinksArgumentsInGroupsOfFiles(t *testing.T) {
+	ctx, cancel := context.WithCancel(t.Context())
+	defer cancel()
+	store := &cancellingStore{Store: graph.New(), cancel: cancel}
+	var files []string
+	for i := range 3 * dataflowFilesPerHold {
+		files = append(files, fmt.Sprintf("app/f%03d.go", i))
+	}
+	require.ErrorIs(t, materializeArgumentsIntoFilesInGraph(ctx, store, files), context.Canceled)
+	require.Equal(t, dataflowFilesPerHold, store.read)
+	require.True(t, store.ResolveMutex().TryLock())
+	store.ResolveMutex().Unlock()
+}
diff --git a/internal/indexer/watcher_lane_limit_test.go b/internal/indexer/watcher_lane_limit_test.go
new file mode 100644
index 000000000..8d6b173fe
--- /dev/null
+++ b/internal/indexer/watcher_lane_limit_test.go
@@ -0,0 +1,167 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard2
+
+package indexer
+
+import (
+	"context"
+	"path/filepath"
+	"sync"
+	"testing"
+	"time"
+
+	"github.com/stretchr/testify/require"
+	"go.uber.org/zap"
+
+	"github.com/zzet/gortex/internal/config"
+)
+
+// laneLimitFixture is a repository with contracts on branch main, whose index
+// a new base can copy, beside a branch feature that changes one file.
+type laneLimitFixture struct {
+	*contractJobFixture
+	git     func(...string) string
+	watcher *Watcher
+	refs    *GitWatcher
+	idx     *Indexer
+	builder *SparseGenerationBuilder
+	changed []string
+}
+
+func newLaneLimitFixture(t *testing.T) *laneLimitFixture {
+	t.Helper()
+	// Its accepted baseline leaves work for the whole repository, as in a
+	// daemon that nobody has asked about contracts yet.
+	job := newRouteConstantFixture(t)
+	job.mi.ResetBatch()
+	mw, err := NewMultiWatcher(job.mi, map[string]config.WatchConfig{"fixture": {Enabled: true, DebounceMs: 5}}, zap.NewNop())
+	require.NoError(t, err)
+	f := &laneLimitFixture{
+		contractJobFixture: job,
+		git:                gitInFixture(t, job.root),
+		watcher:            mw.watchers["fixture"],
+		idx:                job.mi.GetIndexer("fixture"),
+		builder:            &SparseGenerationBuilder{Store: job.store, Registry: job.mi.registry, Config: config.Default().Index, Logger: zap.NewNop()},
+		changed:            []string{filepath.Join(job.root, "consts.go")},
+	}
+	f.builder.SetContractCoreRuntime(ContractCoreRuntimeHooks{})
+	f.git("init", "-q", "-b", "main")
+	f.git("add", "-A")
+	f.git("-c", "commit.gpgsign=false", "commit", "-qm", "main")
+	f.git("checkout", "-q", "-b", "feature")
+	writeFile(t, f.changed[0], "package fixture\nconst RoutePath = \"/feature\"\n")
+	f.git("-c", "commit.gpgsign=false", "commit", "-qam", "feature")
+	f.git("checkout", "-q", "main")
+	f.refs, err = NewGitWatcher(job.root, f.idx, zap.NewNop())
+	require.NoError(t, err)
+	t.Cleanup(func() { _ = f.refs.Stop() })
+	require.NoError(t, f.refs.finalizeReconcile(t.Context(), f.git("rev-parse", "HEAD")))
+	copies, reason := f.copyPlan()
+	require.True(t, copies, "precondition, the index of main can be copied: %s", reason)
+	return f
+}
+
+// copyPlan is the choice a new base of the checked-out commit makes.
+func (f *laneLimitFixture) copyPlan() (bool, string) {
+	f.t.Helper()
+	empty, err := f.store.AtManagedGeneration(1)
+	require.NoError(f.t, err)
+	copies, _, reason := f.builder.claimedBaseCopyPlan(f.t.Context(), empty, f.root, "fixture",
+		f.git("rev-parse", "HEAD^{tree}"), f.builder.extractorVersionsFingerprint(), true, "")
+	return copies, reason
+}
+
+// switchBranch checks out feature and runs the watcher's batch for it, with
+// limit on its wait for the lane. atLastStep runs once, before the last step of
+// the batch, when its files are written.
+func (f *laneLimitFixture) switchBranch(limit time.Duration, atLastStep func(limitEnds time.Time)) error {
+	f.t.Helper()
+	var limitEnds time.Time
+	f.watcher.mutationLaneWaitFn = func() time.Duration {
+		limitEnds = time.Now().Add(limit)
+		return limit
+	}
+	var once sync.Once
+	f.idx.incrementalCatchupHook = func(kind string, _ []string) {
+		if kind == "derived" {
+			once.Do(func() { atLastStep(limitEnds) })
+		}
+	}
+	f.git("checkout", "-q", "feature")
+	_, err := f.watcher.reindexStormPaths(f.changed)
+	return err
+}
+
+func sleepPast(limitEnds time.Time) { time.Sleep(time.Until(limitEnds) + 50*time.Millisecond) }
+
+// A batch that waited long for a busy lane finishes its work after the limit
+// of that wait. Its contract inputs are accepted all the same, so the base of
+// the new branch copies the index instead of reading the repository again.
+func TestBranchSwitchCopiesTheIndexAfterALongWaitForTheLane(t *testing.T) {
+	f := newLaneLimitFixture(t)
+	first := f.switchBranch(2*time.Second, sleepPast)
+	// The watcher runs a batch that failed again, which finds nothing to
+	// write; then the move of HEAD is recorded.
+	_, err := f.watcher.reindexStormPaths(f.changed)
+	require.NoError(t, err)
+	f.refs.reconcile("test")
+	require.Equal(t, f.git("rev-parse", "HEAD"), f.refs.lastSHA)
+
+	copies, reason := f.copyPlan()
+	require.True(t, copies, "the new base reads the repository again: %s", reason)
+	require.NoError(t, first, "the batch finished its work")
+}
+
+// A stop of the watcher ends a batch that is at work, whether or not the limit
+// of its wait has passed: no further file is written, nothing is accepted.
+func TestStopEndsABatchAtWork(t *testing.T) {
+	for name, tc := range map[string]struct {
+		limit time.Duration
+		wait  func(time.Time)
+	}{
+		"within the limit of the wait": {limit: time.Hour, wait: func(time.Time) {}},
+		"past the limit of the wait":   {limit: 2 * time.Second, wait: sleepPast},
+	} {
+		t.Run(name, func(t *testing.T) {
+			f := newLaneLimitFixture(t)
+			err := f.switchBranch(tc.limit, func(limitEnds time.Time) {
+				tc.wait(limitEnds)
+				journal := f.idx.contractCoreInputs
+				require.NoError(t, journal.begin(nil), "the work outlives the limit of the wait")
+				close(f.watcher.done)
+				select {
+				case <-journal.ctx.Done():
+				case <-time.After(5 * time.Second):
+					t.Error("the stop did not reach the batch")
+				}
+				require.ErrorIs(t, journal.begin(nil), context.Canceled, "each file asks this before its first write")
+			})
+			require.ErrorIs(t, err, context.Canceled)
+			state, found, err := f.store.ContractInputStateContext(context.Background(), "fixture", "")
+			require.NoError(t, err)
+			require.True(t, found)
+			require.False(t, state.Accepted)
+		})
+	}
+}
+
+// The wait itself keeps its limit: a batch behind a lane that stays busy gives
+// up without having written anything.
+func TestABatchGivesUpItsWaitForABusyLane(t *testing.T) {
+	f := newLaneLimitFixture(t)
+	held, release, done := make(chan struct{}), make(chan struct{}), make(chan error, 1)
+	go func() {
+		done <- f.idx.coordinateRepositoryMutation(context.Background(), OutputEntryWatcherPatchGraph, func() error {
+			close(held)
+			<-release
+			return nil
+		})
+	}()
+	<-held
+	err := f.switchBranch(50*time.Millisecond, func(time.Time) { t.Error("the batch ran beside the lane's holder") })
+	close(release)
+	require.NoError(t, <-done)
+	require.ErrorIs(t, err, context.DeadlineExceeded)
+	f.git("checkout", "-q", "main")
+	copies, reason := f.copyPlan()
+	require.True(t, copies, "the index of main is untouched: %s", reason)
+}
diff --git a/internal/indexer/watcher_mutation_admission.go b/internal/indexer/watcher_mutation_admission.go
index 9cb6a7477..d34fcc05a 100644
--- a/internal/indexer/watcher_mutation_admission.go
+++ b/internal/indexer/watcher_mutation_admission.go
@@ -139,6 +139,8 @@ type watcherMutationAdmission struct {
 	mutationSlotsOnce       sync.Once
 	mutationSlotsCh         chan struct{}
 	mutationAdmissionWaitFn func() time.Duration
+	// mutationLaneWaitFn replaces mutationLaneTimeout in tests.
+	mutationLaneWaitFn func() time.Duration
 
 	// shed* throttle the admission-timeout warning. Guarded by shedMu
 	// because every debounce callback that gives up races here.
@@ -148,19 +150,43 @@ type watcherMutationAdmission struct {
 	shedSample      string
 }
 
+// watcherStopKey carries the watcher's stop channel in a lane context, so the
+// work behind the lane can outlive the wait's limit but not the watcher.
+type watcherStopKey struct{}
+
 // mutationLaneContext returns the context a watcher-driven patch uses to
 // wait for the repository mutation lane. It carries a deadline so a stuck
 // lane sheds work rather than accumulating blocked goroutines, and it is
 // cancelled when the watcher stops.
 func (w *Watcher) mutationLaneContext() (context.Context, context.CancelFunc) {
+	limit := mutationLaneTimeout
+	if w != nil && w.mutationLaneWaitFn != nil {
+		limit = w.mutationLaneWaitFn()
+	}
 	base := context.Background()
 	if w != nil && w.done != nil {
 		var stop context.CancelFunc
 		base, stop = contextWithDoneChannel(base, w.done)
-		ctx, cancel := context.WithTimeout(base, mutationLaneTimeout)
+		base = context.WithValue(base, watcherStopKey{}, (<-chan struct{})(w.done))
+		ctx, cancel := context.WithTimeout(base, limit)
 		return ctx, func() { cancel(); stop() }
 	}
-	return context.WithTimeout(base, mutationLaneTimeout)
+	return context.WithTimeout(base, limit)
+}
+
+// laneWorkContext is the context of the work behind a lane that ctx waited
+// for: ctx without the limit of the wait. A batch that waited for most of that
+// limit still finishes. Were it cut off, its files would be written and their
+// contract inputs left pending, and until a repair accepts those, a new base
+// cannot copy this index and reads the whole repository again. A stop of the
+// watcher cancels the work, before the limit and after it. Any other context
+// is returned as it is. The caller must call the returned function.
+func laneWorkContext(ctx context.Context) (context.Context, context.CancelFunc) {
+	stopped, ok := ctx.Value(watcherStopKey{}).(<-chan struct{})
+	if !ok {
+		return ctx, func() {}
+	}
+	return contextWithDoneChannel(context.WithoutCancel(ctx), stopped)
 }
 
 // contextWithDoneChannel bridges a plain done channel into a context so a
diff --git a/internal/mcp/scopes_test.go b/internal/mcp/scopes_test.go
index 342a8654b..9af319d2e 100644
--- a/internal/mcp/scopes_test.go
+++ b/internal/mcp/scopes_test.go
@@ -76,3 +76,26 @@ func scopedSearch(t *testing.T, srv *Server, ctx context.Context, query, scope s
 	require.NoError(t, json.Unmarshal([]byte(res.Content[0].(mcplib.TextContent).Text), &resp))
 	return resp
 }
+
+func TestSavedScope_RefusesReservedGitDiffNames(t *testing.T) {
+	t.Setenv("GORTEX_SCOPES_PATH", filepath.Join(tempSidecarDir(t), "scopes.json"))
+	srv, _, _ := newIsolationServer(t)
+	ctx := context.Background()
+
+	for _, reserved := range []string{"unstaged", "staged", "all", "compare"} {
+		t.Run(reserved, func(t *testing.T) {
+			req := mcplib.CallToolRequest{}
+			req.Params.Name = "save_scope"
+			req.Params.Arguments = map[string]any{"name": reserved, "repos": "repo-a"}
+			res, err := srv.handleSaveScope(ctx, req)
+			require.NoError(t, err)
+			require.True(t, res.IsError, "save_scope must refuse reserved name %q", reserved)
+			msg := res.Content[0].(mcplib.TextContent).Text
+			for _, name := range []string{"unstaged", "staged", "all", "compare"} {
+				require.Contains(t, msg, name)
+			}
+			_, persisted := srv.scopeStoreOrInit().get(reserved)
+			require.False(t, persisted, "reserved name %q must not be persisted", reserved)
+		})
+	}
+}
diff --git a/internal/mcp/tools_scopes.go b/internal/mcp/tools_scopes.go
index a4b14e024..71d9dcfd0 100644
--- a/internal/mcp/tools_scopes.go
+++ b/internal/mcp/tools_scopes.go
@@ -37,6 +37,17 @@ func (s *Server) handleSaveScope(ctx context.Context, req mcp.CallToolRequest) (
 	if name == "" {
 		return mcp.NewToolResultError("name is required"), nil
 	}
+	if gitDiffScopes[name] {
+		reserved := make([]string, 0, len(gitDiffScopes))
+		for k := range gitDiffScopes {
+			reserved = append(reserved, k)
+		}
+		sort.Strings(reserved)
+		return mcp.NewToolResultError(fmt.Sprintf(
+			"scope name %q is reserved for git diff scopes (%s); choose a different name",
+			name, strings.Join(reserved, ", "),
+		)), nil
+	}
 	reposArg, err := req.RequireString("repos")
 	if err != nil {
 		return mcp.NewToolResultError("repos is required (comma-separated repository prefixes)"), nil
PATCH_END
cat > "$work/outside-a.patch" <<'PATCH_END'
diff --git a/internal/indexer/outside_symbols_test.go b/internal/indexer/outside_symbols_test.go
new file mode 100644
index 000000000..0d7ac67b9
--- /dev/null
+++ b/internal/indexer/outside_symbols_test.go
@@ -0,0 +1,75 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard1
+
+package indexer
+
+import (
+	"maps"
+	"path/filepath"
+	"slices"
+	"strings"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+
+	"github.com/zzet/gortex/internal/graph"
+)
+
+// The Go type check adds the functions of other modules and of the standard
+// library to the graph once an index has linked all names. A later save or start
+// finds them there. It must link as the index did: the argument of the
+// repository's own method to that method, and the argument of an outside one to
+// nothing yet, not to another function of its name.
+func TestOutsideFunctionsTakeNoLinksByName(t *testing.T) {
+	const use = "package app\n\nimport \"example.org/log\"\n\nfunc Use(c *Client, l *log.Logger, key string) {\n\tc.Control(Kind)\n\tl.Warn(log.Text(Kind))\n\tl.Errorf(Kind)\n\tl.Warn(key)\n\tl.Prefix = Kind\n}\n"
+	files := map[string]string{
+		"app/go.mod":    "module example.org/app\n\ngo 1.24\n",
+		"app/client.go": "package app\n\ntype Client struct{}\n\nfunc (c *Client) Control(kind string) {}\n",
+		"app/kind.go":   "package app\n\nconst Kind = \"kind\"\n",
+		"app/use.go":    use,
+	}
+	var outside []*graph.Node
+	for _, symbol := range []struct {
+		path, name string
+		kind       graph.NodeKind
+	}{
+		{"syscall", "RawConn.Control", graph.KindMethod},
+		{"example.org/log", "Logger.Warn", graph.KindMethod},
+		{"fmt", "Errorf", graph.KindFunction},
+		{"reflect", "Value.Prefix", graph.KindMethod},
+	} {
+		receiver, name, method := strings.Cut(symbol.name, ".")
+		meta := map[string]any{"external": true, "import_path": symbol.path}
+		if method {
+			meta["receiver"] = receiver
+		} else {
+			name = receiver
+		}
+		outside = append(outside, &graph.Node{
+			ID: "ext::go:" + symbol.path + "::" + symbol.name, Kind: symbol.kind, Name: name,
+			QualName: symbol.path + "." + symbol.name, FilePath: "external::go:" + symbol.path, Language: "go", Meta: meta,
+		})
+	}
+	const edited = use + "\nfunc Edited() {}\n"
+	changed := maps.Clone(files)
+	changed["app/use.go"] = edited
+	fresh := newStartWorkspace(t, changed).links()
+	for _, want := range []string{" -arg_of-> app/client.go::Client.Control#param:kind @", " -arg_of-> unresolved::*.Warn @", " -arg_of-> unresolved::*.Errorf @", "app/use.go::Use#param:key -arg_of-> unresolved::*.Warn @", " -value_flow-> unresolved::*.Prefix @"} {
+		require.True(t, slices.ContainsFunc(fresh, func(link string) bool { return strings.Contains(link, want) }), "a new index has no%s:\n%s", want, strings.Join(fresh, "\n"))
+	}
+	for way, again := range map[string]func(w *startWorkspace){
+		"save": func(w *startWorkspace) {
+			path := filepath.Join(w.repos[0].Path, "use.go")
+			bumpMtime(t, path, edited)
+			_, err := w.mi.IncrementalReindexRepo("app", []string{path})
+			require.NoError(t, err)
+		},
+		"start": func(w *startWorkspace) { w.restart("app/use.go", edited, nil) },
+	} {
+		t.Run(way, func(t *testing.T) {
+			w := newStartWorkspace(t, files)
+			w.store.AddBatch(outside, nil)
+			again(w)
+			require.Equal(t, fresh, w.links())
+		})
+	}
+}
diff --git a/internal/resolver/cross_repo.go b/internal/resolver/cross_repo.go
index ece3578a0..c6f497bc4 100644
--- a/internal/resolver/cross_repo.go
+++ b/internal/resolver/cross_repo.go
@@ -1947,7 +1947,7 @@ func (cr *CrossRepoResolver) clearLookupCache() {
 func (cr *CrossRepoResolver) scopedCandidates(e *graph.Edge, name string) []*graph.Node {
 	byRepo, ok := cr.nodesByNameRepo[name]
 	if !ok {
-		return cr.cachedFindNodesByName(name)
+		return withoutOutsideSymbols(e, cr.cachedFindNodesByName(name))
 	}
 	if len(byRepo) == 0 {
 		return nil // pre-warmed, no node (authoritative negative)
@@ -1981,7 +1981,7 @@ func (cr *CrossRepoResolver) scopedCandidates(e *graph.Edge, name string) []*gra
 			keep(r)
 		}
 	}
-	return out
+	return withoutOutsideSymbols(e, out)
 }
 
 // cachedGetNode consults the per-pass id cache first, falling through to
diff --git a/internal/resolver/repo_language_lookup.go b/internal/resolver/repo_language_lookup.go
index 3f19c2c91..47add9ff5 100644
--- a/internal/resolver/repo_language_lookup.go
+++ b/internal/resolver/repo_language_lookup.go
@@ -455,11 +455,17 @@ func (r *Resolver) cachedFindNodesByNameInRepoForEdge(name, repo string, edge *g
 	if r.nodesByRepoLanguageName != nil {
 		if byName, ok := r.nodesByRepoLanguageName[scope]; ok {
 			if hits, warmed := byName[name]; warmed {
-				return genericInstantiationOnly(edge, withoutAttributedTerminals(hits))
+				return candidatesOfEdge(edge, hits)
 			}
 		}
 	}
-	return genericInstantiationOnly(edge, withoutAttributedTerminals(r.namesInScopeMiss(scope, languages, name)))
+	return candidatesOfEdge(edge, r.namesInScopeMiss(scope, languages, name))
+}
+
+// candidatesOfEdge drops the nodes that edge cannot mean from those that a
+// lookup by name found for it.
+func candidatesOfEdge(edge *graph.Edge, hits []*graph.Node) []*graph.Node {
+	return genericInstantiationOnly(edge, withoutOutsideSymbols(edge, withoutAttributedTerminals(hits)))
 }
 
 // namesInScopeMiss answers a name the warm-up did not read, through the
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index 239c5b925..6ff4846c8 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -8495,6 +8495,21 @@ func withoutAttributedTerminals(nodes []*graph.Node) []*graph.Node {
 	return nodes
 }
 
+// withoutOutsideSymbols drops, from the candidates of an argument or a value, the
+// nodes that the Go type check adds for symbols of other modules and the standard
+// library (`ext::go:syscall::RawConn.Control`). They belong to no repository, so
+// every lookup reaches them, and an argument has nothing that tells which of them
+// was called: the one of c.Control(kind) went to that method instead of the
+// repository's own. A whole index links by name before the check adds them, and
+// there such an argument follows its call.
+func withoutOutsideSymbols(e *graph.Edge, nodes []*graph.Node) []*graph.Node {
+	outside := func(n *graph.Node) bool { return n != nil && strings.HasPrefix(n.ID, "ext::") }
+	if e == nil || (e.Kind != graph.EdgeArgOf && e.Kind != graph.EdgeValueFlow) || !slices.ContainsFunc(nodes, outside) {
+		return nodes
+	}
+	return slices.DeleteFunc(slices.Clone(nodes), outside)
+}
+
 // withoutSynthesizedExternalCalls drops the external-call bookkeeping nodes
 // (`external-call::<ecosystem>:<import path>`, QualName = the import path) from
 // an import's qualified-name candidates. The external-call pass mints them
diff --git a/internal/resolver/version.go b/internal/resolver/version.go
index 4869fd55c..3275dd319 100644
--- a/internal/resolver/version.go
+++ b/internal/resolver/version.go
@@ -92,6 +92,9 @@ import (
 // A bare name in a Go file no longer binds to a method: `append(ids, id)` is
 // the builtin, and a variable passed by name is the variable. Nor does it bind
 // to a function of another package but through a dot import.
+// An argument or a value no longer goes to a function of another module or the
+// standard library that the Go type check added, only because it has the name of
+// the called one.
 const ResolutionSemanticsVersion = 27
 
 // resolverVersionDomain versions the ENCODING below, not the contract. Two
PATCH_END
cat > "$work/outside-b.patch" <<'PATCH_END'
diff --git a/internal/indexer/outside_symbols_test.go b/internal/indexer/outside_symbols_test.go
index 0d7ac67b9..f438b1c42 100644
--- a/internal/indexer/outside_symbols_test.go
+++ b/internal/indexer/outside_symbols_test.go
@@ -17,10 +17,10 @@ import (
 // The Go type check adds the functions of other modules and of the standard
 // library to the graph once an index has linked all names. A later save or start
 // finds them there. It must link as the index did: the argument of the
-// repository's own method to that method, and the argument of an outside one to
-// nothing yet, not to another function of its name.
+// repository's own method to that method, the argument of an outside one to
+// nothing yet, and a call of path.Dir to that function, not to others of the name.
 func TestOutsideFunctionsTakeNoLinksByName(t *testing.T) {
-	const use = "package app\n\nimport \"example.org/log\"\n\nfunc Use(c *Client, l *log.Logger, key string) {\n\tc.Control(Kind)\n\tl.Warn(log.Text(Kind))\n\tl.Errorf(Kind)\n\tl.Warn(key)\n\tl.Prefix = Kind\n}\n"
+	const use = "package app\n\nimport (\n\t\"path\"\n\n\t\"example.org/log\"\n)\n\nfunc Use(c *Client, l *log.Logger, key string) {\n\tc.Control(Kind)\n\tl.Warn(log.Text(Kind))\n\tl.Errorf(Kind)\n\tl.Warn(key)\n\tl.Prefix = Kind\n\tpath.Dir(Kind)\n}\n"
 	files := map[string]string{
 		"app/go.mod":    "module example.org/app\n\ngo 1.24\n",
 		"app/client.go": "package app\n\ntype Client struct{}\n\nfunc (c *Client) Control(kind string) {}\n",
@@ -36,6 +36,7 @@ func TestOutsideFunctionsTakeNoLinksByName(t *testing.T) {
 		{"example.org/log", "Logger.Warn", graph.KindMethod},
 		{"fmt", "Errorf", graph.KindFunction},
 		{"reflect", "Value.Prefix", graph.KindMethod},
+		{"path/filepath", "Dir", graph.KindFunction},
 	} {
 		receiver, name, method := strings.Cut(symbol.name, ".")
 		meta := map[string]any{"external": true, "import_path": symbol.path}
@@ -53,7 +54,7 @@ func TestOutsideFunctionsTakeNoLinksByName(t *testing.T) {
 	changed := maps.Clone(files)
 	changed["app/use.go"] = edited
 	fresh := newStartWorkspace(t, changed).links()
-	for _, want := range []string{" -arg_of-> app/client.go::Client.Control#param:kind @", " -arg_of-> unresolved::*.Warn @", " -arg_of-> unresolved::*.Errorf @", "app/use.go::Use#param:key -arg_of-> unresolved::*.Warn @", " -value_flow-> unresolved::*.Prefix @"} {
+	for _, want := range []string{" -arg_of-> app/client.go::Client.Control#param:kind @", " -arg_of-> unresolved::*.Warn @", " -arg_of-> unresolved::*.Errorf @", "app/use.go::Use#param:key -arg_of-> unresolved::*.Warn @", " -value_flow-> unresolved::*.Prefix @", " -calls-> app::stdlib::path::Dir @", " -arg_of-> app::stdlib::path::Dir @"} {
 		require.True(t, slices.ContainsFunc(fresh, func(link string) bool { return strings.Contains(link, want) }), "a new index has no%s:\n%s", want, strings.Join(fresh, "\n"))
 	}
 	for way, again := range map[string]func(w *startWorkspace){
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index 6ff4846c8..8fd20c846 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -5885,6 +5885,11 @@ func (r *Resolver) resolveExtern(e *graph.Edge, spec string, stats *ResolveStats
 		if !goOwnership.retainNode(c) {
 			continue
 		}
+		// The path of an outside symbol is its package, so what the test below
+		// takes for its directory is the package above: path for path/filepath.
+		if strings.HasPrefix(c.ID, "ext::") {
+			continue
+		}
 		dir := r.dirFor(c.FilePath)
 		var matches bool
 		if crossRepo {
diff --git a/internal/resolver/version.go b/internal/resolver/version.go
index 3275dd319..9294756d4 100644
--- a/internal/resolver/version.go
+++ b/internal/resolver/version.go
@@ -94,7 +94,7 @@ import (
 // to a function of another package but through a dot import.
 // An argument or a value no longer goes to a function of another module or the
 // standard library that the Go type check added, only because it has the name of
-// the called one.
+// the called one. Nor does a call of path.Dir go to filepath.Dir.
 const ResolutionSemanticsVersion = 27
 
 // resolverVersionDomain versions the ENCODING below, not the contract. Two
PATCH_END
cat > "$work/links.py" <<'PY'
"""Compares the links in a store after several changed files with a new index of the same files.

links.py prepare <folder>                         extracts the files of both commits of each pair
links.py run <folder> <name> <binary> <port>      indexes them and changes them in three ways, keeps all links
links.py report <folder> <name> <name>            compares two versions, each with its own new index

The three ways: "checkout" switches the branch with git, "first" writes the named files alone and then
switches, "single" writes one file at a time in a fixed order. Each goes to the second commit and back.
"""
import base64, collections, gzip, io, json, os, pathlib, pickle, re, shutil, signal, sqlite3, subprocess, sys, tarfile, time, urllib.request

P = pathlib.Path
C = collections.Counter
PATHS = ['internal/resolver', 'internal/reach', 'go.mod', 'go.sum']
LARGE = ('10f4c8f4f64fcdf6b72290d8281cb5a351c772de', 'a702d005ba99a51fcf404e3f1d6393925a0f2b5c', [])  # with internal/indexer, about 160 Go files
PAIRS = {
    'six': ('d1f3b6675702248d8fb77a1659fbd429d31a76fb', '6a9e2e8b3cb7dba5cad8921f3b7c0e46ae6aec41', ['internal/resolver/resolver.go']),
    'many': ('10f4c8f4f64fcdf6b72290d8281cb5a351c772de', 'fd0c86c4efa294eba85dc69a34d0266152eb02c7', ['internal/reach/topology_repo_test.go', 'internal/resolver/version.go']),
}
WAYS = ['checkout', 'first', 'single']
if os.environ.get('PAIR') == 'large':
    PAIRS, PATHS = {'large': LARGE}, PATHS + ['internal/indexer']
PAIRS = {k: v for k, v in PAIRS.items() if k in os.environ.get('PAIR', k).split(',')}
WAYS = [w for w in WAYS if w in os.environ.get('WAY', w).split(',')]
say = lambda *a: print(*a, flush=True)


def prepare(folder):
    for pair, (one, two, _) in PAIRS.items():
        for name, rev in (('one', one), ('two', two)):
            data = subprocess.run(['git', 'archive', rev, *PATHS], capture_output=True, check=True).stdout
            tarfile.open(fileobj=io.BytesIO(data)).extractall(folder / pair / name, filter='data')


def changed(folder, pair):
    """Changed files in a fixed order: the named ones, then by name, go.mod and go.sum last."""
    one, two, first = folder / pair / 'one', folder / pair / 'two', PAIRS[pair][2]
    files = {str(p.relative_to(t)) for t in (one, two) for p in t.rglob('*') if p.is_file()}
    read = lambda p: p.read_bytes() if p.exists() else None
    diff = {f for f in files if read(one / f) != read(two / f)}
    return first + sorted(f for f in diff if f not in first and not f.startswith('go.')) + sorted(f for f in diff if f.startswith('go.'))


def cpu(pid):
    """CPU seconds of a process and whether it has running children."""
    if os.path.isdir('/proc/self'):
        ticks, kids = 0, False
        for d in os.listdir('/proc'):
            if d.isdigit():
                try:
                    s = open(f'/proc/{d}/stat').read().rsplit(')', 1)[1].split()
                except OSError:
                    continue
                if int(d) == pid:
                    ticks = int(s[11]) + int(s[12])
                elif int(s[1]) == pid and s[0] != 'Z':
                    kids = True
        return ticks / os.sysconf('SC_CLK_TCK'), kids
    t = subprocess.run(['ps', '-o', 'time=', '-p', str(pid)], capture_output=True, text=True).stdout.strip().split(':')
    kids = subprocess.run(['pgrep', '-P', str(pid)], capture_output=True).returncode == 0
    return (sum(float(x) * 60 ** n for n, x in enumerate(reversed(t))) if t != [''] else 0), kids


class Daemon:
    def __init__(self, root, binary, port, trees):
        self.root, self.binary, self.port, self.store, self.repo = root, binary, port, root / 'store.sqlite', root / 'repo'
        for d in ('home', 'tmp', 'repo'):
            (root / d).mkdir(parents=True)
        home, drop = str(root / 'home'), ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for name in ('GOCACHE', 'GOMODCACHE', 'GOPATH'):
            self.env[name] = subprocess.run(['go', 'env', name], capture_output=True, text=True, check=True).stdout.strip()
        self.env.update({k: home for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'),
                        GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'), GORTEX_POTION_DOWNLOAD='0')
        self.git('init', '-q', '-b', 'start', '.')
        for branch, tree in reversed(trees):  # the first one stays checked out
            for x in self.repo.iterdir():
                if x.name != '.git':
                    shutil.rmtree(x) if x.is_dir() else x.unlink()
            shutil.copytree(tree, self.repo, dirs_exist_ok=True)
            self.git('checkout', '-q', '-B', branch)
            self.git('add', '-A', '-f', '.')
            self.git('commit', '-qm', branch)
        self.log = open(root / 'stdout.txt', 'w')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{port}'],
                                  cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: urllib.request.urlopen(f'http://127.0.0.1:{port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.wait(lambda: subprocess.run([binary, 'track', '--loading-wait', '30m', str(self.repo)], cwd=self.repo, env=self.env,
                                         stdout=subprocess.DEVNULL, stderr=self.log).returncode == 0, 'the repository could not be tracked')
        self.settle(15)

    def fail(self, why):
        self.log.flush()
        say(why, '\n'.join((self.root / 'stdout.txt').read_text(errors='replace').split('\n')[-25:]))
        self.p.poll() is None and self.p.kill()
        sys.exit(1)

    def wait(self, ready, failed, limit=600):
        start = time.time()
        while time.time() - start < limit and self.p.poll() is None:
            try:
                if ready():
                    return
            except OSError:
                pass
            time.sleep(1)
        self.fail(failed)

    def git(self, *a):
        own = ['-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'core.autocrlf=false', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false']
        subprocess.run(['git', *own, *a], cwd=self.repo, env=self.env, check=True, stdout=subprocess.DEVNULL)

    def settle(self, seconds, limit=1800):
        """Waits until the daemon has no child process and uses less than a fifth of one CPU for that long."""
        time.sleep(4)
        start = began = time.time()
        used, _ = cpu(self.p.pid)
        while time.time() - began < seconds:
            time.sleep(1)
            now, kids = cpu(self.p.pid)
            if now - used > .2 or kids:
                began = time.time()
            used = now
            if self.p.poll() is not None or time.time() - start > limit:
                self.fail('the daemon stopped or never went idle')

    def put(self, tree, name):
        """Writes one file of a tree in one step, or removes it."""
        source, target = tree / name, self.repo / name
        if source.exists():
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, self.root / 'tmp' / 'next')
            os.replace(self.root / 'tmp' / 'next', target)
        elif target.exists():
            target.unlink()

    def links(self):
        """{(source, target, kind, file, line): the step that made it}"""
        d = sqlite3.connect(f'{self.store.resolve().as_uri()}?mode=ro', uri=True)
        pool = {}
        one = lambda x: pool.setdefault(x, x)
        rows = d.execute("SELECT from_id, to_id, kind, file_path, line, coalesce(nullif(semantic_source, ''), nullif(origin, ''), '') FROM edges WHERE view_gen = 0")
        found = {(one(a), one(b), one(k), one(f), l): one(m) for a, b, k, f, l, m in rows}
        d.close()
        return found

    def stop(self):
        if self.p.poll() is None:
            subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.repo, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.p.wait(300)
            except subprocess.TimeoutExpired:
                self.p.kill()
        self.log.close()

    def steps(self, since):
        out = []
        for line in open(self.root / 'stdout.txt', errors='replace'):
            if '"dataflow: params materialized"' in line:
                j = json.loads(line)
                if j.get('ts', 0) >= since:
                    out.append(j)
        return out

    def taken(self, since):
        """The files the daemon took one by one, and the groups it took together, in this order."""
        out = []
        for line in open(self.root / 'stdout.txt', errors='replace'):
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if j.get('ts', 0) < since:
                continue
            if j.get('msg') == 'graph patch complete':
                out.append(str(j.get('file', '')).split('/repo/')[-1].rsplit('/', 1)[-1])
            elif j.get('msg') == 'git-watcher: reconciled ref change':
                out.append(f"[branch switch, {j.get('paths')} files]")
        return out


def run(folder, name, binary, port):
    out = folder / 'links' / name
    out.mkdir(parents=True)

    def keep(label, d, since=None):
        with open(out / f'{label}.pickle', 'wb') as f:
            pickle.dump((d.links(), d.taken(since) if since else []), f, protocol=4)
        say(time.strftime('%H:%M:%S'), name, label)

    for pair in PAIRS:
        tree = {n: folder / pair / n for n in ('one', 'two')}
        files, first = changed(folder, pair), PAIRS[pair][2]
        for n, other in (('one', 'two'), ('two', 'one')) if os.environ.get('NEW') != '0' else ():
            d = Daemon(folder / name / f'{pair}-new-{n}', binary, port, [(n, tree[n]), (other, tree[other])])
            keep(f'{pair}-new-{n}', d)
            d.stop()
            shutil.rmtree(d.root)
        for way in WAYS:
            d = Daemon(folder / name / f'{pair}-{way}', binary, port, [('one', tree['one']), ('two', tree['two'])])
            keep(f'{pair}-{way}-before', d)
            for n in ('two', 'one'):
                since = time.time()
                for f in first if way == 'first' else files if way == 'single' else []:
                    d.put(tree[n], f)
                    d.settle(6)
                if way != 'single':
                    d.git('checkout', '-q', '-f', n)
                d.settle(15)
                keep(f'{pair}-{way}-{n}', d, since)
                steps = d.steps(since)
                say(name, pair, way, 'to', n, 'argument steps:', len(steps), 'files each, most first:', sorted((s['files'] for s in steps), reverse=True)[:12])
                for s in sorted(steps, key=lambda s: -s['files'])[:2]:
                    say('     ', json.dumps({k: v for k, v in s.items() if v and k not in ('level', 'msg', 'caller', 'logger')})[:900])
                d.log.flush()
                for line in open(d.root / 'stdout.txt', errors='replace'):
                    if line.startswith('TRACE ') and float(line.split(' ', 2)[1]) >= since:
                        say(name, pair, way, 'to', n, '|', line.rstrip()[:3000])
            d.stop()
            shutil.rmtree(d.root)


open_name = lambda x: 'unresolved::' in x
own = lambda x: x.startswith('repo/') and '::' in x and not open_name(x)
plain = lambda x: x[6:] if x.startswith('repo::') else x
short = lambda x: x.split('::', 1)[-1] if x.startswith('repo/') else x


def arguments(links, new, files):
    """Argument links whose argument is declared in another file: how many are as in the new index."""
    t, x = C(), C()
    now, then = collections.defaultdict(set), collections.defaultdict(set)
    for into, rows in ((now, links), (then, new)):
        for a, b, k, f, l in rows:
            if k == 'arg_of' and f in files and own(a) and a.split('::', 1)[0] != f:
                into[a, f, l].add(b)
    for key, wanted in then.items():
        for b in wanted:
            if open_name(b) or 'builtin::' in b or 'stdlib::' in b:
                continue
            h = now.get(key, set())
            t['right' if b in h else 'function instead of its parameter' if b.split('#param:')[0] in h else 'unresolved' if any(map(open_name, h - wanted)) else 'missing'] += 1
            if b in h and any(map(open_name, h - wanted)):
                x['right, with an unresolved copy next to it'] += 1
    x['extra'] = sum(len(h - then.get(key, set())) for key, h in now.items())
    return t, x


def report(folder, a, b):
    load = lambda name, label: pickle.load(open(folder / 'links' / name / f'{label}.pickle', 'rb'))
    compiler = lambda rows, by: sum(by[r].startswith('go-types') for r in rows)
    dump = {}
    for pair in PAIRS:
        files = {'repo/' + f for f in changed(folder, pair)}
        new = {(v, n): load(v, f'{pair}-new-{n}')[0] for v in (a, b) for n in ('one', 'two')}
        for v in (a, b):
            for n in ('one', 'two'):
                say(f'{pair}: new index of {n} with {v}: {len(new[v, n])} links')
        for way in WAYS:
            for v in (a, b):
                before = load(v, f'{pair}-{way}-before')[0]
                say(f'{pair} {way} {v} before the change: {len(new[v, "one"].keys() - before.keys())} missing, {len(before.keys() - new[v, "one"].keys())} extra')
            for n in ('two', 'one'):
                say(f'\n===== {pair}, {way}, to {n}')
                now = {}
                for v in (a, b):
                    now[v], taken = load(v, f'{pair}-{way}-{n}')
                    fresh = new[v, n]
                    miss, extra = fresh.keys() - now[v].keys(), now[v].keys() - fresh.keys()
                    t, x = arguments(now[v], fresh, files)
                    say(f'{v}: files taken: {taken}')
                    say(f'{v}: argument links from other files: {t["right"]} of {sum(t.values())} right; {dict(sorted(t.items()))}; {dict(sorted(x.items()))}')
                    say(f'{v}: all links: {len(miss)} missing ({compiler(miss, fresh)} made by the Go type check), {len(extra)} extra; in the changed files {sum(r[3] in files for r in miss)} and {sum(r[3] in files for r in extra)}')
                    fields = sorted(r for r in miss if r[2] == 'accesses_field')
                    say(f'{v}: missing accesses_field links: {len(fields)}', *[f'\n      {r[3].rsplit("/", 1)[-1]}:{r[4]} {short(r[0])} -> {short(r[1])}' for r in fields[:25]])
                    at = collections.defaultdict(set)
                    for r in fresh:
                        if r[2] in ('calls', 'arg_of', 'returns_to'):
                            at[r[0], r[2], r[3], r[4]].add(r[1])
                    guess = [r for r in extra if own(r[1]) and any(map(open_name, at.get((r[0], r[2], r[3], r[4]), ())))]
                    say(f'{v}: links to an own symbol where a new index leaves the name open: {dict(C(r[2] for r in guess))}')
                for v, w in ((a, b), (b, a)):
                    lost = [r for r in now[v].keys() & new[v, n].keys() & new[w, n].keys() if r not in now[w]]
                    dump[f'{pair} {way} {n} right with {v}, not with {w}'] = kept = []
                    at, line = collections.defaultdict(list), collections.defaultdict(list)
                    for r in now[w].keys() - new[w, n].keys():
                        at[r[0], r[2], r[3], r[4]].append(r[1])
                        line[r[2], r[3], r[4], r[1]].append(r[0])
                    kinds, shown = C(), []
                    places = {(r[3], r[4]) for r in lost}
                    near = collections.defaultdict(list)
                    for r in now[w]:
                        if (r[3], r[4]) in places:
                            near[r[3], r[4]].append(r[:3])
                    for r in sorted(lost, key=lambda r: (r[3] not in files, r[2], r[3], r[4])):
                        there = at.get((r[0], r[2], r[3], r[4]), [])
                        others = line.get((r[2], r[3], r[4], r[1]), [])
                        kept.append([*r, new[v, n][r], now[v][r], there[:3], others[:3], [x for x in near[r[3], r[4]] if x[2] == r[2] or {x[2], r[2]} == {'reads', 'references'}][:20]])
                        what = ('same target, other id' if any(plain(x) == plain(r[1]) for x in there) else 'external target instead' if any(x.startswith(('ext::', 'stdlib::', 'dep::', 'builtin::', 'repo::')) for x in there)
                                else 'own symbol instead' if any(map(own, there)) else 'left open instead' if there else 'other source' if others else 'missing')
                        kinds['changed files' if r[3] in files else 'other files', r[2], what] += 1
                        shown.append(f'      {what}: {r[2]} {r[3].rsplit("/", 1)[-1]}:{r[4]} {short(r[0])} -> {short(r[1])}' + (f' | now {short((there or others)[0])}' if there or others else ''))
                    say(f'right with {v}, not with {w}: {len(lost)}', *[f'\n   {c} {k}' for k, c in kinds.most_common()])
                    if v == a:
                        say('\n'.join(x for x in shown if 'same target' not in x and 'external target' not in x)[:9000])
    say('\n===== rows, for a closer look (base64 of gzip of JSON)')
    data = base64.b64encode(gzip.compress(json.dumps(dump, separators=(',', ':')).encode(), 9)).decode()
    for i in range(0, len(data), 3000):
        say('ROWS ' + data[i:i + 3000])


if __name__ == '__main__':
    folder = P(sys.argv[2]).resolve()
    if sys.argv[1] == 'prepare':
        prepare(folder)
    elif sys.argv[1] == 'run':
        run(folder, sys.argv[3], str(P(sys.argv[4]).resolve()), int(sys.argv[5]))
    else:
        report(folder, sys.argv[3], sys.argv[4])
PY
cat > "$work/upgrade_daemon.py" <<'PY'
import json, pathlib, subprocess, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import links
say = links.say
NOTED = ('exceed the exact-pass bound', 'warmup delta frontier', 'warmup phase done', 'enrichment complete', 'whole-graph pass complete', 'enrichment starting', 'marker current',
         'enrichment failed', 'go-types: package load starting', 'compiler state released', 'skipping unloadable', 'refused a write', 'arguments linked')


class Daemon(links.Daemon):
    def again(self, binary):
        self.stop()
        self.binary, since = binary, time.time()
        self.log = open(self.root / 'stdout.txt', 'a')
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store), '--http-addr', f'127.0.0.1:{self.port}'],
                                  cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT)
        self.wait(lambda: links.urllib.request.urlopen(f'http://127.0.0.1:{self.port}/v1/health', timeout=5).status == 200, 'the daemon did not answer')
        self.settle(25)
        self.notes(since)

    def notes(self, since):
        self.log.flush()
        for line in open(self.root / 'stdout.txt', errors='replace'):
            try:
                j = json.loads(line)
            except ValueError:
                continue
            text = j.get('msg', '')
            if j.get('ts', 0) >= since and any(x in text for x in NOTED):
                say('     ', round(j['ts'] - since, 1), 's', text, {k: v for k, v in j.items() if k in ('files', 'elapsed', 'exact', 'phase', 'edges', 'provider', 'error', 'reason')})
PY
cat > "$work/lookup.py" <<'PY'
"""Links to functions outside a repository, found by name only: before and after a change of that lookup.

lookup.py <files> <folder> <older binary> <binary before> <binary after> <port> <examples per group> [<file to save>...]

1. A new index with both versions: all links must be the same.
2. The older version indexes, each version starts with that store and reads every file again. All kinds against the new
   index, then every argument that such a start puts at an outside function, judged by the call at its line, which the
   compiler has checked. Examples drawn by a fixed seed, with their source text.
3. With files to save: the links of each file after a save, and after a change while the daemon is stopped, against the
   new index, and the times of both.
"""
import collections, json, pathlib, random, re, shutil, statistics, sys, time
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import links, upgrade_daemon
say, C = links.say, links.C
files, folder = (links.P(x).resolve() for x in sys.argv[1:3])
older, versions, port, shown, saved = sys.argv[3], {'before': sys.argv[4], 'after': sys.argv[5]}, int(sys.argv[6]), int(sys.argv[7]), sys.argv[8:]
folder.mkdir(parents=True)
last = lambda x: re.split(r'::|\.', x.split('#')[0])[-1]
outside = lambda x: x.startswith('ext::')
is_open = lambda x: 'unresolved::' in x
plain = lambda x: re.sub(r'^(repo::)?(ext::go:|stdlib::|dep::)', '', x.split('#param:')[0])  # one name for the three ways to write an outside function
of = lambda rows, k: {x for x in rows if x[2] == k}
text = {}


def lines(name):
    if name not in text:
        text[name] = (files / name.removeprefix('repo/')).read_text(errors='replace').split('\n')
    return text[name]


def close(d):
    d.stop()
    shutil.rmtree(d.root)


def table(title, states):
    """states: {name: (links now, links of the new index)}"""
    say(f'\n##### {title}')
    differ = {n: (C(x[2] for x in w.keys() - h.keys()), C(x[2] for x in h.keys() - w.keys())) for n, (h, w) in states.items()}
    total = C(x[2] for x in next(iter(states.values()))[1])
    say(f'{"missing/extra":22} {"new index":>9} ' + ' '.join(f'{n:>15}' for n in states))
    for k in sorted({k for m, e in differ.values() for k in (*m, *e)}, key=lambda k: -max(m[k] + e[k] for m, e in differ.values())):
        say(f'{k:22} {total[k]:9} ' + ' '.join(f'{f"{m[k]}/{e[k]}":>15}' for m, e in differ.values()))
    say(f'{"all":22} {sum(total.values()):9} ' + ' '.join(f'{f"{sum(m.values())}/{sum(e.values())}":>15}' for m, e in differ.values()))


def judge(before, after, new):
    """Arguments at an outside function that the new index has elsewhere, by where it has them."""
    checked = collections.defaultdict(set)
    for (a, b, k, f, l), by in new.items():
        if k == 'calls' and by == 'go-types':
            checked[f, l].add(b)
    at, now = collections.defaultdict(list), collections.defaultdict(list)
    for x in sorted(of(new, 'arg_of') - before.keys()):
        at[x[0], x[3], x[4], last(x[1])].append(x)
    for x in sorted(of(after, 'arg_of')):
        now[x[0], x[3], x[4], last(x[1])].append(x)
    groups = collections.defaultdict(list)
    for x in sorted(of(before, 'arg_of') - new.keys()):
        if not outside(x[1]):
            continue
        a, b, k, f, l = x
        there = at[a, f, l, last(b)]
        y = there.pop(0) if there else None
        group = 'nothing' if y is None else 'open' if is_open(y[1]) else 'parameter' if '#param:' in y[1] else 'outside' if not y[1].startswith('repo/') or '::' not in y[1] else 'other own symbol'
        calls = {c for c in checked[f, l] if last(c) == last(b)}
        verdict = lambda t: 'not known' if not calls else 'right' if plain(t) in {plain(c) for c in calls} else 'wrong'
        was, should = verdict(b), 'open' if y is None or is_open(y[1]) else verdict(y[1])
        z = now[a, f, l, last(b)]
        then = 'as in the new index' if y in z else 'still outside' if x in z else 'open' if any(is_open(q[1]) for q in z) else 'else'
        groups[group].append((x, y, was, should, then, sorted(calls), z))
    for group, found in sorted(groups.items(), key=lambda g: -len(g[1])):
        say(f'\n=== {len(found)} arguments at an outside function before the change; in the new index: {group}')
        for (was, should, then), n in C((w, s, t) for _, _, w, s, t, _, _ in found).most_common():
            say(f'  {n:5} before the change {was}, new index {should}, after the change {then}')
        for (b, y, w, s), n in C((x[1], y[1] if y and not is_open(y[1]) else 'open', w, s) for x, y, w, s, *_ in found).most_common(25):
            say(f'     {n:5} {b} ({w}) | new index: {y} ({s})')
        random.seed(20261224)
        say(f'--- {min(shown, len(found))} examples')
        for n, (x, y, was, should, then, calls, z) in enumerate(random.sample(found, min(shown, len(found))), 1):
            l = x[4]
            say(f'{n:3} {x[3].removeprefix("repo/")}:{l}  {lines(x[3])[l - 1].strip()[:170]}')
            if not calls:
                say('        lines above: ' + ' / '.join(t.strip()[:100] for t in lines(x[3])[max(0, l - 4):l - 1]))
            say(f'        {x[0]} -> before: {x[1]} ({was}) | new index: {y and y[1]} ({should}) | after: {[q[1] for q in z][:3]} | checked call: {calls[:3]}')


def logged(d, since):
    d.log.flush()
    out = []
    for line in open(d.root / 'stdout.txt', errors='replace'):
        try:
            j = json.loads(line)
        except ValueError:
            continue
        if j.get('ts', 0) >= since:
            out.append(j)
    return out


new = {}
for v, binary in versions.items():
    d = links.Daemon(folder / f'new-{v}', binary, port, [('one', files)])
    new[v] = d.links()
    close(d)
table('two new indexes, before and after the change', {'after, before': (new['after'], new['before'])})
made = {x for x in new['before'].keys() & new['after'].keys() if new['before'][x] != new['after'][x]}
say('same link, made by another step:', len(made))
for x in sorted(new['before'].keys() ^ new['after'].keys())[:40]:
    say('   only', 'before' if x in new['before'] else 'after', x)

d = upgrade_daemon.Daemon(folder / 'older', older, port, [('one', files)])
old = d.links()
d.stop()
have, keep = {}, d.root
for v, binary in versions.items():
    # the same store for both, at the same place
    shutil.copytree(folder / 'older', folder / 'start', symlinks=True, ignore=shutil.ignore_patterns('*.sock', '*.pid', '*.lock'))
    d.root = folder / 'older'
    say(f'\n===== the start after the upgrade, {v} the change')
    d.again(binary)
    have[v] = d.links()
    d.stop()
    shutil.rmtree(folder / 'older')
    (folder / 'start').rename(folder / 'older')
shutil.rmtree(folder / 'older')
table('after the upgrade', {v: (have[v], new[v]) for v in versions})
gone = {v: of(old, 'arg_of') & of(new[v], 'arg_of') - have[v].keys() for v in versions}
say('arguments that the older version had as in the new index and that are gone after the upgrade:', {v: len(x) for v, x in gone.items()})
lost = {x for x in new['before'] if x in have['before'] and x not in have['after']}
say('links as in the new index before the change, but not after it:', len(lost), dict(C(x[2] for x in lost)))
for x in sorted(lost)[:40]:
    say('   ', x)
judge(have['before'], have['after'], new['before'])
path = {v: sum(x[2] == 'calls' and x[1].startswith('ext::go:path/filepath::') for x in have[v].keys() - new[v].keys()) for v in versions}
say('\nextra calls of path/filepath after the upgrade:', path)

if saved:
    edit = lambda n: f'\nfunc addedByTheCheck{n}() {{}}\n'
    times, states = collections.defaultdict(list), {}
    for turn, v in enumerate(('before', 'after', 'after', 'before')):  # this order, because later runs can be slower
        d = upgrade_daemon.Daemon(folder / f'daily-{turn}', versions[v], port, [('one', files)])
        d.notes = lambda since: None
        for name in saved:
            target, mine = d.repo / name, {'repo/' + name}
            for n in range(4):
                since = time.time()
                target.write_text((files / name).read_text() + edit(n))
                d.settle(6)
                seen = logged(d, since)
                times[f'save of {name}, whole patch', v] += [j['ms'] for j in seen if j.get('msg') == 'graph patch complete']
                times[f'save of {name}, linking', v].append(sum(j['elapsed'] for j in seen if j.get('msg') == 'resolver: incremental phase complete' and j.get('phase') in ('resolve_outgoing', 'resolve_incoming')) * 1000)
            pick = lambda rows: {x: by for x, by in rows.items() if x[3] in mine and 'addedByTheCheck' not in x[0] + x[1]}
            want = pick(new[v])
            states[f'{v} {turn} save', name] = pick(d.links()), want
            d.stop()
            target.write_text((files / name).read_text() + edit(9))
            since = time.time()
            d.again(versions[v])
            for j in logged(d, since):
                if j.get('msg') == 'daemon: warmup phase done' and j.get('phase') == 'resolve':
                    times[f'start after a change of {name}, linking', v].append(j['elapsed'] * 1000)
            states[f'{v} {turn} start', name] = pick(d.links()), want
        close(d)
    for name in saved:
        table(f'{name}: after a save and after a start with the changed file', {n.replace(' 0', '').replace(' 1', ''): s for (n, f), s in states.items() if f == name and n.split()[1] in '01'})
        for v in versions:
            both = [s[0] for (n, f), s in states.items() if f == name and n.startswith(v)]
            say(f'  {v}: arguments after the save and after the start are the same: {len({frozenset(of(x, "arg_of")) for x in both}) == 1}')
        for (n, f), (h, w) in states.items():
            if f == name and n in ('after 1 save', 'after 1 start'):
                for x in sorted(h.keys() - w.keys()):
                    if x[2] in ('arg_of', 'calls') and outside(x[1]):
                        say(f'      still outside {n}: {x[2]} {name}:{x[4]} {x[0]} -> {x[1]}')
    say('\n##### times in ms: median (all)')
    for what in sorted({w for w, _ in times}):
        say(f'  {what:75} ' + ' | '.join(f'{v} {statistics.median(times[what, v] or [0]):8.1f} ({", ".join(f"{t:.0f}" for t in times[what, v])})' for v in versions))
PY
build() { # <name> [commit]: the checked out state, or that commit
  local from=.
  if [ -n "${2:-}" ]; then
    git worktree add -q --detach "$work/source-$1" "$2" && from="$work/source-$1"
  fi
  (cd "$from" && go build -o "$work/gortex-$1" ./cmd/gortex) 2> "$work/build.log" || { tail -20 "$work/build.log"; exit 1; }
}

i=internal/indexer r=internal/resolver
tree() { # <commit> <paths...>
  git archive "$@" go.mod go.sum | tar -x -C "$work/files"
}
case "${PART:?}" in
  1)
    test=TestOutsideFunctionsTakeNoLinksByName
    only base outside-a
    step "the first commit alone: build and vet" vet
    step "the first commit alone: its test" go test "${race[@]}" -count=1 -v -run $test ./$i/
    only base outside-a outside-b
    step "build and vet" vet
    step "the test" go test "${race[@]}" -count=1 -v -run $test ./$i/
    without $r/repo_language_lookup.go 'withoutOutsideSymbols(edge, withoutAttributedTerminals(hits))' 'withoutAttributedTerminals(hits)' ./$i/ $test
    without $r/resolver.go 'if strings.HasPrefix(c.ID, "ext::") {' 'if false {' ./$i/ $test
    without $r/resolver.go '(e.Kind != graph.EdgeArgOf && e.Kind != graph.EdgeValueFlow)' 'e.Kind != graph.EdgeArgOf' ./$i/ $test
    MAYBE=1 without $r/cross_repo.go 'return withoutOutsideSymbols(e, out)' 'return out' ./$i/ $test
    MAYBE=1 without $r/cross_repo.go 'return withoutOutsideSymbols(e, cr.cachedFindNodesByName(name))' 'return cr.cachedFindNodesByName(name)' ./$i/ $test
    step "every test of the resolver" go test "${race[@]}" -count=1 -timeout 40m ./$r/
    step "tests of saves, starts and links" go test "${race[@]}" -count=1 -timeout 60m -run 'Save|Argument|Link|Fresh|Parity|GoMod|Enrich|Dataflow|External|PreEnrich|Whole' ./$i/
    step "lint" lint
    ;;
  2 | 3 | 4)
    mkdir -p "$work/files"
    case $PART in
      2)
        tree a702d005ba99a51fcf404e3f1d6393925a0f2b5c internal/resolver internal/reach internal/indexer
        examples=40 saved=(internal/resolver/resolver.go)
        ;;
      3)
        tree 6a9e2e8b3cb7dba5cad8921f3b7c0e46ae6aec41 internal/reach internal/platform internal/tokens internal/config internal/daemon
        examples=20 saved=(internal/daemon/server_test.go internal/reach/parameter_type.go internal/reach/reach_test.go)
        ;;
      4)
        git clone -q --depth 1 --branch v2.8.4 https://github.com/caddyserver/caddy "$work/files" 2>&1 | tail -3
        rm -rf "$work/files/.git"
        (cd "$work/files" && go mod download 2>&1 | tail -3)
        examples=40 saved=(admin.go modules/caddyhttp/server.go modules/caddytls/automation.go)
        ;;
    esac
    echo "Go files: $(find "$work/files" -name '*.go' | wc -l)"
    build older 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
    only base
    build before
    only base outside-a outside-b
    build after
    git reset -q --hard
    python3 "$work/lookup.py" "$work/files" "$work/run" "$work/gortex-older" "$work/gortex-before" "$work/gortex-after" 7701 $examples "${saved[@]}" 2>&1 || failed+=("the comparison")
    ;;
  *) exit 2 ;;
esac
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
