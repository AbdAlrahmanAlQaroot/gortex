#!/bin/bash
# Checks five groups of changes to the links between symbols after files changed. Parts 1 and 2 run the tests of each
# group without the others, and all resolver tests with every group. Parts 3 and 4 run all indexer tests with every
# group. Part 5 compares the links after several changed files with v0.64.14. Part 6 counts the links that a bare name
# cannot mean, in a new index of the whole repository and after a switch to other commits.
set -uo pipefail
base=deef81d90386b89859f44a497f766c47c3ffe0b2
work=${RUNNER_TEMP:-/tmp}/links
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=() plain=ok

cat > "$work/late.patch" <<'PATCH_END'
diff --git a/internal/indexer/edit_delta_param_carry.go b/internal/indexer/edit_delta_param_carry.go
index 9589e1a8c..809027894 100644
--- a/internal/indexer/edit_delta_param_carry.go
+++ b/internal/indexer/edit_delta_param_carry.go
@@ -77,8 +77,9 @@ func argOfIntoSurvivingOwner(frontier restubFrontier, param *graph.Node, edge *g
 // argument in a file the save does not re-parse. Such an edge is re-stated for
 // its source, which says nothing about its target. A target that comes back is
 // kept, a parameter only at the same position. An argument into any other
-// parameter goes back to the owner, as in argOfIntoSurvivingOwner. Any other
-// edge is dropped, since its target is gone.
+// parameter goes back to the owner, as in argOfIntoSurvivingOwner, and a value
+// assigned to a definition that is gone to its name. Any other edge is dropped,
+// since its target is gone.
 func dataflowOffLostTargets(carried []*graph.Edge, stages []*incrementalBatchStage, frontiers []restubFrontier, evicted map[string]struct{}) []*graph.Edge {
 	type declared struct {
 		stage int
@@ -117,11 +118,24 @@ func dataflowOffLostTargets(carried []*graph.Edge, stages []*incrementalBatchSta
 			kept = append(kept, edge)
 		} else if moved := argOfIntoSurvivingOwner(frontier, target.node, edge); moved != nil {
 			kept = append(kept, moved)
+		} else if edge.Kind == graph.EdgeValueFlow {
+			kept = append(kept, valueFlowToName(edge, target.node))
 		}
 	}
 	return kept
 }
 
+// valueFlowToName returns a copy of edge that ends at the name of target, a
+// definition that is gone, in the form a parse of the assignment gives it.
+func valueFlowToName(edge *graph.Edge, target *graph.Node) *graph.Edge {
+	parked := *edge
+	parked.To = graph.UnresolvedMarker + target.Name
+	if target.Kind == graph.KindField || target.Kind == graph.KindMethod {
+		parked.To = graph.UnresolvedMarker + "*." + target.Name
+	}
+	return &parked
+}
+
 // unchangedLocalArgumentReplay uses the fresh extraction of a re-derived Go
 // file to restore a bound same-file argument. Scoped dataflow starts at file
 // nodes, so it can miss the fresh arg_of from a node-less source.
diff --git a/internal/indexer/edit_delta_prior_bindings.go b/internal/indexer/edit_delta_prior_bindings.go
index 6f0208bef..91106c749 100644
--- a/internal/indexer/edit_delta_prior_bindings.go
+++ b/internal/indexer/edit_delta_prior_bindings.go
@@ -18,8 +18,9 @@ import (
 //     and the prior reference sat at the same line relative to that
 //     declaration's start (an edit elsewhere in the file shifts both alike);
 //   - the prior reference had the same kind and named the same symbol: its
-//     target's name is the fresh reference's bare name, and exactly one prior
-//     target with the same receiver and qualification evidence matches;
+//     target's name is the fresh reference's bare name, a Go reference can mean
+//     the target as it is written, and exactly one prior target with the same
+//     receiver and qualification evidence matches;
 //   - the target survives: a target in a reparsed file keeps its identity and
 //     its declaration (not among the changed names);
 //   - nothing in the batch can change the candidates: no declaration of the
@@ -214,7 +215,7 @@ func stagePriorBindings(g graph.Store, stages []*incrementalBatchStage, view inc
 					continue
 				}
 				target := targets[candidate.target]
-				if target == nil || target.Name != name {
+				if target == nil || target.Name != name || otherGoForm(edge, target) {
 					continue
 				}
 				if _, inReparsed := reparsed[target.FilePath]; inReparsed {
diff --git a/internal/indexer/incremental_batch.go b/internal/indexer/incremental_batch.go
index 395a5d6dc..483ac681e 100644
--- a/internal/indexer/incremental_batch.go
+++ b/internal/indexer/incremental_batch.go
@@ -2414,6 +2414,20 @@ func planIncomingRestub(
 					}
 					continue
 				}
+				if edge != nil && edge.Kind == graph.EdgeValueFlow {
+					// A value another file assigns to this definition, a
+					// field say. The assignment says nothing about the
+					// contract, so the edge holds while the identity does.
+					if _, duplicate := carriedSeen[edge]; !duplicate && !graph.IsUnresolvedTarget(edge.To) && callerSurvives(edge) {
+						carriedSeen[edge] = struct{}{}
+						if _, survives := frontier.survivingIDs[node.ID]; survives {
+							carried = append(carried, edge)
+						} else {
+							carried = append(carried, valueFlowToName(edge, node))
+						}
+					}
+					continue
+				}
 				if edge != nil && callerOwnedDataflowIn(edge.Kind) {
 					// A dataflow edge another file records into this
 					// definition (an argument it passes, a value a closure
diff --git a/internal/indexer/incremental_resolve.go b/internal/indexer/incremental_resolve.go
index d2878637c..e835f9e54 100644
--- a/internal/indexer/incremental_resolve.go
+++ b/internal/indexer/incremental_resolve.go
@@ -3,6 +3,7 @@ package indexer
 import (
 	"encoding/binary"
 	"maps"
+	"path"
 	"sort"
 	"strings"
 
@@ -60,6 +61,7 @@ type reuseKey struct {
 
 type reuseVal struct {
 	to         string
+	target     *graph.Node // set under the plain key only
 	confidence float64
 	confLabel  string
 	origin     string
@@ -187,7 +189,7 @@ func recordReuseEdge(reuse map[reuseKey]*reuseVal, e *graph.Edge, target *graph.
 		}
 	} else {
 		reuse[k] = &reuseVal{
-			to: e.To, confidence: e.Confidence, confLabel: e.ConfidenceLabel,
+			to: e.To, target: target, confidence: e.Confidence, confLabel: e.ConfidenceLabel,
 			origin: e.Origin, tier: e.Tier, resolution: reuseResolutionTag(e), semanticMeta: semMeta,
 		}
 	}
@@ -335,7 +337,32 @@ func lookupReuseVal(reuse map[reuseKey]*reuseVal, e *graph.Edge) *reuseVal {
 	if name == "" {
 		return nil
 	}
-	return reuse[reuseKey{from: e.From, kind: e.Kind, recv: recv, qualifier: edgeBindingQualifier(e).reuseKey(), name: name}]
+	v := reuse[reuseKey{from: e.From, kind: e.Kind, recv: recv, qualifier: edgeBindingQualifier(e).reuseKey(), name: name}]
+	if v != nil && otherGoForm(e, v.target) {
+		return nil
+	}
+	return v
+}
+
+// otherGoForm reports a pending Go reference that is written in a form which
+// never means this target. The name alone does not tell: a function may use a
+// variable `key` next to `entry.key`, or append next to `list.append`. A member
+// is never a variable of the function, a builtin or a function of the package
+// itself, and a bare name is never a method or a field.
+func otherGoForm(e *graph.Edge, target *graph.Node) bool {
+	if !strings.HasSuffix(e.FilePath, ".go") {
+		return false
+	}
+	name := graph.UnresolvedName(e.To)
+	switch target.Kind {
+	case graph.KindFunction:
+		return strings.HasPrefix(name, "*.") && path.Dir(target.FilePath) == path.Dir(e.FilePath)
+	case graph.KindLocal, graph.KindParam, graph.KindBuiltin:
+		return strings.HasPrefix(name, "*.")
+	case graph.KindMethod, graph.KindField:
+		return !strings.ContainsAny(name, ".:")
+	}
+	return false
 }
 
 // applyReuseVal points a pending edge at a captured resolution.
diff --git a/internal/indexer/incremental_reuse_per_site_test.go b/internal/indexer/incremental_reuse_per_site_test.go
index eba638b0c..f4f8018a9 100644
--- a/internal/indexer/incremental_reuse_per_site_test.go
+++ b/internal/indexer/incremental_reuse_per_site_test.go
@@ -86,3 +86,20 @@ func TestReuseCaptureKeepsOneBindPerKeyOnlyWhenEverySiteAgrees(t *testing.T) {
 		})
 	}
 }
+
+// The key holds only the name, so a variable `key` of a Go function shares it
+// with `entry.key`. A reference takes only a target its own form can mean.
+func TestReuseKeepsGoMembersApartFromBareNames(t *testing.T) {
+	for kind, member := range map[graph.NodeKind]bool{
+		graph.KindParam: false, graph.KindLocal: false, graph.KindBuiltin: false, graph.KindFunction: false, graph.KindField: true, graph.KindMethod: true,
+	} {
+		target := &graph.Node{ID: "a.go::key", Kind: kind, Name: "key", FilePath: "a.go"}
+		reference := func(to string) *graph.Edge {
+			return &graph.Edge{From: "a.go::A", To: to, Kind: graph.EdgeReads, FilePath: "a.go"}
+		}
+		reuse := map[reuseKey]*reuseVal{}
+		recordReuseEdge(reuse, reference(target.ID), target, false)
+		require.Equal(t, member, lookupReuseVal(reuse, reference(graph.UnresolvedMarker+"*.key")) != nil, "%s as a member", kind)
+		require.Equal(t, !member, lookupReuseVal(reuse, reference(graph.UnresolvedMarker+"key")) != nil, "%s as a bare name", kind)
+	}
+}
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
index 000000000..107754ca3
--- /dev/null
+++ b/internal/indexer/waiting_arguments_test.go
@@ -0,0 +1,143 @@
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
+	"go.uber.org/zap"
+
+	"github.com/zzet/gortex/internal/config"
+	"github.com/zzet/gortex/internal/graph"
+	"github.com/zzet/gortex/internal/parser"
+	"github.com/zzet/gortex/internal/parser/languages"
+)
+
+// A call can wait for a save of another file: its function is written later, or
+// a second method of its name has to go first. That save links the call's
+// arguments and its result as well, as a new index does.
+func TestSaveLinksTheArgumentsOfWaitingCalls(t *testing.T) {
+	const mod = "module example.test/p\n\ngo 1.24\n"
+	area := func(owner, param string) string {
+		return fmt.Sprintf("package p\n\ntype %[1]s struct{}\n\nfunc (%[1]s) Area(%[2]s int) int { return %[2]s }\n", owner, param)
+	}
+	shapes := map[string]string{
+		"go.mod": mod, "lib.go": area("Shape", "a"), "box.go": area("Box", "b"),
+		"use.go": "package p\n\nfunc Use(n int, all map[string]Box) int {\n\tm := 0\n\tfor _, x := range all {\n\t\tm = x.Area(n)\n\t}\n\treturn m\n}\n",
+	}
+	const boxed = "repo/use.go::Use#param:n -arg_of-> repo/box.go::Box.Area#param:b"
+	cases := map[string]struct {
+		files       map[string]string
+		saved, want string // saved is lib.go after the save, "" when it is deleted
+	}{
+		"function written later": {
+			files: map[string]string{"go.mod": mod, "use.go": "package p\n\nfunc Use(n int) int {\n\tm := One(n)\n\treturn m\n}\n"},
+			saved: "package p\n\nfunc One(x int) int { return x }\n",
+			want:  "repo/use.go::Use#param:n -arg_of-> repo/lib.go::One#param:x",
+		},
+		"other method gone":        {files: shapes, saved: "package p\n\ntype Shape struct{}\n", want: boxed},
+		"other method's file gone": {files: shapes, want: boxed},
+	}
+	ways := map[string]func(r *linkRepo, path string) error{
+		"batch": func(r *linkRepo, path string) error {
+			_, err := r.mi.IncrementalReindexRepo("repo", []string{path})
+			return err
+		},
+		"watched": func(r *linkRepo, path string) error {
+			_, err := r.mi.GetIndexer("repo").incrementalPointWatcherPath(r.root, path)
+			return err
+		},
+		"watched alone": func(r *linkRepo, path string) error {
+			registry := parser.NewRegistry()
+			registry.Register(languages.NewGoExtractor())
+			idx := New(r.store, registry, config.Default().Index, zap.NewNop())
+			defer idx.Close()
+			idx.SetRepoPrefix("repo")
+			idx.SetWorkspaceID("repo")
+			idx.SetProjectID("repo")
+			idx.SetRootPath(r.root)
+			idx.SetFileMtimes(r.mi.GetIndexer("repo").FileMtimes())
+			_, err := idx.incrementalPointWatcherPath(r.root, path)
+			return err
+		},
+	}
+	for name, tc := range cases {
+		for way, save := range ways {
+			t.Run(name+"/"+way, func(t *testing.T) {
+				r := newLinkRepo(t, tc.files)
+				if tc.saved == "" {
+					delete(r.files, "lib.go")
+				} else {
+					r.files["lib.go"] = tc.saved
+				}
+				r.write("lib.go")
+				require.NoError(t, save(r, filepath.Join(r.root, "lib.go")))
+				r.requireEdge(tc.want)
+				if way != "watched alone" {
+					r.requireFresh()
+				}
+			})
+		}
+	}
+}
+
+// A function may use a variable, a function or a builtin next to a member of
+// that name. Saves keep the two apart: neither takes the link of the other, and
+// that one stays open does not keep the other open.
+func TestSavesKeepMembersApartFromBareNames(t *testing.T) {
+	const use = "package use\n\nimport \"example.org/missing\"\n\nfunc Use(key string, ids []int) {\n\tx := missing.New()\n\tids = append(ids, 1)\n\tx.append(ids)\n\tshow(x.key)\n\tshow(key); show(x.key)\n}\n\nfunc show(s string) {}\n\nfunc help() {}\n"
+	const edit = "\nfunc Edit(key string) {\n\tx := missing.New()\n\tx.help()\n\tshow(key)\n}\n"
+	const edited = "\nfunc Edit(key string) {\n\tx := missing.New()\n\tx.help()\n\tshow(x.key)\n\thelp()\n}\n"
+	const lists = "package use\n\ntype one struct{}\n\nfunc (one) help() {}\n\ntype two struct{}\n\nfunc (two) help() {}\n"
+	r := newLinkRepo(t, map[string]string{"go.mod": "module example.test/use\n\ngo 1.24\n", "use.go": use + edit, "lists.go": lists})
+	for _, saved := range []string{"", use + edit + "\nfunc Added() {}\n", use + edited, use + edit} {
+		if saved != "" {
+			r.save(map[string]string{"use.go": saved})
+		}
+		r.requireEdge("repo/use.go::Use -reads-> repo/use.go::Use#param:key")
+		r.requireEdge("repo/use.go::Use -reads-> unresolved::*.key")
+		r.requireEdge("repo/use.go::Use -calls-> repo::builtin::go::append")
+		r.requireEdge("repo/use.go::Use -calls-> unresolved::*.append")
+		r.requireEdge("repo/use.go::Edit -calls-> unresolved::*.help")
+		if saved == use+edited {
+			r.requireEdge("repo/use.go::Edit -reads-> unresolved::*.key")
+			r.requireEdge("repo/use.go::Edit -calls-> repo/use.go::help")
+		}
+		r.requireFresh()
+	}
+}
+
+// A value that another file assigns to a field can be linked to the field once
+// the Go check has confirmed what the assignment refers to. A save of the
+// field's file keeps that link while the field is there, whatever its type, and
+// leaves the assignment open, as an index does, once the field is gone.
+func TestSaveKeepsTheValuesOtherFilesAssignToAField(t *testing.T) {
+	const box = "package p\n\ntype Box struct{ n int }\n\nfunc size() int { return 1 }\n"
+	r := newLinkRepo(t, map[string]string{
+		"go.mod": "module example.test/p\n\ngo 1.24\n", "box.go": box,
+		"use.go": "package p\n\nfunc Set(b *Box, v int) {\n\tb.n = v\n\tb.n = 1 + size()\n}\n",
+	})
+	sources := []string{"repo/use.go::Set#param:v", "repo/box.go::size"}
+	var bound []graph.EdgeReindex
+	for _, e := range r.store.AllEdges() {
+		if e.Kind == graph.EdgeValueFlow && e.To == "unresolved::*.n" {
+			bound = append(bound, graph.EdgeReindex{Edge: e, OldTo: e.To})
+			e.To = "repo/box.go::Box.n"
+		}
+	}
+	require.Len(t, bound, len(sources))
+	require.Empty(t, graph.ApplyEdgeReindexes(r.store, bound))
+	for _, step := range []struct{ saved, target string }{
+		{box + "\n// note\n", "repo/box.go::Box.n"},
+		{"package p\n\ntype Box struct{ n int64 }\n\nfunc size() int { return 1 }\n", "repo/box.go::Box.n"},
+		{"package p\n\ntype Box struct{}\n\nfunc size() int { return 1 }\n", "unresolved::*.n"},
+	} {
+		r.save(map[string]string{"box.go": step.saved})
+		for _, source := range sources {
+			r.requireEdge(source + " -value_flow-> " + step.target)
+		}
+	}
+}
diff --git a/internal/resolver/incremental.go b/internal/resolver/incremental.go
index d0012ffb9..36372ab45 100644
--- a/internal/resolver/incremental.go
+++ b/internal/resolver/incremental.go
@@ -1,6 +1,10 @@
 package resolver
 
-import "github.com/zzet/gortex/internal/graph"
+import (
+	"strings"
+
+	"github.com/zzet/gortex/internal/graph"
+)
 
 // Incremental single-file resolve: skip re-resolving a file's references that
 // were already unresolved before the edit.
@@ -64,9 +68,13 @@ func (r *Resolver) SetIncrementalSkip(priorUnresolved []*graph.Edge) {
 // kind, receiver type, referenced name — independent of line number and of
 // whether the edge is currently resolved. The captured prior edges and the
 // freshly re-parsed ones run through the same function, so an unchanged
-// reference produces the same key and is recognised as a carry-over.
+// reference produces the same key and is recognised as a carry-over. A Go name
+// keeps the form it is written in: an open `x.run()` says nothing about `run()`.
 func (r *Resolver) edgeShape(e *graph.Edge) string {
-	name := identifierFromTarget(graph.UnresolvedName(e.To))
+	name := graph.UnresolvedName(e.To)
+	if !strings.HasSuffix(e.FilePath, ".go") {
+		name = identifierFromTarget(name)
+	}
 	return e.From + "\x1f" + string(e.Kind) + "\x1f" + edgeReceiverType(e) + "\x1f" + name
 }
 
PATCH_END
cat > "$work/callers.patch" <<'PATCH_END'
diff --git a/internal/indexer/capability_write_set_test.go b/internal/indexer/capability_write_set_test.go
index c0f5573fd..600b252ba 100644
--- a/internal/indexer/capability_write_set_test.go
+++ b/internal/indexer/capability_write_set_test.go
@@ -41,6 +41,11 @@ var capabilityWriteSetEdits = map[string]string{
 	// unchanged) lose the indirect mutation they had through it.
 	"use:touch_stops": strings.Replace(capabilityWriteSetTree()["pkg/use.go"],
 		"func (s *Store) Touch() { s.Bump() }", "func (s *Store) Touch() { _ = s }", 1),
+	// use.go: the same, and Outer prints a field. It changed but mutates
+	// nothing new itself: Far, which only calls Outer, still loses its row.
+	"use:touch_stops_outer_reads": strings.NewReplacer(
+		"func (s *Store) Touch() { s.Bump() }", "func (s *Store) Touch() { _ = s }",
+		"\ts.Touch()\n}", "\ts.Touch()\n\tprintln(s.n)\n}").Replace(capabilityWriteSetTree()["pkg/use.go"]),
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
cat > "$work/prefix.patch" <<'PATCH_END'
diff --git a/internal/indexer/member_links_test.go b/internal/indexer/member_links_test.go
index 7d7de3693..6a3b82cbf 100644
--- a/internal/indexer/member_links_test.go
+++ b/internal/indexer/member_links_test.go
@@ -295,6 +295,20 @@ func TestWorktreeSaveDropsWhatATypeNoLongerImplements(t *testing.T) {
 	}
 }
 
+// The result of a call into another module, passed on to a function outside the
+// repository or to a builtin, stays an argument of the same function. A save
+// links the inner call first, and its target names no repository.
+func TestSaveKeepsArgumentsOfOutsideFunctions(t *testing.T) {
+	const use = "package use\n\nimport (\n\t\"strings\"\n\n\t\"example.org/names\"\n)\n\nfunc Use(id string) bool {\n\tif len(names.Of(id)) == 0 {\n\t\treturn false\n\t}\n\treturn strings.HasPrefix(names.Of(id), \"a\")\n}\n"
+	r := newLinkRepo(t, map[string]string{"go.mod": "module example.test/use\n\ngo 1.24\n", "use.go": use})
+	for _, added := range []string{"\nfunc Added() {}\n", ""} {
+		r.save(map[string]string{"use.go": use + added})
+		r.requireEdge("dep::example.org/names::Of -arg_of-> repo::stdlib::strings::HasPrefix")
+		r.requireEdge("dep::example.org/names::Of -arg_of-> repo::builtin::go::len")
+		r.requireFresh()
+	}
+}
+
 // The compiler pass confirms the links of an index and takes none back. A
 // type that embeds nothing cannot have the removed method; one that embeds
 // something may, so its confirmed link stays.
diff --git a/internal/resolver/go_builtins_attribution.go b/internal/resolver/go_builtins_attribution.go
index a33381f69..16246858a 100644
--- a/internal/resolver/go_builtins_attribution.go
+++ b/internal/resolver/go_builtins_attribution.go
@@ -240,7 +240,7 @@ func (r *Resolver) attributeGoBuiltinCandidates(candidates []*graph.Edge) {
 		if owner := enclosingFunctionForBinding(e.From); owner != "" {
 			ids[owner] = struct{}{}
 		}
-		if graph.DetachedEdgeSource(e.From) && e.FilePath != "" {
+		if sourceOutsideRepo(e.From) && e.FilePath != "" {
 			ids[e.FilePath] = struct{}{}
 		}
 	}
@@ -343,7 +343,7 @@ func (r *Resolver) attributeGoBuiltinIdentityCandidates(
 			if owner := enclosingFunctionForBinding(identity.From); owner != "" {
 				ids[owner] = struct{}{}
 			}
-			if graph.DetachedEdgeSource(identity.From) && identity.FilePath != "" {
+			if sourceOutsideRepo(identity.From) && identity.FilePath != "" {
 				ids[identity.FilePath] = struct{}{}
 			}
 		}
@@ -591,7 +591,7 @@ func tryAttributeGoBuiltin(e *graph.Edge, sourceNodes map[string]*graph.Node, ma
 	if boundarySource == nil {
 		boundarySource = sourceNodes[enclosingFunctionForBinding(e.From)]
 	}
-	if boundarySource == nil && graph.DetachedEdgeSource(e.From) {
+	if sourceOutsideRepo(e.From) && (boundarySource == nil || boundarySource.RepoPrefix == "") {
 		if file := sourceNodes[e.FilePath]; file != nil && file.Kind == graph.KindFile && file.FilePath == e.FilePath {
 			// A detached source spelling may name a different repository even
 			// when recorded at this site; never borrow that file's boundary.
@@ -633,6 +633,15 @@ func tryAttributeGoBuiltin(e *graph.Edge, sourceNodes map[string]*graph.Node, ma
 	return oldTo
 }
 
+// sourceOutsideRepo reports whether a source belongs to no repository by its
+// node: it is no node at all, or a function of another module, which a save can
+// have linked before the builtin its result is passed to. The file that records
+// the edge tells the repository then.
+func sourceOutsideRepo(from string) bool {
+	return graph.DetachedEdgeSource(from) || strings.HasPrefix(from, "dep::") || strings.HasPrefix(from, "ext::") ||
+		strings.HasPrefix(from, "external::") || strings.HasPrefix(from, externalCallPrefix)
+}
+
 // isGoBuiltinName reports whether name is in any of the three builtin
 // namespaces, without needing a repo prefix — the cheap pre-check
 // tryAttributeGoBuiltin runs before the (potentially graph-lookup-backed)
diff --git a/internal/resolver/go_modules.go b/internal/resolver/go_modules.go
index 0d87e3eda..4bcc78884 100644
--- a/internal/resolver/go_modules.go
+++ b/internal/resolver/go_modules.go
@@ -84,9 +84,7 @@ func (r *Resolver) pendingGoModuleExtern(e *graph.Edge) bool {
 		// would look like another repository's. A link put aside by mistake
 		// stays unresolved: its source moves on before the later pass, which
 		// looks for the old one.
-		if prefix := graph.RepoPrefixOfID(e.FilePath); r.goModules[prefix] != "" {
-			caller = prefix
-		}
+		caller = r.recordingRepo(e)
 	}
 	ownModule := r.goModules[caller]
 	longest := r.goModulePaths.longest(importPath)
@@ -99,6 +97,16 @@ func (r *Resolver) pendingGoModuleExtern(e *graph.Edge) bool {
 	return longest != ""
 }
 
+// recordingRepo is the repository of the Go module whose file e was read from.
+// It is all there is when e's source names none, as an argument does that is
+// the result of a call into another module.
+func (r *Resolver) recordingRepo(e *graph.Edge) string {
+	if prefix := graph.RepoPrefixOfID(e.FilePath); r.goModules[prefix] != "" {
+		return prefix
+	}
+	return ""
+}
+
 func (r *Resolver) externWorkspaceEligible(e *graph.Edge, candidate *graph.Node, importPath string) bool {
 	return crossWorkspaceEligible(r.crossWorkspaceLookup,
 		candidateWorkspaceID(r.cachedGetNode(e.From)), candidateWorkspaceID(candidate), importPath)
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index 2c723a581..c076fca0d 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -8528,15 +8528,18 @@ func detachedPendingAt(g graph.Store, paths []string, outByNode map[string][]*gr
 // `stdlib::…` stub while the call at the same site minted `repo::stdlib::…`,
 // so one symbol had two stub spellings, and which one a dataflow edge showed
 // depended on the order the whole index and the per-save path resolved the
-// site's edges in.
+// site's edges in. A save can move the source to a function of another module
+// first (`dep::…`, `ext::go:…`), which names no repository: the file does.
 func (r *Resolver) stubRepoPrefix(e *graph.Edge) string {
-	if repo := r.callerRepoPrefix(e); repo != "" {
+	if repo := r.callerRepoPrefix(e); repo != "" || e == nil {
 		return repo
 	}
-	if e == nil || r.cachedGetNode(e.From) != nil {
-		return ""
+	if r.cachedGetNode(e.From) == nil {
+		if repo := sourceSpellingRepoPrefix(e.From); repo != "" {
+			return repo
+		}
 	}
-	return sourceSpellingRepoPrefix(e.From)
+	return r.recordingRepo(e)
 }
 
 // sourceSpellingRepoPrefix is the repository prefix a non-node source id
PATCH_END
cat > "$work/outside.patch" <<'PATCH_END'
diff --git a/internal/indexer/member_links_test.go b/internal/indexer/member_links_test.go
index 6a3b82cbf..9ad00fba6 100644
--- a/internal/indexer/member_links_test.go
+++ b/internal/indexer/member_links_test.go
@@ -445,3 +445,19 @@ func TestWorktreeSaveKeepsTheLinksBetweenATypeAndItsMethods(t *testing.T) {
 		view.Close()
 	}
 }
+
+// A test keeps its links to the functions of another module when a save changes
+// a function it also calls. The calls themselves end at the package by then.
+func TestSaveKeepsTestLinksIntoOtherModules(t *testing.T) {
+	const lib = "package shapes\n\nfunc Size() int { return 1 }\n"
+	r := newLinkRepo(t, map[string]string{
+		"go.mod": "module example.test/shapes\n\ngo 1.24\n", "lib.go": lib,
+		"lib_test.go": "package shapes\n\nimport (\n\t\"testing\"\n\n\t\"example.org/check\"\n)\n\nfunc TestSize(t *testing.T) {\n\tcheck.Equal(t, 1, Size())\n\tcheck.True(t, Size() > 0)\n}\n",
+	})
+	for _, content := range []string{lib + "\nfunc Added() {}\n", lib} {
+		r.save(map[string]string{"lib.go": content})
+		r.requireEdge("repo/lib_test.go::TestSize -tests-> dep::example.org/check::Equal")
+		r.requireEdge("repo/lib_test.go::TestSize -tests-> dep::example.org/check::True")
+		r.requireFresh()
+	}
+}
diff --git a/internal/indexer/test_edges.go b/internal/indexer/test_edges.go
index 90cf9c4a5..63418ebf0 100644
--- a/internal/indexer/test_edges.go
+++ b/internal/indexer/test_edges.go
@@ -349,9 +349,10 @@ func markTestSymbolsAndEmitEdgesForFilesLocked(g graph.Store, changedFiles []str
 			if edge == nil || edge.Kind != graph.EdgeCalls {
 				continue
 			}
-			if _, seen := seenTargets[edge.To]; !seen {
-				seenTargets[edge.To] = struct{}{}
-				targetIDs = append(targetIDs, edge.To)
+			target := testedTarget(edge)
+			if _, seen := seenTargets[target]; !seen {
+				seenTargets[target] = struct{}{}
+				targetIDs = append(targetIDs, target)
 			}
 		}
 	}
@@ -364,20 +365,21 @@ func markTestSymbolsAndEmitEdgesForFilesLocked(g graph.Store, changedFiles []str
 	edges := make([]*graph.Edge, 0)
 	for _, source := range sourceIDs {
 		for _, edge := range sourceAdjacency[source] {
-			if edge == nil || edge.Kind != graph.EdgeCalls || isTestTarget(edge.To) {
+			if edge == nil || edge.Kind != graph.EdgeCalls {
 				continue
 			}
+			target := testedTarget(edge)
 			// Unresolved calls never clone — see emitTestEdgesAndPersistLocked.
-			if graph.IsUnresolvedTarget(edge.To) {
+			if isTestTarget(target) || graph.IsUnresolvedTarget(target) {
 				continue
 			}
-			key := edge.From + "\x00" + edge.To
+			key := edge.From + "\x00" + target
 			if seenEdges[key] {
 				continue
 			}
 			seenEdges[key] = true
 			edges = append(edges, &graph.Edge{
-				From: edge.From, To: edge.To, Kind: graph.EdgeTests,
+				From: edge.From, To: target, Kind: graph.EdgeTests,
 				FilePath: edge.FilePath, Line: edge.Line, Origin: graph.OriginASTInferred,
 			})
 		}
@@ -395,6 +397,16 @@ func markTestSymbolsAndEmitEdgesForFilesLocked(g graph.Store, changedFiles []str
 	return markedTests, len(edges), publishTestProjectionLocked(g, changedNodes, edges, localNodes)
 }
 
+// testedTarget is what a call of a test reaches. A Go call into another module
+// is moved to one node for the whole package after the test edges are made, and
+// keeps the function it named.
+func testedTarget(call *graph.Edge) string {
+	if target, _ := call.Meta["go_extern_target"].(string); target != "" {
+		return target
+	}
+	return call.To
+}
+
 func setTestMetadata(n *graph.Node, key string, value any) bool {
 	if n.Meta == nil {
 		n.Meta = map[string]any{}
@@ -818,7 +830,7 @@ func emitTestEdgesAndPersistLockedContext(ctx context.Context, g graph.Store, te
 	}
 	process := func(e *graph.Edge) {
 		if e != nil && e.Kind == graph.EdgeCalls {
-			processFields(e.From, e.To, e.FilePath, e.Line)
+			processFields(e.From, testedTarget(e), e.FilePath, e.Line)
 		}
 	}
 	if changedPrefixes == nil {
diff --git a/internal/indexer/test_edges_test.go b/internal/indexer/test_edges_test.go
index 1ffe6b746..417518163 100644
--- a/internal/indexer/test_edges_test.go
+++ b/internal/indexer/test_edges_test.go
@@ -8,6 +8,7 @@ import (
 	"path/filepath"
 	"testing"
 
+	"github.com/stretchr/testify/require"
 	"go.uber.org/zap"
 
 	"github.com/zzet/gortex/internal/graph"
@@ -408,6 +409,30 @@ func TestMarkTestSymbolsAndEmitEdgesScoped_SkipsUnresolvedCallTargets(t *testing
 	}
 }
 
+// A Go call into another module ends at one node for the whole package once it
+// is indexed. The test edge still names the function, for a changed repository
+// and for a changed file.
+func TestMarkTestSymbolsAndEmitEdgesScoped_NamesFunctionsOfOtherModules(t *testing.T) {
+	for _, files := range [][]string{nil, {"repo/foo_test.go"}} {
+		g := graph.New()
+		g.AddNode(&graph.Node{ID: "repo/foo_test.go", Kind: graph.KindFile, Name: "foo_test.go", FilePath: "repo/foo_test.go", RepoPrefix: "repo", Language: "go"})
+		g.AddNode(&graph.Node{ID: "repo/foo_test.go::TestFoo", Kind: graph.KindFunction, Name: "TestFoo", FilePath: "repo/foo_test.go", RepoPrefix: "repo", Language: "go"})
+		want := []string{"dep::example.org/check::Equal", "dep::example.org/check::True"}
+		for i, function := range want {
+			g.AddEdge(&graph.Edge{From: "repo/foo_test.go::TestFoo", To: "external-call::dep::example.org/check", Kind: graph.EdgeCalls,
+				FilePath: "repo/foo_test.go", Line: 10 + i, Meta: map[string]any{"go_extern_target": function}})
+		}
+		markTestSymbolsAndEmitEdgesScoped(g, map[string]bool{"repo": true}, files...)
+		var got []string
+		for _, e := range g.GetOutEdges("repo/foo_test.go::TestFoo") {
+			if e.Kind == graph.EdgeTests {
+				got = append(got, e.To)
+			}
+		}
+		require.ElementsMatch(t, want, got, "changed files: %v", files)
+	}
+}
+
 // The rebind sibling of the declaration-only test below: the subject moved
 // to another file, the caller file itself never changed, and a stale
 // projection to the old location is still on the books. The plan names only
PATCH_END
cat > "$work/names.patch" <<'PATCH_END'
diff --git a/internal/indexer/incremental_batch.go b/internal/indexer/incremental_batch.go
index 483ac681e..7ae5aedf0 100644
--- a/internal/indexer/incremental_batch.go
+++ b/internal/indexer/incremental_batch.go
@@ -1796,9 +1796,9 @@ func parkMarkdownPathLinks(edges []*graph.Edge, fileID string, evicted map[strin
 // restubStubForEdge returns the stub an edge into node is parked on, and
 // whether the stub carries another name than node.
 //
-// A Go call to a method and any read or write of a field keep the member form
-// a parse gives them. Parked as a plain call, a guess at an unrelated method
-// would be reported as certain, and a plain name is never looked up among the
+// A Go call, launch, write or value of a method and any read or write of a field
+// keep the member form a parse gives them. Under the bare name the first would
+// never bind to a method again, and a bare name is never looked up among the
 // fields.
 func restubStubForEdge(edge *graph.Edge, node *graph.Node, defaultStub string) (string, bool) {
 	if edge != nil && edge.Meta != nil {
@@ -1806,13 +1806,18 @@ func restubStubForEdge(edge *graph.Edge, node *graph.Node, defaultStub string) (
 			return graph.UnresolvedMarker + local, local != node.Name
 		}
 	}
+	member := false
 	if edge != nil {
-		call := edge.Kind == graph.EdgeCalls && node.Kind == graph.KindMethod && strings.HasSuffix(edge.FilePath, ".go")
-		access := (edge.Kind == graph.EdgeReads || edge.Kind == graph.EdgeWrites) && node.Kind == graph.KindField
-		if call || access {
-			return graph.UnresolvedMarker + "*." + node.Name, false
+		switch node.Kind {
+		case graph.KindMethod:
+			member = strings.HasSuffix(edge.FilePath, ".go") && slices.Contains([]graph.EdgeKind{graph.EdgeCalls, graph.EdgeSpawns, graph.EdgeWrites, graph.EdgeReferences}, edge.Kind)
+		case graph.KindField:
+			member = edge.Kind == graph.EdgeReads || edge.Kind == graph.EdgeWrites
 		}
 	}
+	if member {
+		return graph.UnresolvedMarker + "*." + node.Name, false
+	}
 	return defaultStub, false
 }
 
diff --git a/internal/indexer/save_ambiguous_call_test.go b/internal/indexer/save_ambiguous_call_test.go
index ef2624384..283572a73 100644
--- a/internal/indexer/save_ambiguous_call_test.go
+++ b/internal/indexer/save_ambiguous_call_test.go
@@ -5,6 +5,7 @@ package indexer
 import (
 	"context"
 	"fmt"
+	"maps"
 	"path/filepath"
 	"slices"
 	"strings"
@@ -245,3 +246,79 @@ func TestSaveKeepsCallsAcrossFolders(t *testing.T) {
 		})
 	}
 }
+
+// A bare Go name never means a method, nor a function of another package that is
+// not imported with a dot, whatever carries it: not in a whole index, nor after
+// saves of the caller, of the methods, or of a file that adds or takes away
+// some. `append` stays the builtin, for the call and for the values passed to it.
+func TestSavesKeepBareNamesInTheirPackage(t *testing.T) {
+	const use = "package use\n\nfunc Use(ids []int, id int) []int {\n\tids = append(ids, id)\n\tcount := len(ids)\n\tflush, Show := func(n int) {}, func(n int) {}\n\tflush(count)\n\tShow(count)\n\tshow(count)\n\treturn ids\n}\n\nfunc show(n int) {}\n"
+	methods := func(pkg, typ string) string {
+		text := "package " + pkg + "\n\ntype " + typ + " struct{}\n"
+		for _, method := range []string{"append(ids []int, id int)", "len(ids []int)", "count()", "flush(n int)"} {
+			text += "\nfunc (" + typ + ") " + method + " {}\n"
+		}
+		return text
+	}
+	const own = "\ntype own struct{}\n\nfunc (own) append(ids []int, id int) {}\n\nfunc (own) len(ids []int) {}\n"
+	const functions = "\nfunc append(ids []int, id int) {}\n\nfunc count() {}\n\nfunc flush(n int) {}\n\nfunc Show(n int) {}\n"
+	r := newLinkRepo(t, map[string]string{
+		"go.mod": "module example.test/app\n\ngo 1.24\n", "use/use.go": use,
+		"use/near.go": methods("use", "near"), "store/store.go": methods("store", "Far") + functions,
+		"dot/dot.go": "package dot\n\nimport . \"example.test/app/store\"\n\nfunc Use(count int) {\n\tShow(count)\n}\n",
+	})
+	for _, saved := range []map[string]string{
+		nil,
+		{"use/use.go": use + own},
+		{"use/near.go": methods("use", "near") + "\nfunc (near) more() {}\n"},
+		{"store/store.go": methods("store", "Far") + functions + "\nfunc (Far) more() {}\n"},
+		{"use/more.go": methods("use", "other")},
+		{"use/use.go": use, "use/near.go": ""},
+	} {
+		if saved != nil {
+			r.save(saved)
+		}
+		for _, e := range r.store.AllEdges() {
+			target, _, _ := strings.Cut(e.To, "#param:")
+			if n := r.store.GetNode(target); e.FilePath == "repo/use/use.go" && e.Line <= strings.Count(use, "\n") && n != nil &&
+				(n.Kind == graph.KindMethod || n.FilePath == "repo/store/store.go") {
+				t.Errorf("after saving %v, line %d: %s -%s-> %s", slices.Sorted(maps.Keys(saved)), e.Line, e.From, e.Kind, e.To)
+			}
+		}
+		r.requireEdge("repo/use/use.go::Use -calls-> repo::builtin::go::append")
+		r.requireEdge("repo/use/use.go::Use#param:id -arg_of-> repo::builtin::go::append")
+		r.requireEdge("repo/use/use.go::Use -calls-> repo/use/use.go::show")
+		r.requireEdge("repo/dot/dot.go::Use -calls-> repo/store/store.go::Show")
+		r.requireEdge("repo/dot/dot.go::Use#param:count -arg_of-> repo/store/store.go::Show#param:n")
+		r.requireFresh()
+	}
+}
+
+// The launch of a method, and the write of a member that has its name, follow
+// the method into another file as in a whole index.
+func TestSaveMovesTheLaunchOfAMethod(t *testing.T) {
+	const fill = "package shapes\n\nfunc (b *Box) Fill() {}\n"
+	r := newLinkRepo(t, map[string]string{
+		"go.mod": "module example.test/shapes\n\ngo 1.24\n", "box.go": linkType, "fill.go": fill,
+		"use.go": "package shapes\n\nfunc Use(b *Box, v *Other) {\n\tgo b.Fill()\n\tv.Fill = nil\n}\n",
+	})
+	r.requireEdge("repo/use.go::Use -spawns-> repo/fill.go::Box.Fill")
+	r.save(map[string]string{"fill.go": linkOther, "moved.go": fill})
+	r.requireEdge("repo/use.go::Use -spawns-> repo/moved.go::Box.Fill")
+	r.requireFresh()
+}
+
+// A method passed as a value follows the method into another file, though a
+// second type has a method of that name.
+func TestSaveMovesTheValueOfAMethod(t *testing.T) {
+	const fill = "package shapes\n\nfunc (b *Box) Fill() {}\n"
+	r := newLinkRepo(t, map[string]string{
+		"go.mod": "module example.test/shapes\n\ngo 1.24\n", "box.go": linkType, "fill.go": fill,
+		"a.go":   "package shapes\n\ntype Pot struct{}\n\nfunc (p *Pot) Fill() {}\n",
+		"use.go": "package shapes\n\ntype task struct{ run func() }\n\nfunc Use(b *Box) {\n\t_ = task{run: b.Fill}\n}\n",
+	})
+	r.requireEdge("repo/use.go::Use -references-> repo/fill.go::Box.Fill")
+	r.save(map[string]string{"fill.go": linkOther, "moved.go": fill})
+	r.requireEdge("repo/use.go::Use -references-> repo/moved.go::Box.Fill")
+	r.requireFresh()
+}
diff --git a/internal/resolver/cross_pkg_call_guard_test.go b/internal/resolver/cross_pkg_call_guard_test.go
index f77ef826e..5cbff979b 100644
--- a/internal/resolver/cross_pkg_call_guard_test.go
+++ b/internal/resolver/cross_pkg_call_guard_test.go
@@ -259,7 +259,7 @@ func TestCrossPackageGuard_RevertsUnreachableNameMatch(t *testing.T) {
 		// importedDir, when non-empty, adds an EdgeImports from the
 		// caller file to that directory.
 		importedDir string
-		// targetDir is the directory the only `helper` candidate lives in.
+		// targetDir is the directory the only `Helper` candidate lives in.
 		targetDir string
 		// wantResolved is the expected resolved To (empty → must stay
 		// unresolved).
@@ -268,13 +268,13 @@ func TestCrossPackageGuard_RevertsUnreachableNameMatch(t *testing.T) {
 		{
 			name:         "same-package candidate is kept",
 			targetDir:    "pkgA",
-			wantResolved: "pkgA/b.go::helper",
+			wantResolved: "pkgA/b.go::Helper",
 		},
 		{
 			name:         "imported-package candidate is kept",
 			importedDir:  "pkgB",
 			targetDir:    "pkgB",
-			wantResolved: "pkgB/b.go::helper",
+			wantResolved: "pkgB/b.go::Helper",
 		},
 		{
 			name:         "un-imported-package candidate is reverted",
@@ -290,11 +290,11 @@ func TestCrossPackageGuard_RevertsUnreachableNameMatch(t *testing.T) {
 			g.AddNode(&graph.Node{ID: "pkgA/a.go", Kind: graph.KindFile, FilePath: "pkgA/a.go", Language: "go", RepoPrefix: "r"})
 			g.AddNode(&graph.Node{ID: "pkgA/a.go::Caller", Kind: graph.KindFunction, Name: "Caller", FilePath: "pkgA/a.go", Language: "go", RepoPrefix: "r"})
 
-			// The only `helper` candidate lives in targetDir.
+			// The only `Helper` candidate lives in targetDir.
 			targetFile := tc.targetDir + "/b.go"
-			targetID := targetFile + "::helper"
+			targetID := targetFile + "::Helper"
 			g.AddNode(&graph.Node{ID: targetFile, Kind: graph.KindFile, FilePath: targetFile, Language: "go", RepoPrefix: "r"})
-			g.AddNode(&graph.Node{ID: targetID, Kind: graph.KindFunction, Name: "helper", FilePath: targetFile, Language: "go", RepoPrefix: "r"})
+			g.AddNode(&graph.Node{ID: targetID, Kind: graph.KindFunction, Name: "Helper", FilePath: targetFile, Language: "go", RepoPrefix: "r"})
 
 			// A decoy file in the imported package so the import resolves
 			// to a real directory even when the candidate lives elsewhere.
@@ -310,7 +310,7 @@ func TestCrossPackageGuard_RevertsUnreachableNameMatch(t *testing.T) {
 			}
 
 			call := &graph.Edge{
-				From: "pkgA/a.go::Caller", To: "unresolved::helper",
+				From: "pkgA/a.go::Caller", To: "unresolved::Helper",
 				Kind: graph.EdgeCalls, FilePath: "pkgA/a.go", Line: 5,
 			}
 			g.AddEdge(call)
@@ -326,8 +326,8 @@ func TestCrossPackageGuard_RevertsUnreachableNameMatch(t *testing.T) {
 			}
 
 			if tc.wantResolved == "" {
-				if call.To != "unresolved::helper" {
-					t.Errorf("guard should have reverted the edge; To = %q, want unresolved::helper", call.To)
+				if call.To != "unresolved::Helper" {
+					t.Errorf("guard should have reverted the edge; To = %q, want unresolved::Helper", call.To)
 				}
 				// A reverted edge must carry no resolution provenance.
 				if call.Origin != "" {
diff --git a/internal/resolver/cross_repo.go b/internal/resolver/cross_repo.go
index 32697b7c7..ece3578a0 100644
--- a/internal/resolver/cross_repo.go
+++ b/internal/resolver/cross_repo.go
@@ -2500,15 +2500,15 @@ func (cr *CrossRepoResolver) resolveFunctionCall(e *graph.Edge, funcName string,
 			stats.Unresolved++
 			return
 		}
-		if packageReachable(c) {
+		if packageReachable(c) && bareGoNameMeans(e, funcName, c) {
 			e.To = c.ID
 			stats.Resolved++
 			return
 		}
 	}
 
-	// 2. Cross-repo fallback: first function/method match that clears
-	// BOTH evidence gates —
+	// 2. Cross-repo fallback: first function/method match (for a bare Go name
+	// only what it can mean) that clears BOTH evidence gates —
 	//   (a) import-reachability: the caller's file must actually import
 	//       the candidate's repo. Without this, a bare name like `len`
 	//       or `String` resolves to whichever repo sorts first.
@@ -2516,7 +2516,7 @@ func (cr *CrossRepoResolver) resolveFunctionCall(e *graph.Edge, funcName string,
 	//       cross-workspace requires a declared cross_workspace_deps
 	//       entry covering the workspace pair.
 	for _, c := range candidates {
-		if c.Kind != graph.KindFunction && c.Kind != graph.KindMethod {
+		if c.Kind != graph.KindFunction && c.Kind != graph.KindMethod || !bareGoNameMeans(e, funcName, c) {
 			continue
 		}
 		if packageReachable != nil && !packageReachable(c) {
diff --git a/internal/resolver/cross_repo_name_kinds_test.go b/internal/resolver/cross_repo_name_kinds_test.go
index 8ae4232fc..fe0da84cc 100644
--- a/internal/resolver/cross_repo_name_kinds_test.go
+++ b/internal/resolver/cross_repo_name_kinds_test.go
@@ -59,11 +59,11 @@ func crossRepoNameKindsFixture(t *testing.T, g graph.Store) {
 		{ID: "app/b.go", Kind: graph.KindFile, Name: "b.go", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "lib/names/n.go", Kind: graph.KindFile, Name: "n.go", FilePath: "lib/names/n.go", RepoPrefix: "lib", Language: "go"},
 		{ID: "lib/names/n.go::T.Close", Kind: graph.KindMethod, Name: "Close", FilePath: "lib/names/n.go", RepoPrefix: "lib", Language: "go"},
-		{ID: "lib/names/n.go::helper", Kind: graph.KindFunction, Name: "helper", FilePath: "lib/names/n.go", RepoPrefix: "lib", Language: "go"},
+		{ID: "lib/names/n.go::Helper", Kind: graph.KindFunction, Name: "Helper", FilePath: "lib/names/n.go", RepoPrefix: "lib", Language: "go"},
 		{ID: "app/b.go::Wrap#param:Close", Kind: graph.KindParam, Name: "Close", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
-		{ID: "app/b.go::Wrap#local:helper", Kind: graph.KindLocal, Name: "helper", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
+		{ID: "app/b.go::Wrap#local:Helper", Kind: graph.KindLocal, Name: "Helper", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/b.go::Wrap#local:Info", Kind: graph.KindLocal, Name: "Info", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
-		{ID: "app/b.go::T.helper", Kind: graph.KindField, Name: "helper", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
+		{ID: "app/b.go::T.Helper", Kind: graph.KindField, Name: "Helper", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/b.go::import::Close", Kind: graph.KindImport, Name: "Close", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/b.go::T.ok", Kind: graph.KindField, Name: "ok", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "ext::go:example.org/log::Logger.Info", Kind: graph.KindMethod, Name: "Info", Language: "go"},
@@ -75,13 +75,13 @@ func crossRepoNameKindsFixture(t *testing.T, g graph.Store) {
 		{ID: "app/b.go::T.Reader", Kind: graph.KindField, Name: "Reader", FilePath: "app/b.go", RepoPrefix: "app", Language: "go"},
 	}, []*graph.Edge{
 		{From: "app/a.go", To: "lib/names/n.go", Kind: graph.EdgeImports, FilePath: "app/a.go", Line: 1},
-		{From: "app/a.go::Run", To: "unresolved::helper", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 3},
+		{From: "app/a.go::Run", To: "unresolved::Helper", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 3},
 		{From: "app/a.go::Run", To: "unresolved::*.Close", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 4},
 		{From: "app/a.go::Run", To: "unresolved::err", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 5},
 		{From: "app/a.go::Run", To: "unresolved::*.ok", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 6},
 		{From: "app/a.go::Run#param:err", To: "unresolved::*.Info", Kind: graph.EdgeArgOf, FilePath: "app/a.go", Line: 7},
 		{From: "app/a.go::Run#local:ok", To: "unresolved::*.err", Kind: graph.EdgeValueFlow, FilePath: "app/a.go", Line: 8},
-		{From: "app/a.go::Run", To: "unresolved::extern::example.org/lib::helper", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 9},
+		{From: "app/a.go::Run", To: "unresolved::extern::example.org/lib::Helper", Kind: graph.EdgeCalls, FilePath: "app/a.go", Line: 9},
 		{From: "app/a.go::Run", To: "unresolved::extern::example.org/app/sub::Widget", Kind: graph.EdgeReferences, FilePath: "app/a.go", Line: 10},
 		{From: "app/a.go::Run", To: "unresolved::extern::example.org/lib/api::Reader", Kind: graph.EdgeReferences, FilePath: "app/a.go", Line: 11},
 	})
@@ -164,7 +164,7 @@ func TestCrossRepoNameLookupSkipsNonCandidateKindsWithSameEdges(t *testing.T) {
 	require.Equal(t, wantStats.CrossRepoEdges, gotStats.CrossRepoEdges)
 	// Each kind a consumer accepts is bound through the pass.
 	for _, row := range []string{
-		"app/a.go::Run -calls-> lib/names/n.go::helper @3 cross=true ",     // function
+		"app/a.go::Run -calls-> lib/names/n.go::Helper @3 cross=true ",     // function
 		"app/a.go::Run -calls-> lib/names/n.go::T.Close @4 cross=true ",    // method
 		"app/a.go::Run -references-> app/sub/t.go::Widget @10 ",            // type
 		"app/a.go::Run -references-> lib/api/i.go::Reader @11 cross=true ", // interface
@@ -189,7 +189,7 @@ func TestFindNodesByNamesExcludingKindsMatchesFilteredRead(t *testing.T) {
 	crossRepoNameKindsFixture(t, base)
 	crossRepoNameKindsFixture(t, mem)
 
-	names := []string{"helper", "Close", "err", "ok", "Info", "absent"}
+	names := []string{"Helper", "Close", "err", "ok", "Info", "absent"}
 	exclude := crossRepoNonCandidateKinds
 	ids := func(hits map[string][]*graph.Node) map[string][]string {
 		out := make(map[string][]string, len(hits))
@@ -201,7 +201,7 @@ func TestFindNodesByNamesExcludingKindsMatchesFilteredRead(t *testing.T) {
 		return out
 	}
 	want := map[string][]string{
-		"helper": {"lib/names/n.go::helper"},
+		"Helper": {"lib/names/n.go::Helper"},
 		"Close":  {"lib/names/n.go::T.Close"},
 		"Info":   {"ext::go:example.org/log::Logger.Info"},
 	}
diff --git a/internal/resolver/dataflow_callee_bind.go b/internal/resolver/dataflow_callee_bind.go
index b14dd24da..7098ae9ef 100644
--- a/internal/resolver/dataflow_callee_bind.go
+++ b/internal/resolver/dataflow_callee_bind.go
@@ -1,6 +1,7 @@
 package resolver
 
 import (
+	"slices"
 	"sort"
 	"strconv"
 	"strings"
@@ -25,11 +26,13 @@ import (
 // This pass closes that gap cheaply and without touching the hot per-edge
 // resolver, via three call-site-local / index lookups (O(1) per edge):
 //
-//   - bare `unresolved::<name>` callee → the sole SAME-FILE function/method of
-//     that name, else the sole SAME-PACKAGE function (Go package function names
-//     are unique, so a same-dir function match is unambiguous). Matched by
-//     FilePath / dir equality, so no repo-prefix logic — identical behaviour in
-//     bare and prefixed graphs.
+//   - bare `unresolved::<name>` callee → the sole SAME-FILE function of that
+//     name, else the sole SAME-PACKAGE function (Go package function names are
+//     unique, so a same-dir function match is unambiguous), else the function
+//     the call at the SAME site was bound to, through a dot import. Never a
+//     method, which a bare Go name cannot mean. Matched by FilePath / dir
+//     equality, so no repo-prefix logic — identical behaviour in bare and
+//     prefixed graphs.
 //   - `unresolved::*.<method>` callee → the method the call resolver already
 //     bound for a `calls` / `references` edge at the SAME call site (file+line),
 //     reusing the receiver-type work resolveMethodCall already did there.
@@ -60,14 +63,12 @@ func (r *Resolver) bindDataflowCalleeRefs() {
 
 func (r *Resolver) buildCalleeIndex() *calleeIndex {
 	idx := newCalleeIndex()
-	for node := range graph.CallableBindingNodesSeq(r.graph, graph.KindFunction, graph.KindMethod) {
+	for node := range graph.CallableBindingNodesSeq(r.graph, graph.KindFunction) {
 		if node.Name == "" || node.FilePath == "" {
 			continue
 		}
 		indexName(idx.byFile, node.FilePath, node.Name, node.ID)
-		if node.Kind == graph.KindFunction {
-			indexName(idx.byDir, filePathDir(node.FilePath), node.Name, node.ID)
-		}
+		indexName(idx.byDir, filePathDir(node.FilePath), node.Name, node.ID)
 	}
 	return idx
 }
@@ -99,10 +100,7 @@ func (r *Resolver) bindDataflowCalleeRefsFromCensus(census *postBareAttributionC
 func (r *Resolver) bindDataflowCalleeRefsForFile(filePath string) {
 	idx := newCalleeIndex()
 	for _, n := range r.incrementalFileNodes(filePath) {
-		if n == nil || n.Name == "" || n.FilePath == "" {
-			continue
-		}
-		if n.Kind == graph.KindFunction || n.Kind == graph.KindMethod {
+		if n != nil && n.Kind == graph.KindFunction && n.Name != "" && n.FilePath != "" {
 			indexName(idx.byFile, n.FilePath, n.Name, n.ID)
 		}
 	}
@@ -186,7 +184,7 @@ func dataflowPackageCalleeNames(edges []*graph.Edge, idx *calleeIndex) []string
 
 // calleeIndex holds the per-pass lookup tables bindDataflowCallee* uses.
 type calleeIndex struct {
-	byFile map[string]map[string][]string // file -> name -> func/method ids
+	byFile map[string]map[string][]string // file -> name -> function ids
 	byDir  map[string]map[string][]string // dir  -> name -> function ids
 	bySite map[string][]string            // "<file>\x00<line>" -> resolved callee ids
 }
@@ -240,7 +238,7 @@ func bindDataflowCalleeEdge(e *graph.Edge, idx *calleeIndex) string {
 		if method == "" || strings.ContainsAny(method, ".*:#") {
 			return ""
 		}
-		chosen = uniqueSiteCallee(idx.bySite[siteKey(e.FilePath, e.Line)], method)
+		chosen = uniqueSiteCallee(idx.bySite[siteKey(e.FilePath, e.Line)], "."+method, "::"+method)
 	case name == "" || strings.ContainsAny(name, ".*:#"):
 		// Qualified (a::b), extern, or per-binding (#...) shape — owned by
 		// other passes.
@@ -252,6 +250,8 @@ func bindDataflowCalleeEdge(e *graph.Edge, idx *calleeIndex) string {
 		} else if len(ids) == 0 {
 			if ids := idx.byDir[filePathDir(e.FilePath)][name]; len(ids) == 1 {
 				chosen = ids[0]
+			} else if len(ids) == 0 && isExportedGoName(name) {
+				chosen = uniqueSiteCallee(idx.bySite[siteKey(e.FilePath, e.Line)], "::"+name)
 			}
 		}
 	}
@@ -281,12 +281,12 @@ func dataflowCalleeTargetShape(to string) bool {
 }
 
 // uniqueSiteCallee returns the sole resolved callee at a call site whose id
-// names the given method (its id ends with ".<method>" or "::<method>"), or ""
-// when there is no match or more than one.
-func uniqueSiteCallee(callees []string, method string) string {
+// ends in one of the given names, or "" when there is no match or more than
+// one.
+func uniqueSiteCallee(callees []string, names ...string) string {
 	var chosen string
 	for _, id := range callees {
-		if strings.HasSuffix(id, "."+method) || strings.HasSuffix(id, "::"+method) {
+		if slices.ContainsFunc(names, func(name string) bool { return strings.HasSuffix(id, name) }) {
 			if chosen != "" && chosen != id {
 				return ""
 			}
diff --git a/internal/resolver/go_bare_name_kinds_test.go b/internal/resolver/go_bare_name_kinds_test.go
index 9fb686fc1..0fb7e3af1 100644
--- a/internal/resolver/go_bare_name_kinds_test.go
+++ b/internal/resolver/go_bare_name_kinds_test.go
@@ -91,7 +91,7 @@ func goBareNameKindsFixture(t *testing.T, g graph.Store) {
 		{ID: "app/d/a.go::Run", Kind: graph.KindFunction, Name: "Run", FilePath: "app/d/a.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/e/b.go", Kind: graph.KindFile, Name: "b.go", FilePath: "app/e/b.go", RepoPrefix: "app", Language: "go"},
 		// The bound declarations.
-		{ID: "app/e/b.go::helper", Kind: graph.KindFunction, Name: "helper", FilePath: "app/e/b.go", RepoPrefix: "app", Language: "go"},
+		{ID: "app/d/c.go::helper", Kind: graph.KindFunction, Name: "helper", FilePath: "app/d/c.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/d/c.go::T.Do", Kind: graph.KindMethod, Name: "Do", FilePath: "app/d/c.go", RepoPrefix: "app", Language: "go", Meta: map[string]any{"receiver": "T"}},
 		{ID: "app/e/b.go::Widget", Kind: graph.KindType, Name: "Widget", FilePath: "app/e/b.go", RepoPrefix: "app", Language: "go"},
 		{ID: "app/e/b.go::Reader", Kind: graph.KindInterface, Name: "Reader", FilePath: "app/e/b.go", RepoPrefix: "app", Language: "go"},
@@ -183,8 +183,7 @@ func TestGoBareNameLookupSkipsIgnoredKindsWithSameEdges(t *testing.T) {
 	}
 	// Each kind a Go bare-name tier accepts is bound through the read.
 	for _, row := range []string{
-		"app/d/a.go::Run -arg_of-> app/e/b.go::helper ",     // function
-		"app/d/a.go::Run -calls-> app/d/c.go::T.Do ",        // method
+		"app/d/a.go::Run -arg_of-> app/d/c.go::helper ",     // function
 		"app/d/a.go::Run -typed_as-> app/e/b.go::Widget ",   // type
 		"app/d/a.go::Run -implements-> app/e/b.go::Reader ", // interface
 	} {
@@ -204,6 +203,10 @@ func TestGoBareNameLookupSkipsIgnoredKindsWithSameEdges(t *testing.T) {
 	for _, kind := range countedIgnoredKinds {
 		require.Positive(t, unfiltered.ignoredRows[kind], "the unfiltered read returned no %s rows", kind)
 	}
+	// A bare name means none of the methods it reads.
+	for _, kind := range []graph.EdgeKind{graph.EdgeCalls, graph.EdgeArgOf, graph.EdgeReferences, graph.EdgeInstantiates} {
+		require.True(t, has("app/d/a.go::Run -"+string(kind)+"-> unresolved::Do "), "a bare name took a method as %s", kind)
+	}
 	require.Zero(t, unfiltered.bareScopes)
 	require.Positive(t, filtered.bareScopes)
 	require.Empty(t, filtered.ignoredRows, "the Go bare names' read returned ignored kinds")
diff --git a/internal/resolver/go_bare_name_method_test.go b/internal/resolver/go_bare_name_method_test.go
new file mode 100644
index 000000000..bdf798648
--- /dev/null
+++ b/internal/resolver/go_bare_name_method_test.go
@@ -0,0 +1,110 @@
+package resolver
+
+import (
+	"strings"
+	"testing"
+
+	"github.com/stretchr/testify/require"
+
+	"github.com/zzet/gortex/internal/graph"
+	"github.com/zzet/gortex/internal/parser/languages"
+)
+
+// A bare Go name never means a method, whether the method is in the same file,
+// the same package or another one, nor a function of another package: `append`
+// and `len` are the builtins, for the call and for the values passed to it,
+// `count` and `flush` are the caller's own variables, and `any` is a type.
+func TestGoBareNameMeansAFunctionOfItsPackage(t *testing.T) {
+	const (
+		use = "package use\n\n" +
+			"func Use(ids []int, id int) []int {\n" +
+			"\tids = append(ids, id)\n" +
+			"\tcount := len(ids)\n" +
+			"\tflush := func(n int) { show(n) }\n" +
+			"\tflush(count)\n" +
+			"\tshow(count)\n" +
+			"\tvar last any\n" +
+			"\t_ = last\n" +
+			"\treturn ids\n" +
+			"}\n\n" +
+			"func show(n int) {}\n"
+		methods = "\ntype spool struct{}\n\n" +
+			"func (spool) append(ids []int, id int) {}\n\n" +
+			"func (spool) len(ids []int) {}\n\n" +
+			"func (spool) count() {}\n\n" +
+			"func (spool) flush(n int) {}\n\n" +
+			"func (spool) any() {}\n"
+	)
+	for name, files := range map[string]map[string]string{
+		"same file":     {"use/use.go": use + methods},
+		"same package":  {"use/use.go": use, "use/spool.go": "package use\n" + methods},
+		"other package": {"use/use.go": use, "spool/spool.go": "package spool\n" + methods},
+		"functions of another package": {"use/use.go": use, "spool/spool.go": "package spool\n" +
+			strings.ReplaceAll(methods, "func (spool) ", "func ") + "\nfunc show(n int) {}\n"},
+	} {
+		t.Run(name, func(t *testing.T) {
+			g := graph.New()
+			for path, text := range files {
+				result, err := languages.NewGoExtractor().Extract(path, []byte(text))
+				require.NoError(t, err)
+				g.AddBatch(result.Nodes, result.Edges)
+			}
+			New(g).ResolveAll()
+
+			calls, passed, types := map[int]string{}, 0, 0
+			for _, e := range g.AllEdges() {
+				if e.FilePath != "use/use.go" || e.Line < 4 || e.Line > 11 {
+					continue
+				}
+				target, _, _ := strings.Cut(e.To, "#param:")
+				if n := g.GetNode(target); n != nil && (n.Kind == graph.KindMethod || strings.HasPrefix(n.FilePath, "spool/")) {
+					t.Errorf("line %d: %s -%s-> %s", e.Line, e.From, e.Kind, e.To)
+				}
+				switch {
+				case e.Kind == graph.EdgeCalls && e.From == "use/use.go::Use":
+					calls[e.Line] = e.To
+				case e.Kind == graph.EdgeArgOf && e.Line == 4:
+					passed++
+					require.Equal(t, "builtin::go::append", e.To, "value passed by %s", e.From)
+				case e.Kind == graph.EdgeReferences && e.Line == 9:
+					types++
+				}
+			}
+			require.NotZero(t, passed)
+			require.NotZero(t, types)
+			require.Equal(t, "builtin::go::append", calls[4])
+			require.Equal(t, "builtin::go::len", calls[5])
+			require.Equal(t, "unresolved::flush", calls[7])
+			require.Equal(t, "use/use.go::show", calls[8])
+		})
+	}
+}
+
+// The cross-repository pass binds a bare Go name to a function of an imported
+// repository (a dot import), but to no method, neither there nor in the
+// caller's own package when the package guard took the call back.
+func TestCrossRepoGoBareNameTakesNoMethod(t *testing.T) {
+	g := graph.New()
+	g.AddBatch([]*graph.Node{
+		{ID: "app/use.go", Kind: graph.KindFile, Name: "use.go", FilePath: "app/use.go", RepoPrefix: "app", Language: "go"},
+		{ID: "app/use.go::Use", Kind: graph.KindFunction, Name: "Use", FilePath: "app/use.go", RepoPrefix: "app", Language: "go"},
+		{ID: "app/spool.go::spool.wait", Kind: graph.KindMethod, Name: "wait", FilePath: "app/spool.go", RepoPrefix: "app", Language: "go"},
+		{ID: "lib/spool.go", Kind: graph.KindFile, Name: "spool.go", FilePath: "lib/spool.go", RepoPrefix: "lib", Language: "go"},
+		{ID: "lib/spool.go::Spool.flush", Kind: graph.KindMethod, Name: "flush", FilePath: "lib/spool.go", RepoPrefix: "lib", Language: "go"},
+		{ID: "lib/spool.go::Drain", Kind: graph.KindFunction, Name: "Drain", FilePath: "lib/spool.go", RepoPrefix: "lib", Language: "go"},
+	}, []*graph.Edge{
+		{From: "app/use.go", To: "lib/spool.go", Kind: graph.EdgeImports, FilePath: "app/use.go", Line: 1},
+		{From: "app/use.go::Use", To: "unresolved::Drain", Kind: graph.EdgeCalls, FilePath: "app/use.go", Line: 4},
+		{From: "app/use.go::Use", To: "unresolved::flush", Kind: graph.EdgeCalls, FilePath: "app/use.go", Line: 5},
+		{From: "app/use.go::Use", To: "unresolved::wait", Kind: graph.EdgeCalls, FilePath: "app/use.go", Line: 6, Meta: map[string]any{"guard_reverted": true}},
+	})
+	NewCrossRepo(g).ResolveAll()
+
+	got := map[int]string{}
+	for _, e := range g.GetOutEdges("app/use.go::Use") {
+		if e.Kind == graph.EdgeCalls {
+			got[e.Line] = e.To
+		}
+	}
+	require.Equal(t, map[int]string{4: "lib/spool.go::Drain", 5: "unresolved::flush", 6: "unresolved::wait"}, got)
+}
diff --git a/internal/resolver/reindex_write_refused_test.go b/internal/resolver/reindex_write_refused_test.go
index 817ff1b98..6a7cd7065 100644
--- a/internal/resolver/reindex_write_refused_test.go
+++ b/internal/resolver/reindex_write_refused_test.go
@@ -1125,12 +1125,12 @@ func TestIncrementalGuardRevertRetryBindsShadowedLocalBeforeGoBuiltins(t *testin
 		{ID: "a/shadow.go::F", Kind: graph.KindFunction, Name: "F", FilePath: "a/shadow.go", Language: "go", StartLine: 1},
 		{ID: "a/shadow.go::F#local:min", Kind: graph.KindLocal, Name: "min", FilePath: "a/shadow.go", Language: "go", StartLine: 2},
 		{ID: "b/pkg.go", Kind: graph.KindFile, Name: "pkg.go", FilePath: "b/pkg.go", Language: "go"},
-		{ID: "b/pkg.go::min", Kind: graph.KindFunction, Name: "min", FilePath: "b/pkg.go", Language: "go"},
+		{ID: "b/pkg.go::min", Kind: graph.KindType, Name: "min", FilePath: "b/pkg.go", Language: "go"},
 		{ID: "c/imp.go", Kind: graph.KindFile, Name: "imp.go", FilePath: "c/imp.go", Language: "go"},
 		{ID: "c/imp.go::Other", Kind: graph.KindFunction, Name: "Other", FilePath: "c/imp.go", Language: "go"},
 	}, []*graph.Edge{
 		{From: "a/shadow.go", To: "c/imp.go", Kind: graph.EdgeImports, FilePath: "a/shadow.go", Line: 1},
-		{From: "a/shadow.go::F", To: "unresolved::min", Kind: graph.EdgeReads, FilePath: "a/shadow.go", Line: 5},
+		{From: "a/shadow.go::F", To: "unresolved::min", Kind: graph.EdgeReferences, FilePath: "a/shadow.go", Line: 5},
 		{From: "a/shadow.go::F", To: "unresolved::Other", Kind: graph.EdgeCalls, FilePath: "a/shadow.go", Line: 6},
 	})
 
diff --git a/internal/resolver/resolver.go b/internal/resolver/resolver.go
index c076fca0d..f4fb04e26 100644
--- a/internal/resolver/resolver.go
+++ b/internal/resolver/resolver.go
@@ -12,6 +12,7 @@ import (
 	"path/filepath"
 	"runtime"
 	"runtime/pprof"
+	"slices"
 	"sort"
 	"strings"
 	"sync"
@@ -6410,6 +6411,9 @@ func (r *Resolver) resolveFunctionCall(e *graph.Edge, funcName string, stats *Re
 	}
 	callerRepo := r.callerRepoPrefix(e)
 	candidates := withoutReExportForwarders(r.cachedFindNodesByNameInRepoForEdge(funcName, callerRepo, e))
+	if foreign := func(n *graph.Node) bool { return !bareGoNameMeans(e, funcName, n) }; slices.ContainsFunc(candidates, foreign) {
+		candidates = slices.DeleteFunc(slices.Clone(candidates), foreign)
+	}
 	rustBare := e.Kind == graph.EdgeCalls && e.Meta["rust_bare_call"] == true
 	if rustBare {
 		// Rust associated items need a receiver or a qualified path.
@@ -6679,6 +6683,23 @@ func withoutReExportForwarders(candidates []*graph.Node) []*graph.Node {
 	return out
 }
 
+// bareGoNameMeans reports whether e's target, if it is a bare name in a Go
+// file, can mean the function or method n. A method needs a receiver:
+// `append(ids, id)` is the builtin, whatever methods named append there are,
+// and `wait` passed to a call is the caller's own variable. A function of
+// another package needs that package's name, or a dot import, which reaches
+// exported ones. Those stay for the links a save parks (`pkg.Load()` waits as
+// `Load` while the file of Load is replaced), and the cross-package guard
+// checks them. It does not see data flow, whose links never wait:
+// bindDataflowCalleeEdge gives an argument the function its call reached.
+func bareGoNameMeans(e *graph.Edge, name string, n *graph.Node) bool {
+	if n.Kind != graph.KindFunction && n.Kind != graph.KindMethod || !strings.HasSuffix(e.FilePath, ".go") || !isGoIdentifier(name) {
+		return true
+	}
+	return n.Kind == graph.KindFunction && (filePathDir(n.FilePath) == filePathDir(e.FilePath) ||
+		isExportedGoName(name) && graph.IsResolvableRefEdge(e.Kind))
+}
+
 // pickTopLevelValueCallee returns the variable/constant candidate a JS/TS
 // call edge may bind to when no function/method candidate matched: only a
 // top-level symbol (ID == <file>::<name>, i.e. not a local or an object
@@ -6770,7 +6791,7 @@ func (r *Resolver) resolveTypeOrFunc(e *graph.Edge, name string, stats *ResolveS
 
 	// If no type found, try as function (e.g., bare function name passed as value).
 	for _, c := range candidates {
-		if c.Kind == graph.KindFunction || c.Kind == graph.KindMethod {
+		if (c.Kind == graph.KindFunction || c.Kind == graph.KindMethod) && bareGoNameMeans(e, name, c) {
 			if r.dirFor(c.FilePath) == callerDir {
 				e.To = c.ID
 				stats.Resolved++
@@ -6779,7 +6800,7 @@ func (r *Resolver) resolveTypeOrFunc(e *graph.Edge, name string, stats *ResolveS
 		}
 	}
 	for _, c := range candidates {
-		if c.Kind == graph.KindFunction || c.Kind == graph.KindMethod {
+		if (c.Kind == graph.KindFunction || c.Kind == graph.KindMethod) && bareGoNameMeans(e, name, c) {
 			e.To = c.ID
 			stats.Resolved++
 			return
diff --git a/internal/resolver/resolver_test.go b/internal/resolver/resolver_test.go
index fa461c73b..a96b59de7 100644
--- a/internal/resolver/resolver_test.go
+++ b/internal/resolver/resolver_test.go
@@ -192,13 +192,13 @@ func TestResolveFunctionCall_UniqueBareCallTier(t *testing.T) {
 
 	t.Run("ambiguous same-package pick is stamped text_matched", func(t *testing.T) {
 		g := graph.New()
-		g.AddNode(&graph.Node{ID: "pkg/a.go", Kind: graph.KindFile, Name: "a.go", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/b.go", Kind: graph.KindFile, Name: "b.go", FilePath: "pkg/b.go", Language: "go"})
+		g.AddNode(&graph.Node{ID: "pkg/a_linux.go", Kind: graph.KindFile, Name: "a_linux.go", FilePath: "pkg/a_linux.go", Language: "go"})
+		g.AddNode(&graph.Node{ID: "pkg/a_darwin.go", Kind: graph.KindFile, Name: "a_darwin.go", FilePath: "pkg/a_darwin.go", Language: "go"})
 		g.AddNode(&graph.Node{ID: "pkg/c.go", Kind: graph.KindFile, Name: "c.go", FilePath: "pkg/c.go", Language: "go"})
-		// Two same-package definitions carry the name Foo (a function and a
-		// method) — enough to make the bare-name pick ambiguous.
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/b.go::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/b.go", Language: "go"})
+		// Two same-package functions carry the name Foo, one per platform —
+		// enough to make the bare-name pick ambiguous.
+		g.AddNode(&graph.Node{ID: "pkg/a_linux.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a_linux.go", Language: "go"})
+		g.AddNode(&graph.Node{ID: "pkg/a_darwin.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a_darwin.go", Language: "go"})
 		g.AddNode(&graph.Node{ID: "pkg/c.go::Caller", Kind: graph.KindFunction, Name: "Caller", FilePath: "pkg/c.go", Language: "go"})
 		e := &graph.Edge{From: "pkg/c.go::Caller", To: "unresolved::Foo", Kind: graph.EdgeCalls, FilePath: "pkg/c.go", Line: 3}
 		g.AddEdge(e)
@@ -210,11 +210,11 @@ func TestResolveFunctionCall_UniqueBareCallTier(t *testing.T) {
 	})
 	t.Run("ambiguous same-file pick is stamped text_matched", func(t *testing.T) {
 		g := graph.New()
-		g.AddNode(&graph.Node{ID: "pkg/a.go", Kind: graph.KindFile, Name: "a.go", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/a.go::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Caller", Kind: graph.KindFunction, Name: "Caller", FilePath: "pkg/a.go", Language: "go"})
-		e := &graph.Edge{From: "pkg/a.go::Caller", To: "unresolved::Foo", Kind: graph.EdgeCalls, FilePath: "pkg/a.go", Line: 3}
+		g.AddNode(&graph.Node{ID: "pkg/a.kt", Kind: graph.KindFile, Name: "a.kt", FilePath: "pkg/a.kt", Language: "kotlin"})
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.kt", Language: "kotlin"})
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/a.kt", Language: "kotlin"})
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::Caller", Kind: graph.KindFunction, Name: "Caller", FilePath: "pkg/a.kt", Language: "kotlin"})
+		e := &graph.Edge{From: "pkg/a.kt::Caller", To: "unresolved::Foo", Kind: graph.EdgeCalls, FilePath: "pkg/a.kt", Line: 3}
 		g.AddEdge(e)
 
 		New(g).ResolveAll()
@@ -253,10 +253,10 @@ func TestResolveFunctionCall_UniqueBareCallTier(t *testing.T) {
 	})
 	t.Run("ambiguous same-file value read is stamped text_matched", func(t *testing.T) {
 		g := graph.New()
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/a.go::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Baz", Kind: graph.KindFunction, Name: "Baz", FilePath: "pkg/a.go", Language: "go"})
-		e := &graph.Edge{From: "pkg/a.go::Baz", To: "unresolved::Foo", Kind: graph.EdgeReads, FilePath: "pkg/a.go", Line: 3}
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.kt", Language: "kotlin"})
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/a.kt", Language: "kotlin"})
+		g.AddNode(&graph.Node{ID: "pkg/a.kt::Baz", Kind: graph.KindFunction, Name: "Baz", FilePath: "pkg/a.kt", Language: "kotlin"})
+		e := &graph.Edge{From: "pkg/a.kt::Baz", To: "unresolved::Foo", Kind: graph.EdgeReads, FilePath: "pkg/a.kt", Line: 3}
 		g.AddEdge(e)
 
 		New(g).ResolveAll()
@@ -266,8 +266,8 @@ func TestResolveFunctionCall_UniqueBareCallTier(t *testing.T) {
 	})
 	t.Run("ambiguous same-package value read is stamped text_matched", func(t *testing.T) {
 		g := graph.New()
-		g.AddNode(&graph.Node{ID: "pkg/a.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a.go", Language: "go"})
-		g.AddNode(&graph.Node{ID: "pkg/b.go::T.Foo", Kind: graph.KindMethod, Name: "Foo", FilePath: "pkg/b.go", Language: "go"})
+		g.AddNode(&graph.Node{ID: "pkg/a_linux.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a_linux.go", Language: "go"})
+		g.AddNode(&graph.Node{ID: "pkg/a_darwin.go::Foo", Kind: graph.KindFunction, Name: "Foo", FilePath: "pkg/a_darwin.go", Language: "go"})
 		g.AddNode(&graph.Node{ID: "pkg/c.go::Baz", Kind: graph.KindFunction, Name: "Baz", FilePath: "pkg/c.go", Language: "go"})
 		e := &graph.Edge{From: "pkg/c.go::Baz", To: "unresolved::Foo", Kind: graph.EdgeReads, FilePath: "pkg/c.go", Line: 3}
 		g.AddEdge(e)
diff --git a/internal/resolver/version.go b/internal/resolver/version.go
index ad9194c1b..c732c7ac2 100644
--- a/internal/resolver/version.go
+++ b/internal/resolver/version.go
@@ -87,6 +87,9 @@ import (
 // only one in the languages where the main resolver decides about it.
 // Overloads in one file count as one declaration there, if nothing else has
 // their name.
+// A bare name in a Go file no longer binds to a method: `append(ids, id)` is
+// the builtin, and a variable passed by name is the variable. Nor does it bind
+// to a function of another package but through a dot import.
 const ResolutionSemanticsVersion = 27
 
 // resolverVersionDomain versions the ENCODING below, not the contract. Two
PATCH_END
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
    tail -n 250 "$work/step.log"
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


vet() { # with each half's tag
  go build ./... || return 1
  for n in 1 2; do
    go vet -tags "gortex_indexer_sharded gortex_indexer_shard$n" ./internal/resolver/... ./internal/indexer/... || return 1
  done
}

lint() {
  go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0 || return 1
  "$(go env GOPATH)/bin/golangci-lint" run --timeout=15m ./internal/resolver/... ./internal/indexer/...
}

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

cat > "$work/names.py" <<'NAMES_END'
"""Counts, in a new index of a Go repository, the links that a bare name cannot mean.

names.py <files> <files after the switch> <folder> <binary> <port>

In Go a bare name is never a method, and it is a function of another package only with a dot import. A link counts
when its target has the name, the name stands bare on the line, and no selector `x.name` is on that line or the next five.
"""
import collections, os, pathlib, re, shutil, signal, sqlite3, subprocess, sys, time, urllib.request

P = pathlib.Path
C = collections.Counter
say = lambda *a, **k: print(*a, flush=True, **k)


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

    def settle(self, seconds, limit=5400):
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

    def stop(self):
        if self.p.poll() is None:
            subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.repo, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.p.wait(300)
            except subprocess.TimeoutExpired:
                self.p.kill()
        self.log.close()


BUILTINS = set('append cap clear close complex copy delete imag len make max min new panic print println real recover'.split())
NOT_NAMED = ('member_of', 'param_of', 'defines', 'contains', 'overrides', 'implements', 'tests', 'similar_to')
folder_of = lambda f: f.rsplit('/', 1)[0]


def count(store, files):
    d = sqlite3.connect(f'{store.resolve().as_uri()}?mode=ro', uri=True)
    nodes = {i: (k, n, f) for i, k, n, f in d.execute("SELECT id, kind, name, file_path FROM nodes WHERE view_gen = 0 AND kind IN ('method', 'function')")}
    text, total, wrong, shown = {}, C(), C(), collections.defaultdict(list)

    def lines(f):
        if f not in text:
            p = files / f.split('/', 1)[1]
            text[f] = p.read_text(errors='replace').split('\n') if p.exists() else []
        return text[f]

    for a, b, k, f, l, by in d.execute("SELECT from_id, to_id, kind, file_path, line, CASE WHEN instr(meta, CAST('callback_registration' AS BLOB)) > 0 THEN 'callback step' ELSE coalesce(nullif(semantic_source, ''), nullif(origin, ''), 'no origin') END FROM edges WHERE view_gen = 0 AND file_path LIKE '%.go'"):
        total[k] += 1
        if k in NOT_NAMED:
            continue
        ends = {a if k == 'returns_to' else b.split('#param:')[0]}
        if k == 'value_flow' and '#' not in a:
            ends.add(a)  # the value is the result of this function
        for end in ends:
            kind, name, home = nodes.get(end, ('', '', ''))
            if not kind or kind == 'function' and folder_of(home) == folder_of(f):
                continue
            if '#param:' in b and end == a.split('#')[0]:
                continue  # a method's own parameter
            rows = lines(f)[l - 1:l + 5]
            if not rows or not re.search(r'(?<![\w.])' + re.escape(name) + r'\b', rows[0]) or any(re.search(r'\.\s*' + re.escape(name) + r'\b', x) for x in rows):
                continue
            if re.search(r'\bfunc\b[^{]*\b' + re.escape(name) + r'\s*\(', rows[0]):
                continue  # the declaration itself
            what = 'a method'
            if kind == 'function':
                what = ('an exported' if name[:1].isupper() else 'an unexported') + ' function of another package' + (', the file has a dot import' if any(re.match(r'\s*(import\s+)?\.\s+"', x) for x in lines(f)[:120]) else '')
            key = what, k, 'builtin name' if name in BUILTINS else 'other name', 'Go type check' if by.startswith('go-types') else by
            wrong[key] += 1
            shown[key].append(f'{f.split("/", 1)[1]}:{l} {a.split("/")[-1][:60]} -> {b.split("/")[-1][:70]} | {rows[0].strip()[:110]}')
    say(sum(total.values()), 'links in Go files:', dict(total.most_common(25)))
    for what in sorted({key[0] for key in wrong}):
        by = C()
        for key, n in wrong.items():
            if key[0] == what:
                by[key[1]] += n
        say(f'\nbare name, but the link leads to {what}: {sum(by.values())}', {k: f'{n} of {total[k]}' for k, n in by.most_common()})
        for key, n in sorted(wrong.items(), key=lambda x: (x[0][1], -x[1])):
            if key[0] == what:
                step = max(1, n // (12 if key[1] in ('references', 'instantiates') else 3))
                say(f'   {n:6}', *key[1:], sep=' | ')
                say(*[f'             {x}' for x in sorted(shown[key])[::step]], sep='\n')
    kinds = d.execute("SELECT count(*) FROM edges WHERE view_gen = 0 AND kind = 'arg_of' AND file_path LIKE '%.go' AND to_id LIKE '%builtin::go::%'").fetchone()[0]
    say(f'\narg_of links that end at a builtin: {kinds}')


one, two, folder = P(sys.argv[1]).resolve(), P(sys.argv[2]).resolve(), P(sys.argv[3]).resolve()
d = Daemon(folder / 'run', str(P(sys.argv[4]).resolve()), int(sys.argv[5]), [('one', one), ('two', two)])
say('\n##### new index')
count(d.store, one)
d.git('checkout', '-q', 'two')
d.settle(30)
say('\n##### after the switch to other commits')
count(d.store, two)
d.stop()
NAMES_END

only() { # <patches...>: the published state with only these changes
  git reset -q --hard && git clean -fdq internal
  for p in "$@"; do
    git apply --index "$work/$p.patch" || { failed+=("patch $p"); return 1; }
  done
  echo "===== only: $*"
  git diff --cached --stat | tail -n 12
}
all=(late callers prefix outside names)

before() { # <patch> <package> <tests>: the group's tests without the group's change; they should fail
  git reset -q --hard && git clean -fdq internal
  git apply --include='*_test.go' "$work/$1.patch" || { failed+=("tests of $1"); return 1; }
  echo "===== $1: its tests without the change (failures expected)"
  go test -count=1 -v -run "$3" "$2" > "$work/before.log" 2>&1
  grep -E -- '^ *--- (FAIL|PASS)|^FAIL|^ok|^panic' "$work/before.log" | head -70
  grep -A14 'Error Trace' "$work/before.log" | head -120
}

r=internal/resolver i=internal/indexer
callers='TestPerSaveCapability|TestCapabilityPassReadsOnlyTheChangedSourcesInputs|TestCapabilityRootsOverApproximateMatchesWhole'
late='TestSaveLinksTheArgumentsOfWaitingCalls'
reuse='TestSavesKeepMembersApartFromBareNames|TestReuseKeepsGoMembersApartFromBareNames'
values='TestSaveKeepsTheValuesOtherFilesAssignToAField'
rules='TestGoBareNameMeansAFunctionOfItsPackage|TestCrossRepoGoBareNameTakesNoMethod|TestGoBareNameLookupSkipsIgnoredKindsWithSameEdges|TestResolveFunctionCall_UniqueBareCallTier'
changed='TestIncrementalGuardRevertRetryBindsShadowedLocalBeforeGoBuiltins|TestCrossPackageGuard|TestCrossRepoNameLookupSkipsNonCandidateKindsWithSameEdges'
saves='TestSavesKeepBareNamesInTheirPackage|TestSaveMovesTheLaunchOfAMethod|TestSaveMovesTheValueOfAMethod|TestParkedMemberReferenceStaysAMember'
prefix='TestSaveKeepsArgumentsOfOutsideFunctions'
outside='TestSaveKeepsTestLinksIntoOtherModules|TestMarkTestSymbolsAndEmitEdgesScoped'
case "${PART:?}" in
  1) # four groups, each without the others
    before outside ./$i/ "$outside"
    only outside
    step "outside: build and vet" vet
    step "outside: the tests" go test "${race[@]}" -count=1 -v -run "$outside" ./$i/
    without $i/test_edges.go $'\t\t\ttarget := testedTarget(edge)\n\t\t\t// Unresolved' $'\t\t\ttarget := edge.To\n\t\t\t// Unresolved' ./$i/ "$outside"
    without $i/test_edges.go 'processFields(e.From, testedTarget(e), e.FilePath, e.Line)' 'processFields(e.From, e.To, e.FilePath, e.Line)' ./$i/ "$outside"
    before prefix ./$i/ "$prefix"
    only prefix
    step "prefix: build and vet" vet
    step "prefix: the tests" go test "${race[@]}" -count=1 -v -run "$prefix" ./$i/
    without $r/resolver.go $'\t}\n\treturn r.recordingRepo(e)\n' $'\t}\n\treturn ""\n' ./$i/ "$prefix"
    without $r/go_builtins_attribution.go 'if sourceOutsideRepo(e.From) && (boundarySource == nil || boundarySource.RepoPrefix == "") {' 'if graph.DetachedEdgeSource(e.From) && boundarySource == nil {' ./$i/ "$prefix"
    before callers ./$i/ "$callers"
    only callers
    step "callers: build and vet" vet
    step "callers: the tests" go test "${race[@]}" -count=1 -v -run "$callers" ./$i/
    without $i/receiver_mutations_scoped.go 'seen := walked[edge.From]; seen' 'seen := impacted[edge.From]; seen' ./$i/ "$callers"
    before late ./$i/ "$late"
    before late ./$i/ "$reuse"
    before late ./$i/ "$values"
    only late
    step "late: build and vet" vet
    step "late: the tests of waiting calls" go test "${race[@]}" -count=1 -v -run "$late" ./$i/
    without $i/incremental_watcher_batch.go 'idx.materializeDataflowParamsForFiles(appendUniqueSorted(files, out.rebound...))' 'idx.materializeDataflowParamsForFiles(files)' ./$i/ "$late"
    without $i/incremental_watcher_batch.go $'batch.recordResolveStats(nameStats)\n\t\t\t\tidx.catchUpReboundFiles(nameStats)' $'batch.recordResolveStats(nameStats)\n\t\t\t\tidx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))' ./$i/ "$late"
    without $i/incremental_watcher_batch.go $'if idx != nil {\n\t\t\t\t\tidx.catchUpReboundFiles(nameStats)' $'if idx != nil {\n\t\t\t\t\tidx.persistRefFactsForFiles(idx.reboundFactFiles(nameStats))' ./$i/ "$late"
    step "late: the tests of members and bare names" go test "${race[@]}" -count=1 -v -run "$reuse" ./$i/
    without $i/incremental_resolve.go 'if v != nil && otherGoForm(e, v.target) {' 'if false {' ./$i/ "$reuse"
    without $i/incremental_resolve.go 'return strings.HasPrefix(name, "*.") && path.Dir(target.FilePath) == path.Dir(e.FilePath)' 'return path.Dir(name) == "/"' ./$i/ "$reuse"
    without $i/edit_delta_prior_bindings.go ' || otherGoForm(edge, target)' '' ./$i/ "$reuse"
    without $r/incremental.go 'if !strings.HasSuffix(e.FilePath, ".go") {' 'if e.FilePath != "" || strings.HasSuffix(e.FilePath, ".go") {' ./$i/ "$reuse"
    step "late: the test of values" go test "${race[@]}" -count=1 -v -run "$values" ./$i/
    without $i/incremental_batch.go 'if edge != nil && edge.Kind == graph.EdgeValueFlow {' 'if edge != nil && edge.Kind == graph.EdgeValueFlow && false {' ./$i/ "$values"
    without $i/incremental_batch.go 'carried = append(carried, valueFlowToName(edge, node))' '_ = node' ./$i/ "$values"
    without $i/edit_delta_param_carry.go 'kept = append(kept, valueFlowToName(edge, target.node))' '_ = kept' ./$i/ "$values"
    without $i/edit_delta_param_carry.go 'if target.Kind == graph.KindField || target.Kind == graph.KindMethod {' 'if false {' ./$i/ "$values"
    ;;
  2) # the group of the bare names alone, then the resolver's tests and lint with everything
    before names ./$r/ "$rules"
    before names ./$i/ "$saves"
    only names
    step "names: build and vet" vet
    step "names: the changed tests" go test "${race[@]}" -count=1 -v -run "$changed" ./$r/
    step "names: the tests of the rule" go test "${race[@]}" -count=1 -v -run "$rules" ./$r/
    without $r/resolver.go 'n.Kind == graph.KindFunction && (filePathDir' 'n.Kind == graph.KindFunction && (true || filePathDir' ./$r/ "$rules"
    without $r/resolver.go $'bareGoNameMeans(e, name, c) {\n\t\t\tif r.dirFor' $'true {\n\t\t\tif r.dirFor' ./$r/ "$rules"
    without $r/resolver.go $'bareGoNameMeans(e, name, c) {\n\t\t\te.To' $'true {\n\t\t\te.To' ./$r/ "$rules"
    without $r/cross_repo.go ' && bareGoNameMeans(e, funcName, c)' '' ./$r/ "$rules"
    without $r/cross_repo.go ' || !bareGoNameMeans(e, funcName, c)' '' ./$r/ "$rules"
    step "names: the tests of saves" go test "${race[@]}" -count=1 -v -run "$saves" ./$i/
    without $r/resolver.go 'isExportedGoName(name) && graph.IsResolvableRefEdge(e.Kind)' 'false' ./$i/ "$saves"
    without $r/resolver.go 'isExportedGoName(name) && graph.IsResolvableRefEdge(e.Kind)' 'isExportedGoName(name)' ./$i/ "$saves"
    without $r/dataflow_callee_bind.go 'len(ids) == 0 && isExportedGoName(name)' 'false' ./$i/ "$saves"
    without $i/incremental_batch.go 'graph.EdgeSpawns, graph.EdgeWrites, graph.EdgeReferences}' 'graph.EdgeReferences}' ./$i/ "$saves"
    without $i/incremental_batch.go 'graph.EdgeWrites, graph.EdgeReferences}' 'graph.EdgeWrites}' ./$i/ "$saves"
    only "${all[@]}"
    step "all: build and vet" vet
    step "all: every resolver test, with the race detector" go test "${race[@]}" -count=1 -timeout 60m ./$r/...
    step "all: lint of the changed packages" lint
    ;;
  3|4) # every indexer test, in halves, with everything
    only "${all[@]}"
    step "all: half $((PART - 2)) of the indexer tests, with the race detector" go test "${race[@]}" -tags "gortex_indexer_sharded gortex_indexer_shard$((PART - 2))" -count=1 -timeout 100m ./$i/...
    ;;
  5) # the links after several changed files, against v0.64.14
    export PAIR=six,many
    old=v0.64.14 new=fixed
    git worktree add -q --detach "$work/source-old" 9c9e5c224a63a3d6104ede376fc38ddbf76a17e2
    (cd "$work/source-old" && go mod download && go build -o "$work/gortex-$old" ./cmd/gortex) || exit 1
    only "${all[@]}"
    go build -o "$work/gortex-$new" ./cmd/gortex || exit 1
    git reset -q --hard
    python3 "$work/links.py" prepare "$work/files"
    for t in "$work"/files/*/*/; do (cd "$t" && go mod download) || true; done
    p=() port=7701
    for v in $old $new; do
      python3 "$work/links.py" run "$work/files" $v "$work/gortex-$v" $port > "$work/$v.log" 2>&1 &
      p+=($!) port=$((port + 1))
    done
    for x in "${p[@]}"; do wait "$x" || failed+=("run $x"); done
    cat "$work/$old.log" "$work/$new.log"
    python3 "$work/links.py" report "$work/files" $old $new || failed+=("report")
    ;;
  6) # links that a bare name cannot mean, in the whole repository
    only "${all[@]}"
    go build -o "$work/gortex-new" ./cmd/gortex || exit 1
    git reset -q --hard
    for x in one:10f4c8f4f64fcdf6b72290d8281cb5a351c772de two:fd0c86c4efa294eba85dc69a34d0266152eb02c7; do
      mkdir -p "$work/files/${x%%:*}"
      git archive "${x#*:}" | tar -x -C "$work/files/${x%%:*}"
      (cd "$work/files/${x%%:*}" && go mod download)
    done
    mkdir -p "$work/count"
    python3 "$work/names.py" "$work/files/one" "$work/files/two" "$work/count" "$work/gortex-new" 7701 || failed+=("count")
    ;;
  *) exit 2 ;;
esac
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
