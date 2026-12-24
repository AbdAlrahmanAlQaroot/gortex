set -uo pipefail
cat > /tmp/probe_test.go <<'GOFILE'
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
	"github.com/zzet/gortex/internal/search"
)

var probeFiles = map[string]string{
	"go.mod":                 "module example.org/app\n\ngo 1.24\n",
	"a/typeindex/other.go":   "package typeindex\n\ntype Analyzer struct{}\n\nfunc (a Analyzer) Run() {}\n",
	"b/typeindex/index.go":   "package typeindex\n\ntype Index struct{}\n\nfunc (ix *Index) Object(path, name string) string { return path + name }\n",
	"ssa/ssa.go":             "package ssa\n\ntype Global struct{}\n\nfunc (g *Global) Object() string { return \"\" }\n\ntype Function struct{}\n\nfunc (f *Function) Object() string { return \"\" }\n",
	"a/astutil/enclosing.go": "package astutil\n\nfunc Enclosing() {}\n",
	"b/astutil/util.go":      "package astutil\n\ntype Range struct{ Start, End int }\n\nfunc (r Range) Contains(rng Range) bool { return r.Start <= rng.Start }\n\nfunc Equal(a, b int) bool { return a == b }\n",
	"inspector/cursor.go":    "package inspector\n\ntype Cursor struct{ n int }\n\nfunc (c Cursor) Contains(c2 Cursor) bool { return c.n <= c2.n }\n\nfunc (c Cursor) Child(n int) Cursor { return Cursor{n} }\n\nfunc All() []Cursor { return nil }\n",
	"set/set.go":             "package set\n\ntype Set map[string]bool\n\nfunc (s Set) Contains(e string) bool { return s[e] }\n",
	"use/atomic.go": `package use

import (
	"example.org/app/a/typeindex"
	index2 "example.org/app/b/typeindex"
)

func Atomic(results map[string]any, names []string) {
	typeindex.Analyzer{}.Run()
	index := results["i"].(*index2.Index)
	for _, funcName := range names {
		obj := index.Object("sync/atomic", funcName)
		_ = obj
	}
	// inside
}
`,
	"use/back.go": `package use

import (
	"example.org/app/b/astutil"
	"example.org/app/inspector"
)

func Back() {
	for _, curLoop := range inspector.All() {
		bodyCur := curLoop.Child(1)
		for _, curUse := range inspector.All() {
			if bodyCur.Contains(curUse) {
				continue
			}
			if astutil.Equal(1, 2) && !curLoop.Contains(curUse) {
				continue
			}
		}
	}
	// inside
}
`,
	"list/list.go": `package list

type Package struct{ GoFiles []string }

type Other struct{ GoFiles []string }

func join(a, b []string) []string { return append(a, b...) }

func TypedSecond(p *Package, seen map[string]*Package) {
	prev := seen["x"]
	prev.GoFiles = join(prev.GoFiles, p.GoFiles)
	// inside
}

func TypedFirst(p *Package, seen map[string]*Package) {
	prev := seen["x"]
	prev.GoFiles = join(p.GoFiles, prev.GoFiles)
	// inside
}
`,
}

type probe struct {
	t     *testing.T
	root  string
	types bool
	store graph.Store
	mi    *MultiIndexer
}

func (p *probe) entry() config.RepoEntry {
	return config.RepoEntry{Name: "app", Path: p.root, Workspace: "shared"}
}

func (p *probe) open() {
	cfg := &config.GlobalConfig{Repos: []config.RepoEntry{p.entry()}}
	cfg.SetConfigPath(filepath.Join(p.t.TempDir(), "config.yaml"))
	require.NoError(p.t, cfg.Save())
	manager, err := config.NewConfigManager(cfg.ConfigPath())
	require.NoError(p.t, err)
	mi := NewMultiIndexer(p.store, newTestRegistry(), search.NewNull(), manager, zap.NewNop())
	if p.types {
		mi.SetSemanticManager(goTypesManager(p.t))
	}
	p.t.Cleanup(func() { _ = mi.Close(context.Background()) })
	p.mi = mi
}

func (p *probe) show(title string) {
	fmt.Printf("PROBE == %s\n", title)
	var out []string
	for _, e := range p.store.AllEdges() {
		if !strings.Contains(e.FilePath, "use/") && !strings.Contains(e.FilePath, "list/") {
			continue
		}
		named := false
		for _, name := range []string{"Contains", "Object", "GoFiles"} {
			named = named || strings.Contains(e.To, name)
		}
		if e.Kind == graph.EdgeImports || named && e.Kind != graph.EdgeMemberOf {
			out = append(out, fmt.Sprintf("%s:%d %s %s -> %s | %q type=%v", strings.TrimPrefix(e.FilePath, "app/"), e.Line, e.Kind, strings.TrimPrefix(e.From, "app/"), e.To, e.Origin, e.Meta["receiver_type"]))
		}
	}
	slices.Sort(out)
	for _, l := range out {
		fmt.Println("PROBE    " + l)
	}
}

func newProbe(t *testing.T, types bool, files map[string]string, title string) *probe {
	p := &probe{t: t, root: t.TempDir(), types: types, store: builderOpenStore(t, "probe")}
	for name, text := range files {
		writeFileMk(t, filepath.Join(p.root, filepath.FromSlash(name)), text)
	}
	p.open()
	p.mi.BeginParallelBatch()
	require.NoError(t, p.mi.RunRepositoryTopologyBatch(t.Context(), func(ctx context.Context) error {
		_, err := p.mi.TrackRepoCtx(ctx, p.entry())
		return err
	}))
	require.NoError(t, p.mi.RunPreEnrichResolve(t.Context(), nil, nil))
	if title != "" {
		p.show(title + ": links by name")
	}
	p.mi.RunDeferredPassesAllResult(t.Context())
	p.mi.EndBatch()
	if title != "" {
		p.show(title + ": finished")
	}
	return p
}

func (p *probe) again(files map[string]string, title string) {
	mtimes := p.mi.FileMtimes("app")
	require.NoError(p.t, p.mi.Close(context.Background()))
	for name, text := range files {
		if strings.HasSuffix(name, ".go") {
			bumpMtime(p.t, filepath.Join(p.root, filepath.FromSlash(name)), text+"\n// again\n")
		}
	}
	p.open()
	p.mi.BeginParallelBatch()
	plans := make(map[string]DerivedInvalidationPlan)
	require.NoError(p.t, p.mi.RunRepositoryTopologyBatch(p.t.Context(), func(ctx context.Context) error {
		result, err := p.mi.ReconcileRepoCtx(ctx, p.entry(), mtimes)
		if result != nil {
			fmt.Printf("PROBE == %s: whole=%v stale=%d files=%d\n", title, result.FullRetrack, result.StaleFileCount, len(result.DerivedInvalidation.Files))
			plans["app"] = result.DerivedInvalidation
		}
		return err
	}))
	require.NoError(p.t, p.mi.RunPreEnrichResolveFiles(p.t.Context(), plans["app"].Files, nil))
	p.show(title + ": links by name")
	p.mi.RunDeferredPassesAllResult(p.t.Context())
	p.mi.ResetBatch()
	p.mi.RunIncrementalDerivedPasses(p.t.Context(), plans)
	p.show(title + ": finished")
}

func (p *probe) save(change func(string) string, title string) {
	var paths []string
	for _, name := range []string{"use/atomic.go", "use/back.go", "list/list.go"} {
		path := filepath.Join(p.root, filepath.FromSlash(name))
		bumpMtime(p.t, path, change(probeFiles[name]))
		paths = append(paths, path)
	}
	for _, path := range paths {
		_, err := p.mi.IncrementalReindexRepo("app", []string{path})
		require.NoError(p.t, err)
	}
	p.show(title)
}

func TestProbe(t *testing.T) {
	inside := func(s string) string { return strings.ReplaceAll(s, "// inside", "println(1)") }
	outside := func(s string) string { return s + "\nfunc Added() {}\n" }
	for _, types := range []bool{false, true} {
		name := fmt.Sprintf("type check %v, ", types)
		t.Run(name, func(t *testing.T) {
			newProbe(t, types, probeFiles, name+"new index").again(probeFiles, name+"start reading all files again")
			one := map[string]string{"use/atomic.go": probeFiles["use/atomic.go"], "use/back.go": probeFiles["use/back.go"], "list/list.go": probeFiles["list/list.go"]}
			newProbe(t, types, probeFiles, "").again(one, name+"start reading three files again")
			newProbe(t, types, probeFiles, "").save(outside, name+"save outside the functions")
			newProbe(t, types, probeFiles, "").save(inside, name+"save inside the functions")
			added := func(s string) string {
				if !strings.HasPrefix(s, "package list\n") {
					return s
				}
				return s + "\nfunc AddedSecond(p *Package, seen map[string]*Package) {\n\tprev := seen[\"x\"]\n\tprev.GoFiles = join(prev.GoFiles, p.GoFiles)\n}\n\nfunc AddedFirst(p *Package, seen map[string]*Package) {\n\tprev := seen[\"x\"]\n\tprev.GoFiles = join(p.GoFiles, prev.GoFiles)\n}\n"
			}
			newProbe(t, types, probeFiles, "").save(added, name+"save that adds functions")
		})
	}
}
GOFILE
bad=0
for v in 33b709fcac38af8996b5262ac9a930ccca921aac v0.64.14; do
  git worktree add -q --detach /tmp/$v $v || { bad=1; continue; }
  cp /tmp/probe_test.go /tmp/$v/internal/indexer/zz_probe_test.go
  for rows in as-is; do
    echo "== $(date -u +%T) version $v, links per page of a whole resolve: $rows"
    if [ $rows != as-is ]; then
      sed -i "s/^\tresolvePendingScanPageRows = .*/\tresolvePendingScanPageRows = $rows/" /tmp/$v/internal/resolver/resolver.go
      grep -n "resolvePendingScanPageRows *=" /tmp/$v/internal/resolver/resolver.go
    fi
    (cd /tmp/$v && go test ./internal/indexer/ -count=1 -timeout 15m -run '^TestProbe$' -v > /tmp/$v.txt 2>&1); rc=$?
    echo "exit $rc"; [ $rc = 0 ] || bad=1
    grep '^PROBE' /tmp/$v.txt
    grep -vE '^PROBE|store_sqlite: ' /tmp/$v.txt | tail -30
  done
done
echo "RESULT $bad"
exit $bad
