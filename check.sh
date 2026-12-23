#!/bin/bash
# Checks two small changes of what a save does after the links of its files are made:
#   callers  a field that a method writes through the methods it calls is looked up again for the callers of a
#            changed method as well, not only for the callers of the method that writes the field
#   waiting  arguments and results are linked to the called function also in the files that were waiting for it
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/links
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=()

cat > "$work/callers.patch" <<'PATCH_END'
diff --git a/internal/indexer/capability_write_set_test.go b/internal/indexer/capability_write_set_test.go
index c0f5573fd..d86035ddf 100644
--- a/internal/indexer/capability_write_set_test.go
+++ b/internal/indexer/capability_write_set_test.go
@@ -41,6 +41,11 @@ var capabilityWriteSetEdits = map[string]string{
 	// unchanged) lose the indirect mutation they had through it.
 	"use:touch_stops": strings.Replace(capabilityWriteSetTree()["pkg/use.go"],
 		"func (s *Store) Touch() { s.Bump() }", "func (s *Store) Touch() { _ = s }", 1),
+	// use.go: the same, and Outer reads a field more. It changed but mutates
+	// nothing new itself: Far, which only calls Outer, still loses its row.
+	"use:touch_stops_outer_reads": strings.NewReplacer(
+		"func (s *Store) Touch() { s.Bump() }", "func (s *Store) Touch() { _ = s }",
+		"\ts.Touch()\n}", "\ts.Touch()\n\t_ = s.n\n}").Replace(capabilityWriteSetTree()["pkg/use.go"]),
 	// use.go: Far is renamed; Touch, Outer and Both keep their inputs and
 	// their indirect mutations come from the prior.
 	"use:rename_in_place": strings.Replace(capabilityWriteSetTree()["pkg/use.go"],
diff --git a/internal/indexer/receiver_mutations_scoped.go b/internal/indexer/receiver_mutations_scoped.go
index b9683ace3..1223e1570 100644
--- a/internal/indexer/receiver_mutations_scoped.go
+++ b/internal/indexer/receiver_mutations_scoped.go
@@ -22,7 +22,8 @@ func indirectMutationEdgesForMethods(
 // when expandFrom is nil). Every root is evaluated and emitted; only callers
 // reachable backwards from an expanding root join them. A root whose mutated
 // field set is unchanged cannot change any caller's summary — callers read a
-// callee only through that set — so it need not expand.
+// callee only through that set — so it need not expand. When an expanding root
+// reaches it, its set can change through that call, and its callers join too.
 func indirectMutationEdgesForRoots(
 	g graph.Store,
 	seedMethods []*graph.Node,
@@ -48,6 +49,7 @@ func indirectMutationEdgesForRoots(
 	}
 
 	impacted := make(map[string]*graph.Node)
+	walked := make(map[string]struct{}, len(seedMethods)) // methods whose callers are read
 	frontier := make([]string, 0, len(seedMethods))
 	for _, method := range seedMethods {
 		if method == nil || method.Kind != graph.KindMethod || receiverOf(method) == "" {
@@ -62,6 +64,7 @@ func indirectMutationEdgesForRoots(
 				continue
 			}
 		}
+		walked[method.ID] = struct{}{}
 		frontier = append(frontier, method.ID)
 	}
 	// Receiver-call dependants are the only unchanged sources whose mutation
@@ -76,7 +79,7 @@ func indirectMutationEdgesForRoots(
 				if field == "" && !self {
 					continue
 				}
-				if _, seen := impacted[edge.From]; seen {
+				if _, seen := walked[edge.From]; seen {
 					continue
 				}
 				if _, seen := seenCandidates[edge.From]; seen {
@@ -94,6 +97,7 @@ func indirectMutationEdgesForRoots(
 				continue
 			}
 			impacted[id] = method
+			walked[id] = struct{}{}
 			next = append(next, id)
 		}
 		frontier = next
PATCH_END
cat > "$work/waiting.patch" <<'PATCH_END'
diff --git a/internal/indexer/incremental_batch.go b/internal/indexer/incremental_batch.go
index 950137065..108de5479 100644
--- a/internal/indexer/incremental_batch.go
+++ b/internal/indexer/incremental_batch.go
@@ -1562,6 +1562,7 @@ func (idx *Indexer) commitStructuralIncrementalBatch(
 		}
 		idx.observeIncrementalCatchup("dataflow", paths)
 		idx.materializeDataflowParamsForStages(stages)
+		idx.materializeDataflowParamsForFiles(rebound)
 		if len(sameRepoRenamed) > 0 {
 			idx.observeIncrementalCatchup("dataflow", sameRepoRenamed)
 			idx.materializeDataflowParamsForFiles(sameRepoRenamed)
diff --git a/internal/indexer/incremental_watcher_batch.go b/internal/indexer/incremental_watcher_batch.go
index dcaf0c359..13ca880ad 100644
--- a/internal/indexer/incremental_watcher_batch.go
+++ b/internal/indexer/incremental_watcher_batch.go
@@ -220,9 +220,10 @@ type resolutionCatchupOutcome struct {
 	factFiles []string
 	refused   bool
 	// rebound are the files, other than the caught-up ones, whose references
-	// the resolver bound. The facts step writes their facts too; a refusal
-	// before it adds them to factFiles, because the retry sees the references
-	// as bound and must be told whose facts are still to write.
+	// the resolver bound. The dataflow step moves their arguments and results
+	// to the callee's parameters, and the facts step writes their facts too; a
+	// refusal before it adds them to factFiles, because the retry sees the
+	// references as bound and must be told whose facts are still to write.
 	rebound []string
 }
 
@@ -296,7 +297,7 @@ func (idx *Indexer) incrementalResolutionCatchupSteps(
 	}
 	changedDataflow := func() {
 		idx.observeIncrementalCatchup("dataflow", files)
-		idx.materializeDataflowParamsForFiles(files)
+		idx.materializeDataflowParamsForFiles(appendUniqueSorted(files, out.rebound...))
 	}
 	record := func(stats *resolver.ResolveStats) {
 		batch.recordResolveStats(stats)
@@ -975,7 +976,7 @@ func (idx *Indexer) startStandaloneCatchup(work *catchupWork) *catchupRun {
 				names := mode.publication.beginPatchLap(patchResolve)
 				nameStats := idx.resolveReceiptNames(vanished)
 				batch.recordResolveStats(nameStats)
-				idx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))
+				idx.catchUpReboundFiles(nameStats)
 				if nameStats != nil && (nameStats.WriteRefused || len(nameStats.DroppedFiles) > 0) {
 					namesWriteRefused = true
 				}
@@ -1668,7 +1669,7 @@ func (mi *MultiIndexer) planIncrementalRepoResolution(
 				nameStats := mi.runMasterResolveNamesForRepo(repoPrefix, vanished)
 				recordStats(nameStats)
 				if idx != nil {
-					idx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))
+					idx.catchUpReboundFiles(nameStats)
 				}
 				if nameStats != nil && (nameStats.WriteRefused || len(nameStats.DroppedFiles) > 0) {
 					namesWriteRefused = true
diff --git a/internal/indexer/indexer.go b/internal/indexer/indexer.go
index 419f40685..e67fe664b 100644
--- a/internal/indexer/indexer.go
+++ b/internal/indexer/indexer.go
@@ -6385,6 +6385,7 @@ func (idx *Indexer) indexFile(
 		// out-edges — not a whole-graph AllEdges scan — so an
 		// incremental edit stays O(file), not O(all edges).
 		idx.materializeDataflowParamsForFile(graphPath, result.Edges)
+		idx.materializeDataflowParamsForFiles(idx.reboundFactFiles(resolveStats))
 		flushRenamedRequireCallers()
 		// Clone detection. EvictFile above removed this file's
 		// EdgeSimilarTo edges in both directions. When the incremental
diff --git a/internal/indexer/ref_facts.go b/internal/indexer/ref_facts.go
index 2544ec1b6..56a1481af 100644
--- a/internal/indexer/ref_facts.go
+++ b/internal/indexer/ref_facts.go
@@ -138,6 +138,15 @@ func (idx *Indexer) reboundFactFiles(stats *resolver.ResolveStats) []string {
 	return filterSameRepoPaths(idx.repoPrefix, slices.Collect(maps.Keys(stats.ReboundFiles)))
 }
 
+// catchUpReboundFiles finishes the references a pass over names bound in files
+// no other step of the save reads: their arguments and results move to the
+// callee's parameters, and their facts are written.
+func (idx *Indexer) catchUpReboundFiles(stats *resolver.ResolveStats) {
+	files := idx.reboundFactFiles(stats)
+	idx.materializeDataflowParamsForFiles(files)
+	idx.persistRefFactsForFiles(files)
+}
+
 // persistRefFactsForFiles re-derives and persists the resolved-reference facts
 // for the given graph file paths (delete-then-set per file so stale facts from
 // removed references don't linger). Every requested file is deleted even when
diff --git a/internal/indexer/waiting_arguments_test.go b/internal/indexer/waiting_arguments_test.go
new file mode 100644
index 000000000..c7fb6baf9
--- /dev/null
+++ b/internal/indexer/waiting_arguments_test.go
@@ -0,0 +1,69 @@
+//go:build !gortex_indexer_sharded || gortex_indexer_shard1
+
+package indexer
+
+import (
+	"fmt"
+	"path/filepath"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+)
+
+// A call can wait for a save of another file: its function is written later, or
+// a second method of its name has to go first. That save links the call's
+// arguments and its result as well, as a new index does.
+func TestSaveLinksTheArgumentsOfWaitingCalls(t *testing.T) {
+	area := func(owner, param string) string {
+		return fmt.Sprintf("package p\n\ntype %[1]s struct{}\n\nfunc (%[1]s) Area(%[2]s int) int { return %[2]s }\n", owner, param)
+	}
+	const mod = "module example.test/p\n\ngo 1.24\n"
+	batch := func(r *linkRepo, path string) error {
+		_, err := r.mi.IncrementalReindexRepo("repo", []string{path})
+		return err
+	}
+	watched := func(r *linkRepo, path string) error {
+		_, err := r.mi.GetIndexer("repo").incrementalPointWatcherPath(r.root, path)
+		return err
+	}
+	for name, tc := range map[string]struct {
+		files map[string]string
+		saved string
+		want  string
+		ways  map[string]func(r *linkRepo, path string) error
+	}{
+		"function written later": {
+			files: map[string]string{"go.mod": mod, "use.go": "package p\n\nfunc Use(n int) int {\n\tm := One(n)\n\treturn m\n}\n"},
+			saved: "package p\n\nfunc One(x int) int { return x }\n",
+			want:  "repo/use.go::Use#param:n -arg_of-> repo/lib.go::One#param:x",
+			ways: map[string]func(r *linkRepo, path string) error{
+				"batch": batch, "watched": watched,
+				"batch resolved at once": func(r *linkRepo, path string) error {
+					_, err := r.mi.GetIndexer("repo").incrementalReindexPathsMode(r.root, []string{path}, incrementalPathMode{})
+					return err
+				},
+				"file": func(r *linkRepo, path string) error { return r.mi.GetIndexer("repo").IndexFile(path) },
+			},
+		},
+		"other method gone": {
+			files: map[string]string{
+				"go.mod": mod, "lib.go": area("Shape", "a"), "box.go": area("Box", "b"),
+				"use.go": "package p\n\nimport \"example.org/missing\"\n\nfunc Use(n int) int {\n\tx := missing.New()\n\tm := x.Area(n)\n\treturn m\n}\n",
+			},
+			saved: "package p\n\ntype Shape struct{}\n",
+			want:  "repo/use.go::Use#param:n -arg_of-> repo/box.go::Box.Area#param:b",
+			ways:  map[string]func(r *linkRepo, path string) error{"batch": batch, "watched": watched},
+		},
+	} {
+		for way, save := range tc.ways {
+			t.Run(name+"/"+way, func(t *testing.T) {
+				r := newLinkRepo(t, tc.files)
+				r.files["lib.go"] = tc.saved
+				r.write("lib.go")
+				require.NoError(t, save(r, filepath.Join(r.root, "lib.go")))
+				r.requireEdge(tc.want)
+				r.requireFresh()
+			})
+		}
+	}
+}
PATCH_END
cat > "$work/worktree_test.go" <<'TEST_END'
//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"fmt"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/zzet/gortex/internal/graph"
)

// The same two saves in a linked worktree.
func TestWorktreeSaveLinksTheArgumentsOfWaitingCalls(t *testing.T) {
	area := func(owner, param string) string {
		return fmt.Sprintf("package p\n\ntype %[1]s struct{}\n\nfunc (%[1]s) Area(%[2]s int) int { return %[2]s }\n", owner, param)
	}
	const mod = "module example.test/p\n\ngo 1.24\n"
	for name, tc := range map[string]struct {
		files map[string]string
		saved string
		want  string
	}{
		"function written later": {
			files: map[string]string{
				"go.mod": mod, "lib.go": "package p\n",
				"use.go": "package p\n\nfunc Use(n int) int {\n\tm := One(n)\n\treturn m\n}\n",
			},
			saved: "package p\n\nfunc One(x int) int { return x }\n",
			want:  "lib.go::One#param:x",
		},
		"other method gone": {
			files: map[string]string{
				"go.mod": mod, "lib.go": area("Shape", "a"), "box.go": area("Box", "b"),
				"use.go": "package p\n\nimport \"example.org/missing\"\n\nfunc Use(n int) int {\n\tx := missing.New()\n\tm := x.Area(n)\n\treturn m\n}\n",
			},
			saved: "package p\n\ntype Shape struct{}\n",
			want:  "box.go::Box.Area#param:b",
		},
	} {
		t.Run(name, func(t *testing.T) {
			f, _, l := mcpChainFixture(t, tc.files, false)
			out := mcpEdit(t, l, f, func() { builderWriteFile(t, f.worktree, "lib.go", tc.saved) })
			view := chainMaterialize(t, f)
			defer view.Close()
			var targets []string
			for _, e := range view.Reader.GetOutEdges(builderRepoPrefix + "/use.go::Use#param:n") {
				if e.Kind == graph.EdgeArgOf {
					targets = append(targets, e.To)
				}
			}
			covered := generationCovered(t, f.store, out.DirtyGenerationID)
			t.Logf("the save's generation covers %v, the argument goes to %v", covered, targets)
			kindParityCheck(t, name, f.worktree, view.Reader, covered, []string{"lib.go"})
			require.Equal(t, []string{builderRepoPrefix + "/" + tc.want}, targets)
		})
	}
}
TEST_END

step() { # <name> <command...>: runs it, shows the end of its output, or the failures
  local name=$1 from=$SECONDS
  shift
  echo "===== $name"
  if "$@" > "$work/step.log" 2>&1; then
    tail -n 25 "$work/step.log"
    echo "RESULT ok: $name ($((SECONDS - from)) s)"
  else
    failed+=("$name")
    grep -nE -- '--- FAIL|^FAIL|^panic|DATA RACE|\.go:[0-9]+:[0-9]+: ' "$work/step.log" | head -80
    tail -n 250 "$work/step.log"
    echo "RESULT FAILED: $name ($((SECONDS - from)) s)"
  fi
}

without() { # <file> <text> <replacement> <package> <tests>: the tests must fail when this part of the change is gone
  local from=$SECONDS
  cp "$1" "$work/kept"
  python3 - "$1" "$2" "$3" <<'PY' || { failed+=("change $1"); return; }
import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, (path, old, text.count(old))
open(path, 'w').write(text.replace(old, new))
PY
  if go test -count=1 -run "$5" "$4" > "$work/without.log" 2>&1; then
    failed+=("without: $2")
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


vet() {
  go build ./... || return 1
  for n in 1 2; do
    go vet -tags "gortex_indexer_sharded gortex_indexer_shard$n" ./internal/indexer/... || return 1
  done
}

lint() {
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || return 1
  "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/indexer/...
}

i=internal/indexer
callers='TestPerSaveCapability|TestCapabilityPassReadsOnlyTheChangedSourcesInputs'
waiting='TestSaveLinksTheArgumentsOfWaitingCalls'
git apply "$work/callers.patch" "$work/waiting.patch" || exit 1
git diff --stat
case "${PART:?}" in
  1)
    step "build, and vet with each half's tag" vet
    step "callers: the tests" go test "${race[@]}" -count=1 -v -run "$callers" ./$i/
    step "waiting: the tests" go test "${race[@]}" -count=1 -v -run "$waiting" ./$i/
    cp "$work/worktree_test.go" $i/waiting_worktree_check_test.go
    step "waiting: the same saves in a linked worktree" go test "${race[@]}" -count=1 -v -run TestWorktreeSaveLinksTheArgumentsOfWaitingCalls ./$i/
    rm $i/waiting_worktree_check_test.go
    without $i/receiver_mutations_scoped.go 'seen := walked[edge.From]; seen' 'seen := impacted[edge.From]; seen' ./$i/ "$callers"
    without $i/incremental_watcher_batch.go 'idx.materializeDataflowParamsForFiles(appendUniqueSorted(files, out.rebound...))' 'idx.materializeDataflowParamsForFiles(files)' ./$i/ "$waiting"
    without $i/incremental_watcher_batch.go $'batch.recordResolveStats(nameStats)\n\t\t\t\tidx.catchUpReboundFiles(nameStats)' $'batch.recordResolveStats(nameStats)\n\t\t\t\tidx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))' ./$i/ "$waiting"
    without $i/incremental_watcher_batch.go $'if idx != nil {\n\t\t\t\t\tidx.catchUpReboundFiles(nameStats)' $'if idx != nil {\n\t\t\t\t\tidx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))' ./$i/ "$waiting"
    without $i/incremental_batch.go $'\t\tidx.materializeDataflowParamsForFiles(rebound)\n' '' ./$i/ "$waiting"
    without $i/indexer.go $'\t\tidx.materializeDataflowParamsForFiles(idx.reboundFactFiles(resolveStats))\n' '' ./$i/ "$waiting"
    step "lint of the changed package" lint
    ;;
  *) exit 2 ;;
esac
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
