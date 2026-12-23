//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"context"
	"fmt"
	"maps"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/search"
)

// ambiguousCallTree is a repository with calls on a value of an unknown type.
// Several of its types declare AddNode and one, out of the caller's reach,
// declares Flush, so a whole index leaves both calls unresolved.
func ambiguousCallTree(t *testing.T, root string) {
	t.Helper()
	writeFile(t, filepath.Join(root, "go.mod"), "module example.com/app\n\ngo 1.22\n")
	writeFileMk(t, filepath.Join(root, "use", "use.go"), "package use\n\nimport \"example.org/missing\"\n\nfunc Use() {\n\tx := missing.New()\n\tx.AddNode()\n\tx.Flush()\n}\n")
	writeFileMk(t, filepath.Join(root, "use", "near.go"), "package use\n\ntype near struct{}\n\nfunc (near) AddNode() {}\n\ntype other struct{}\n\nfunc (other) AddNode() {}\n")
	writeFileMk(t, filepath.Join(root, "store", "store.go"), "package store\n\ntype Fake struct{}\n\nfunc (Fake) AddNode() {}\n\nfunc (Fake) Flush() {}\n")
}

func ambiguousCallIndexer(t *testing.T, repos ...config.RepoEntry) (*MultiIndexer, graph.Store) {
	t.Helper()
	cfg := &config.GlobalConfig{Repos: repos}
	cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
	require.NoError(t, cfg.Save())
	manager, err := config.NewConfigManager(cfg.ConfigPath())
	require.NoError(t, err)
	_, store := newSQLiteIndexer(t)
	mi := NewMultiIndexer(store, newTestRegistry(), search.NewNull(), manager, zap.NewNop())
	t.Cleanup(func() { require.NoError(t, mi.Close(context.Background())) })
	_, err = mi.IndexAll()
	require.NoError(t, err)
	return mi, store
}

func callRows(store graph.Store) []string {
	var rows []string
	for _, e := range store.AllEdges() {
		switch e.Kind {
		case graph.EdgeCalls, graph.EdgeReads, graph.EdgeArgOf, graph.EdgeTests, graph.EdgeCrossRepoCalls:
			rows = append(rows, fmt.Sprintf("%s -%s-> %s @%d origin=%s confidence=%.2f cross=%v", e.From, e.Kind, e.To, e.Line, e.Origin, e.Confidence, e.CrossRepo))
		}
	}
	slices.Sort(rows)
	return rows
}

func callTargets(store graph.Store, caller string) map[int]string {
	out := make(map[int]string)
	for _, e := range store.GetOutEdges(caller) {
		if e.Kind == graph.EdgeCalls {
			out[e.Line] = e.To
		}
	}
	return out
}

// A save of the file that declares the methods, and a start that resolves the
// whole workspace again, leave the calls of an untouched file unresolved.
func TestSaveKeepsAmbiguousMethodCallsUnresolved(t *testing.T) {
	for name, change := range map[string]func(t *testing.T, mi *MultiIndexer, root string){
		"save": func(t *testing.T, mi *MultiIndexer, root string) {
			path := filepath.Join(root, "store", "store.go")
			writeFile(t, path, "package store\n\ntype Fake struct{}\n\nfunc (Fake) AddNode() {}\n\nfunc (Fake) Flush() {}\n\nfunc Added() {}\n")
			_, err := mi.IncrementalReindexRepo("repo", []string{path})
			require.NoError(t, err)
		},
		"save of a new method": func(t *testing.T, mi *MultiIndexer, root string) {
			path := filepath.Join(root, "store", "more.go")
			writeFile(t, path, "package store\n\ntype More struct{}\n\nfunc (More) AddNode() {}\n\nfunc (More) Flush() {}\n")
			_, err := mi.IncrementalReindexRepo("repo", []string{path})
			require.NoError(t, err)
		},
		"start": func(t *testing.T, mi *MultiIndexer, _ string) {
			require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
		},
	} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			ambiguousCallTree(t, root)
			entry := config.RepoEntry{Name: "repo", Path: root}
			mi, store := ambiguousCallIndexer(t, entry)
			change(t, mi, root)

			for line, to := range callTargets(store, "repo/use/use.go::Use") {
				if line > 6 {
					require.True(t, graph.IsUnresolvedTarget(to), "line %d is bound to %s", line, to)
				}
			}
			_, fresh := ambiguousCallIndexer(t, entry)
			require.Equal(t, callRows(fresh), callRows(store))
		})
	}
}

// With two repositories a call into the imported one still binds across, after
// an index and after a save of either side. A name the caller's own repository
// declares too stays unresolved.
func TestSaveKeepsCrossRepositoryCalls(t *testing.T) {
	app, lib := t.TempDir(), t.TempDir()
	writeFile(t, filepath.Join(app, "go.mod"), "module example.org/app\n\ngo 1.22\n")
	writeFile(t, filepath.Join(app, "main.go"), "package app\n\nimport \"example.org/lib\"\n\nfunc Use() {\n\tfor _, v := range lib.All() {\n\t\tv.Hello()\n\t\tv.Close()\n\t}\n}\n")
	writeFileMk(t, filepath.Join(app, "own", "own.go"), "package own\n\ntype T struct{}\n\nfunc (T) Close() {}\n")
	writeFile(t, filepath.Join(lib, "go.mod"), "module example.org/lib\n\ngo 1.22\n")
	libFile := filepath.Join(lib, "lib.go")
	libText := "package lib\n\ntype V struct{}\n\nfunc (V) Hello() {}\n\nfunc (V) Close() {}\n\nfunc All() []V { return nil }\n"
	writeFile(t, libFile, libText)
	repos := []config.RepoEntry{{Name: "app", Path: app, Workspace: "shared"}, {Name: "lib", Path: lib, Workspace: "shared"}}

	mi, store := ambiguousCallIndexer(t, repos...)
	check := func(t *testing.T) {
		t.Helper()
		got := callTargets(store, "app/main.go::Use")
		require.Equal(t, "lib/lib.go::All", got[6])
		require.Equal(t, "lib/lib.go::V.Hello", got[7])
		require.True(t, graph.IsUnresolvedTarget(got[8]), "bound to %s", got[8])
		_, fresh := ambiguousCallIndexer(t, repos...)
		require.Equal(t, callRows(fresh), callRows(store))
	}
	t.Run("index", check)
	t.Run("save of the library", func(t *testing.T) {
		writeFile(t, libFile, libText+"\nfunc Added() {}\n")
		_, err := mi.IncrementalReindexRepo("lib", []string{libFile})
		require.NoError(t, err)
		check(t)
	})
	t.Run("save of the caller", func(t *testing.T) {
		path := filepath.Join(app, "main.go")
		writeFile(t, path, "package app\n\nimport \"example.org/lib\"\n\nfunc Use() {\n\tfor _, v := range lib.All() {\n\t\tv.Hello()\n\t\tv.Close()\n\t}\n}\n\nfunc Added() {}\n")
		_, err := mi.IncrementalReindexRepo("app", []string{path})
		require.NoError(t, err)
		check(t)
	})
}

// A bare Go name never means a method, whatever methods carry it: not in a
// whole index, nor after saves of the caller, of the methods, or of a file that
// adds or takes away some. `append` stays the builtin, for the call and for the
// values passed to it.
func TestSavesKeepBareNamesOffMethods(t *testing.T) {
	const use = "package use\n\nfunc Use(ids []int, id int) []int {\n\tids = append(ids, id)\n\tcount := len(ids)\n\tflush := func(n int) {}\n\tflush(count)\n\tshow(count)\n\treturn ids\n}\n\nfunc show(n int) {}\n"
	methods := func(pkg, typ string) string {
		text := "package " + pkg + "\n\ntype " + typ + " struct{}\n"
		for _, method := range []string{"append(ids []int, id int)", "len(ids []int)", "count()", "flush(n int)"} {
			text += "\nfunc (" + typ + ") " + method + " {}\n"
		}
		return text
	}
	r := newLinkRepo(t, map[string]string{
		"go.mod": "module example.test/app\n\ngo 1.24\n", "use/use.go": use,
		"use/near.go": methods("use", "near"), "store/store.go": methods("store", "Far"),
	})
	for _, saved := range []map[string]string{
		nil,
		{"use/use.go": use + "\nfunc Added() {}\n"},
		{"use/near.go": methods("use", "near") + "\nfunc (near) more() {}\n"},
		{"store/store.go": methods("store", "Far") + "\nfunc (Far) more() {}\n"},
		{"use/more.go": methods("use", "other")},
		{"use/use.go": use, "use/near.go": ""},
	} {
		if saved != nil {
			r.save(saved)
		}
		for _, e := range r.store.AllEdges() {
			target, _, _ := strings.Cut(e.To, "#param:")
			if n := r.store.GetNode(target); e.FilePath == "repo/use/use.go" && n != nil && n.Kind == graph.KindMethod {
				t.Errorf("after saving %v, line %d: %s -%s-> %s", slices.Sorted(maps.Keys(saved)), e.Line, e.From, e.Kind, e.To)
			}
		}
		r.requireEdge("repo/use/use.go::Use -calls-> repo::builtin::go::append")
		r.requireEdge("repo/use/use.go::Use#param:id -arg_of-> repo::builtin::go::append")
		r.requireEdge("repo/use/use.go::Use -calls-> repo/use/use.go::show")
		r.requireFresh()
	}
}

// The launch of a method, and the write of a member that has its name, follow
// the method into another file as in a whole index.
func TestSaveMovesTheLaunchOfAMethod(t *testing.T) {
	const fill = "package shapes\n\nfunc (b *Box) Fill() {}\n"
	r := newLinkRepo(t, map[string]string{
		"go.mod": "module example.test/shapes\n\ngo 1.24\n", "box.go": linkType, "fill.go": fill,
		"use.go": "package shapes\n\nfunc Use(b *Box, v *Other) {\n\tgo b.Fill()\n\tv.Fill = nil\n}\n",
	})
	r.requireEdge("repo/use.go::Use -spawns-> repo/fill.go::Box.Fill")
	r.save(map[string]string{"fill.go": linkOther, "moved.go": fill})
	r.requireEdge("repo/use.go::Use -spawns-> repo/moved.go::Box.Fill")
	r.requireFresh()
}
