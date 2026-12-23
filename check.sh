#!/bin/bash
# Checks a small change of what a save reuses: in Go, a member `x.name` does not take the link of a variable or a
# builtin called `name`, and a bare name does not take the link of a method or a field.
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/forms
mkdir -p "$work"
race=(-race -gcflags=modernc.org/sqlite/lib=-race=false -gcflags=modernc.org/libc/...=-race=false)
failed=()

cat > "$work/forms.patch" <<'PATCH_END'
diff --git a/internal/indexer/edit_delta_prior_bindings.go b/internal/indexer/edit_delta_prior_bindings.go
index 6f0208bef..f749b9efa 100644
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
+				if target == nil || target.Name != name || otherGoForm(edge, target.Kind) {
 					continue
 				}
 				if _, inReparsed := reparsed[target.FilePath]; inReparsed {
diff --git a/internal/indexer/incremental_resolve.go b/internal/indexer/incremental_resolve.go
index d2878637c..4d27d8501 100644
--- a/internal/indexer/incremental_resolve.go
+++ b/internal/indexer/incremental_resolve.go
@@ -60,6 +60,7 @@ type reuseKey struct {
 
 type reuseVal struct {
 	to         string
+	kind       graph.NodeKind // of the target; set under the plain key only
 	confidence float64
 	confLabel  string
 	origin     string
@@ -187,7 +188,7 @@ func recordReuseEdge(reuse map[reuseKey]*reuseVal, e *graph.Edge, target *graph.
 		}
 	} else {
 		reuse[k] = &reuseVal{
-			to: e.To, confidence: e.Confidence, confLabel: e.ConfidenceLabel,
+			to: e.To, kind: target.Kind, confidence: e.Confidence, confLabel: e.ConfidenceLabel,
 			origin: e.Origin, tier: e.Tier, resolution: reuseResolutionTag(e), semanticMeta: semMeta,
 		}
 	}
@@ -335,7 +336,30 @@ func lookupReuseVal(reuse map[reuseKey]*reuseVal, e *graph.Edge) *reuseVal {
 	if name == "" {
 		return nil
 	}
-	return reuse[reuseKey{from: e.From, kind: e.Kind, recv: recv, qualifier: edgeBindingQualifier(e).reuseKey(), name: name}]
+	v := reuse[reuseKey{from: e.From, kind: e.Kind, recv: recv, qualifier: edgeBindingQualifier(e).reuseKey(), name: name}]
+	if v != nil && otherGoForm(e, v.kind) {
+		return nil
+	}
+	return v
+}
+
+// otherGoForm reports a pending Go reference that is written in a form which
+// never means a target of this kind. The name alone does not tell: a function
+// may use a variable `key` next to `entry.key`, or append next to `list.append`.
+// A member is never a variable of the function or a builtin, and a bare name is
+// never a method or a field.
+func otherGoForm(e *graph.Edge, target graph.NodeKind) bool {
+	if !strings.HasSuffix(e.FilePath, ".go") {
+		return false
+	}
+	name := graph.UnresolvedName(e.To)
+	switch target {
+	case graph.KindLocal, graph.KindParam, graph.KindBuiltin:
+		return strings.HasPrefix(name, "*.")
+	case graph.KindMethod, graph.KindField:
+		return !strings.ContainsAny(name, ".:")
+	}
+	return false
 }
 
 // applyReuseVal points a pending edge at a captured resolution.
diff --git a/internal/indexer/incremental_reuse_per_site_test.go b/internal/indexer/incremental_reuse_per_site_test.go
index eba638b0c..3299e3393 100644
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
+		graph.KindParam: false, graph.KindLocal: false, graph.KindBuiltin: false, graph.KindField: true, graph.KindMethod: true,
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
diff --git a/internal/indexer/save_ambiguous_call_test.go b/internal/indexer/save_ambiguous_call_test.go
index 8ca96bb3e..619784918 100644
--- a/internal/indexer/save_ambiguous_call_test.go
+++ b/internal/indexer/save_ambiguous_call_test.go
@@ -158,13 +158,14 @@ func TestSavesKeepBareNamesOffMethods(t *testing.T) {
 		}
 		return text
 	}
+	const own = "\ntype own struct{}\n\nfunc (own) append(ids []int, id int) {}\n\nfunc (own) len(ids []int) {}\n"
 	r := newLinkRepo(t, map[string]string{
 		"go.mod": "module example.test/app\n\ngo 1.24\n", "use/use.go": use,
 		"use/near.go": methods("use", "near"), "store/store.go": methods("store", "Far"),
 	})
 	for _, saved := range []map[string]string{
 		nil,
-		{"use/use.go": use + "\nfunc Added() {}\n"},
+		{"use/use.go": use + own},
 		{"use/near.go": methods("use", "near") + "\nfunc (near) more() {}\n"},
 		{"store/store.go": methods("store", "Far") + "\nfunc (Far) more() {}\n"},
 		{"use/more.go": methods("use", "other")},
@@ -175,7 +176,7 @@ func TestSavesKeepBareNamesOffMethods(t *testing.T) {
 		}
 		for _, e := range r.store.AllEdges() {
 			target, _, _ := strings.Cut(e.To, "#param:")
-			if n := r.store.GetNode(target); e.FilePath == "repo/use/use.go" && n != nil && n.Kind == graph.KindMethod {
+			if n := r.store.GetNode(target); e.FilePath == "repo/use/use.go" && e.Line <= strings.Count(use, "\n") && n != nil && n.Kind == graph.KindMethod {
 				t.Errorf("after saving %v, line %d: %s -%s-> %s", slices.Sorted(maps.Keys(saved)), e.Line, e.From, e.Kind, e.To)
 			}
 		}
@@ -186,6 +187,25 @@ func TestSavesKeepBareNamesOffMethods(t *testing.T) {
 	}
 }
 
+// A function may use a variable, or a builtin, next to a member of that name.
+// Saves keep the two apart: the member a whole index leaves open does not take
+// the link of the other.
+func TestSavesKeepMembersApartFromBareNames(t *testing.T) {
+	const use = "package use\n\nimport \"example.org/missing\"\n\nfunc Use(key string, ids []int) {\n\tx := missing.New()\n\tids = append(ids, 1)\n\tx.append(ids)\n\tshow(x.key)\n\tshow(key); show(x.key)\n}\n\nfunc show(s string) {}\n"
+	const lists = "package use\n\ntype one struct{}\n\nfunc (one) append(ids []int) {}\n\ntype two struct{}\n\nfunc (two) append(ids []int) {}\n"
+	r := newLinkRepo(t, map[string]string{"go.mod": "module example.test/use\n\ngo 1.24\n", "use.go": use, "lists.go": lists})
+	for _, added := range []string{"", "\nfunc Added() {}\n", ""} {
+		if r.files["use.go"] != use+added {
+			r.save(map[string]string{"use.go": use + added})
+		}
+		r.requireEdge("repo/use.go::Use -reads-> repo/use.go::Use#param:key")
+		r.requireEdge("repo/use.go::Use -reads-> unresolved::*.key")
+		r.requireEdge("repo/use.go::Use -calls-> repo::builtin::go::append")
+		r.requireEdge("repo/use.go::Use -calls-> unresolved::*.append")
+		r.requireFresh()
+	}
+}
+
 // The launch of a method, and the write of a member that has its name, follow
 // the method into another file as in a whole index.
 func TestSaveMovesTheLaunchOfAMethod(t *testing.T) {
PATCH_END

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
new='TestReuseKeepsGoMembersApartFromBareNames|TestSavesKeepMembersApartFromBareNames|TestSavesKeepBareNamesOffMethods'
git apply "$work/forms.patch" || exit 1
git diff --stat
case "${PART:?}" in
  1)
    step "build, and vet with each half's tag" vet
    step "the new tests" go test "${race[@]}" -count=1 -v -run "$new" ./$i/
    without $i/incremental_resolve.go 'if v != nil && otherGoForm(e, v.kind) {' 'if false && otherGoForm(e, v.kind) {' ./$i/ "$new"
    without $i/edit_delta_prior_bindings.go ' || otherGoForm(edge, target.Kind)' '' ./$i/ "$new"
    step "the tests of the reuse" go test "${race[@]}" -count=1 -run 'Reuse|PriorBinding|TestSave|TestWorktreeSave|TestParked' ./$i/
    step "lint of the changed package" lint
    ;;
  *) exit 2 ;;
esac
echo "FAILED: ${#failed[@]}" "${failed[@]}"
[ ${#failed[@]} = 0 ]
