#!/usr/bin/env bash
# Does a save of a Go file lose the link of its import into another repository?
# For each version: the existing test 20 times, and where the import and the
# calls lead after an index, a save, a second save and a start.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d)
newer=528a8bdb5bf21286e525011af9f7ffc35c844988
cat > "$work/show_test.go" <<'END_OF_TEST'
package indexer

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/search"
)

// TestImportAfterSave prints where the import and the calls of app/main.go
// lead after an index, after a save of the file, and after a start.
func TestImportAfterSave(t *testing.T) {
	put := func(root, name, text string) {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	const require, replace = "\nrequire example.org/lib v1.0.0\n", "\nreplace example.org/lib => ../lib\n"
	for _, tc := range []struct{ name, mod, folder, workspace string }{
		{"not in go.mod", "", "names", "shared"},
		{"required", require, "names", "shared"},
		{"required and replaced", require + replace, "names", "shared"},
		{"required, package in the root", require, "", "shared"},
		{"required, no workspace", require, "names", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			app, lib := filepath.Join(root, "app"), filepath.Join(root, "lib")
			spec, pkg := "example.org/lib", "lib"
			if tc.folder != "" {
				spec, pkg = spec+"/"+tc.folder, tc.folder
			}
			text := fmt.Sprintf("package app\n\nimport %q\n\nfunc Use() {\n\tfor _, v := range %s.All() {\n\t\tv.Hello()\n\t\tv.Close()\n\t}\n}\n", spec, pkg)
			put(app, "go.mod", "module example.org/app\n\ngo 1.22\n"+tc.mod)
			put(app, "main.go", text)
			put(app, "own/own.go", "package own\n\ntype A struct{}\n\nfunc (A) Close() {}\n\ntype B struct{}\n\nfunc (B) Close() {}\n")
			put(lib, "go.mod", "module example.org/lib\n\ngo 1.22\n")
			put(lib, filepath.Join(tc.folder, pkg+".go"), "package "+pkg+"\n\ntype V struct{}\n\nfunc (V) Hello() {}\n\nfunc (V) Close() {}\n\nfunc All() []V { return nil }\n")

			cfg := &config.GlobalConfig{Repos: []config.RepoEntry{{Name: "app", Path: app, Workspace: tc.workspace}, {Name: "lib", Path: lib, Workspace: tc.workspace}}}
			cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
			if err := cfg.Save(); err != nil {
				t.Fatal(err)
			}
			manager, err := config.NewConfigManager(cfg.ConfigPath())
			if err != nil {
				t.Fatal(err)
			}
			_, store := newSQLiteIndexer(t)
			mi := NewMultiIndexer(store, newTestRegistry(), search.NewNull(), manager, zap.NewNop())
			defer func() { _ = mi.Close(context.Background()) }()
			if _, err := mi.IndexAll(); err != nil {
				t.Fatal(err)
			}
			show := func(when string) {
				var got []string
				for _, from := range []string{"app/main.go", "app/main.go::Use"} {
					for _, e := range store.GetOutEdges(from) {
						if e.Kind == graph.EdgeImports || e.Kind == graph.EdgeCalls {
							got = append(got, fmt.Sprintf("%d %s %s", e.Line, e.Kind, e.To))
						}
					}
				}
				slices.Sort(got)
				fmt.Printf("STATE %s | %s | %s\n", tc.name, when, strings.Join(got, "; "))
			}
			show("index")
			put(app, "main.go", text+"\nfunc Added() {}\n")
			if _, err := mi.IncrementalReindexRepo("app", []string{filepath.Join(app, "main.go")}); err != nil {
				t.Fatal(err)
			}
			show("save")
			put(app, "main.go", text+"\nfunc Added() {}\n\nfunc More() {}\n")
			if _, err := mi.IncrementalReindexRepo("app", []string{filepath.Join(app, "main.go")}); err != nil {
				t.Fatal(err)
			}
			show("second save")
			if err := mi.RunPreEnrichResolve(t.Context(), nil, nil); err != nil {
				t.Fatal(err)
			}
			show("start")
		})
	}
}
END_OF_TEST
bad=0
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
for version in 528a8bdb5bf21286e525011af9f7ffc35c844988 a2ad7d668 v0.64.14 d1df8f6fa9e46ec25bdb43c624a78ba0e56c98bc defa434a6 ec1014bfd; do
	name=$(git log -1 --format='%h' "$version") || { echo "RESULT $version: no such commit"; bad=1; continue; }
	echo "== $version is $name, $(git log -1 --format='%cd %s' --date=short "$version") ($(date +%T))"
	tree=$work/$name
	git worktree add -q --detach "$tree" "$version" || { bad=1; continue; }
	cd "$tree/internal/indexer" || exit 2
	cp "$work/show_test.go" zz_import_after_save_test.go
	git show "$newer:internal/indexer/save_ambiguous_call_test.go" > save_ambiguous_call_test.go
	if ! go test -vet=off -c -o "$work/$name.test" . 2> "$work/build.txt"; then
		echo "built without the existing test, because it needs newer code:"; head -5 "$work/build.txt"
		rm save_ambiguous_call_test.go
		go test -vet=off -c -o "$work/$name.test" . || { echo "RESULT $version: not built"; bad=1; cd "$OLDPWD" || exit 2; continue; }
	fi
	"$work/$name.test" -test.count=3 -test.timeout 5m -test.run '^TestImportAfterSave$' > "$work/show.txt" 2>&1 || { bad=1; tail -20 "$work/show.txt"; }
	grep '^STATE' "$work/show.txt" | sort | uniq -c | sed "s/^/$version /"
	"$work/$name.test" -test.v -test.count=20 -test.timeout 15m -test.run '^TestSaveKeepsCrossRepositoryCalls$' > "$work/twenty.txt" 2>&1
	echo "RESULT $version: 20 runs of the existing test:" $(grep -E '^ *--- (PASS|FAIL)' "$work/twenty.txt" | sed -E 's/ \([0-9.]+s\)//; s/TestSaveKeepsCrossRepositoryCalls/whole/; s#whole/##; s/ +--- //; s/--- //' | sort | uniq -c | tr '\n' ',')
	grep -A1 'save_ambiguous_call_test.go:[0-9]*:' "$work/twenty.txt" | grep -o 'save_ambiguous_call_test.go:[0-9]*' | sort | uniq -c
	grep -hE 'bound to|expected|actual  ' "$work/twenty.txt" | sort | uniq -c | sort -rn | head -8
	cd "$OLDPWD" || exit 2
done
exit $bad
