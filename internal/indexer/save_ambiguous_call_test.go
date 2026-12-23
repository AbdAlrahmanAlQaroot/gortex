//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/parser/languages"
	"github.com/zzet/gortex/internal/search"
)

// ambiguousCallTree is a repository with a call of AddNode on a value of an
// unknown type. Several of its types declare that method, so a whole index
// leaves the call unresolved.
func ambiguousCallTree(t *testing.T, root string) {
	t.Helper()
	writeFile(t, filepath.Join(root, "go.mod"), "module example.com/app\n\ngo 1.22\n")
	writeFileMk(t, filepath.Join(root, "use", "use.go"), "package use\n\nimport \"example.org/missing\"\n\nfunc Use() {\n\tx := missing.New()\n\tx.AddNode()\n}\n")
	writeFileMk(t, filepath.Join(root, "use", "near.go"), "package use\n\ntype near struct{}\n\nfunc (near) AddNode() {}\n\ntype other struct{}\n\nfunc (other) AddNode() {}\n")
	writeFileMk(t, filepath.Join(root, "store", "store.go"), "package store\n\ntype Fake struct{}\n\nfunc (Fake) AddNode() {}\n")
}

func ambiguousCallIndexer(t *testing.T, repos ...config.RepoEntry) (*MultiIndexer, graph.Store) {
	t.Helper()
	cfg := &config.GlobalConfig{Repos: repos}
	cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
	require.NoError(t, cfg.Save())
	manager, err := config.NewConfigManager(cfg.ConfigPath())
	require.NoError(t, err)
	_, store := newSQLiteIndexer(t)
	reg := newTestRegistry()
	reg.Register(languages.NewRazorExtractor())
	reg.Register(languages.NewKotlinExtractor())
	mi := NewMultiIndexer(store, reg, search.NewNull(), manager, zap.NewNop())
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

// A save of a file that declares the method, and a start that resolves the
// whole workspace again, leave the call of an untouched file unresolved.
func TestSaveKeepsAmbiguousMethodCallsUnresolved(t *testing.T) {
	for name, change := range map[string]func(t *testing.T, mi *MultiIndexer, root string){
		"save": func(t *testing.T, mi *MultiIndexer, root string) {
			path := filepath.Join(root, "store", "store.go")
			writeFile(t, path, "package store\n\ntype Fake struct{}\n\nfunc (Fake) AddNode() {}\n\nfunc Added() {}\n")
			_, err := mi.IncrementalReindexRepo("repo", []string{path})
			require.NoError(t, err)
		},
		"save of a new method": func(t *testing.T, mi *MultiIndexer, root string) {
			path := filepath.Join(root, "store", "more.go")
			writeFile(t, path, "package store\n\ntype More struct{}\n\nfunc (More) AddNode() {}\n")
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

			to, called := callTargets(store, "repo/use/use.go::Use")[7]
			require.True(t, called)
			require.True(t, graph.IsUnresolvedTarget(to), "bound to %s", to)
			_, fresh := ambiguousCallIndexer(t, entry)
			require.Equal(t, callRows(fresh), callRows(store))
		})
	}
}

// With two repositories a call into the imported one still binds across, after
// an index and after a save of either side. A method that several types of the
// caller's own repository declare too stays unresolved.
func TestSaveKeepsCrossRepositoryCalls(t *testing.T) {
	app, lib := t.TempDir(), t.TempDir()
	writeFile(t, filepath.Join(app, "go.mod"), "module example.org/app\n\ngo 1.22\n")
	appFile := filepath.Join(app, "main.go")
	appText := "package app\n\nimport \"example.org/lib/names\"\n\nfunc Use() {\n\tfor _, v := range names.All() {\n\t\tv.Hello()\n\t\tv.Close()\n\t}\n}\n"
	writeFile(t, appFile, appText)
	writeFileMk(t, filepath.Join(app, "own", "own.go"), "package own\n\ntype A struct{}\n\nfunc (A) Close() {}\n\ntype B struct{}\n\nfunc (B) Close() {}\n")
	writeFile(t, filepath.Join(lib, "go.mod"), "module example.org/lib\n\ngo 1.22\n")
	libFile := filepath.Join(lib, "names", "names.go")
	libText := "package names\n\ntype V struct{}\n\nfunc (V) Hello() {}\n\nfunc (V) Close() {}\n\nfunc All() []V { return nil }\n"
	writeFileMk(t, libFile, libText)
	repos := []config.RepoEntry{{Name: "app", Path: app, Workspace: "shared"}, {Name: "lib", Path: lib, Workspace: "shared"}}

	mi, store := ambiguousCallIndexer(t, repos...)
	check := func(t *testing.T) {
		t.Helper()
		// The calls below only cross over while the import is linked.
		require.True(t, slices.ContainsFunc(store.GetOutEdges("app/main.go"), func(e *graph.Edge) bool {
			return e.Kind == graph.EdgeImports && strings.HasPrefix(e.To, "lib/names/")
		}))
		got := callTargets(store, "app/main.go::Use")
		require.Equal(t, "lib/names/names.go::All", got[6])
		require.Equal(t, "lib/names/names.go::V.Hello", got[7])
		require.Contains(t, got, 8)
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
		writeFile(t, appFile, appText+"\nfunc Added() {}\n")
		_, err := mi.IncrementalReindexRepo("app", []string{appFile})
		require.NoError(t, err)
		check(t)
	})
}

// Calls into other folders that the main resolver leaves open: a Razor
// component calls another one without an import, and a Kotlin function with
// overloads is several to it. Such a call has its link after a start and after
// a save if one place declares the name, and stays open if two do.
func TestSaveKeepsCallsAcrossFolders(t *testing.T) {
	for name, tc := range map[string]struct {
		page, text, comment string
		others              []string // path, text, ...
		want                map[int]string
	}{
		"razor": {
			"ui/Page.razor", "@code {\n    private Grid grid;\n    private Chart chart;\n\n    private void Use()\n    {\n        grid.Refresh();\n        chart.Reset();\n    }\n}\n", "\n<p>More</p>\n",
			[]string{
				"parts/Grid.razor", "@code {\n    public void Refresh() {}\n\n    public void Reset() {}\n}\n",
				"charts/Chart.razor", "@code {\n    public void Reset() {}\n}\n",
			},
			map[int]string{7: "repo/parts/Grid.razor", 8: "unresolved::"},
		},
		"kotlin": {
			"ui/Page.kt", "package ui\n\nfun use() {\n    refresh(1)\n    reset()\n}\n", "\n// More.\n",
			[]string{
				"parts/Grid.kt", "package parts\n\nclass Grid\n\nfun Grid.refresh(a: Int) {}\n\nfun Grid.refresh(a: Int, b: Int) {}\n\nfun Grid.reset() {}\n",
				"charts/Chart.kt", "package charts\n\nclass Chart {\n    fun reset() {}\n}\n",
			},
			map[int]string{4: "repo/parts/Grid.kt::Grid.refresh", 5: "unresolved::"},
		},
	} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			page := filepath.Join(root, filepath.FromSlash(tc.page))
			writeFileMk(t, page, tc.text)
			for i := 0; i < len(tc.others); i += 2 {
				writeFileMk(t, filepath.Join(root, filepath.FromSlash(tc.others[i])), tc.others[i+1])
			}
			mi, store := ambiguousCallIndexer(t, config.RepoEntry{Name: "repo", Path: root})
			check := func(t *testing.T) {
				t.Helper()
				got := make(map[int]string)
				for _, e := range store.AllEdges() {
					if e.Kind == graph.EdgeCalls && e.FilePath == "repo/"+tc.page {
						got[e.Line] = e.To
					}
				}
				for line, target := range tc.want {
					require.Contains(t, got, line)
					require.True(t, strings.HasPrefix(got[line], target), "line %d is bound to %s", line, got[line])
					require.NotContains(t, got[line], "_L", "only the first overload has no line in its ID")
				}
			}
			t.Run("start", func(t *testing.T) {
				require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
				check(t)
			})
			t.Run("save", func(t *testing.T) {
				writeFile(t, page, tc.text+tc.comment)
				_, err := mi.IncrementalReindexRepo("repo", []string{page})
				require.NoError(t, err)
				check(t)
			})
		})
	}
}
