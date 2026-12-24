#!/usr/bin/env bash
# What a lost link of an import costs. First: what the running program answers
# to "who uses this package?" before and after a save of the importing file.
# Then: where the imports and calls of a file lead after an index, saves of
# both sides and a new start, in three languages.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d); bad=0
export CGO_CFLAGS="-O2 -g -fno-strict-aliasing" CGO_CXXFLAGS="-O2 -g -fno-strict-aliasing"
cat > "$work/over_time_test.go" <<'END_OF_TEST'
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

// TestImportOverTime prints where the imports and calls of the importing file
// lead after an index, saves of both sides, and a new start on the same store,
// and what a new index of the same files says.
func TestImportOverTime(t *testing.T) {
	type project struct {
		name, file, text, more, library, libraryText, libraryMore string
		fixed                                                     map[string]string
		// The name under which the library's repository is indexed.
		repo string
	}
	goMod := map[string]string{
		"app/go.mod": "module example.org/app\n\ngo 1.22\n\nrequire example.org/lib v1.0.0\n",
		"lib/go.mod": "module example.org/lib\n\ngo 1.22\n",
	}
	const (
		folderText  = "package app\n\nimport \"example.org/lib/names\"\n\nfunc Use() {\n\tfor _, v := range names.All() {\n\t\tv.Hello()\n\t}\n}\n"
		folderMore  = "\nfunc More() {\n\tfor _, v := range names.All() {\n\t\tv.Later()\n\t}\n}\n"
		rootText    = "package app\n\nimport \"example.org/lib\"\n\nfunc Use() {\n\tfor _, v := range lib.All() {\n\t\tv.Hello()\n\t}\n}\n"
		rootMore    = "\nfunc More() {\n\tfor _, v := range lib.All() {\n\t\tv.Later()\n\t}\n}\n"
		declaration = "\n\ntype V struct{}\n\nfunc (V) Hello() {}\n\nfunc (V) Later() {}\n\nfunc All() []V { return nil }\n"
		added       = "\nfunc Added() {}\n"
	)
	for _, tc := range []project{
		{name: "go", file: "app/main.go", text: folderText, more: folderMore, library: "lib/names/names.go", libraryText: "package names" + declaration, libraryMore: added, fixed: goMod, repo: "lib"},
		{name: "go, package in the root", file: "app/main.go", text: rootText, more: rootMore, library: "lib/lib.go", libraryText: "package lib" + declaration, libraryMore: added, fixed: goMod, repo: "lib"},
		{name: "go, repository with another name", file: "app/main.go", text: folderText, more: folderMore, library: "lib/names/names.go", libraryText: "package names" + declaration, libraryMore: added, fixed: goMod, repo: "tools"},
		{name: "go, repository with another name, package in the root", file: "app/main.go", text: rootText, more: rootMore, library: "lib/lib.go", libraryText: "package lib" + declaration, libraryMore: added, fixed: goMod, repo: "tools"},
		{
			name: "python", file: "app/main.py",
			text:    "from names.values import make\n\n\ndef use():\n    for v in make():\n        v.hello()\n",
			more:    "\n\ndef more():\n    for v in make():\n        v.later()\n",
			library: "lib/names/values.py", libraryText: "class V:\n    def hello(self):\n        pass\n\n    def later(self):\n        pass\n\n\ndef make():\n    return []\n",
			libraryMore: "\n\ndef added():\n    pass\n",
			fixed:       map[string]string{"lib/names/__init__.py": ""}, repo: "lib",
		},
		{
			name: "c", file: "app/main.c",
			text:    "#include \"names/values.h\"\n\nvoid use(void) {\n    make();\n}\n",
			more:    "\nvoid more(void) {\n    later();\n}\n",
			library: "lib/names/values.h", libraryText: "static void make(void) {}\n\nstatic void later(void) {}\n",
			libraryMore: "\nstatic void added(void) {}\n", repo: "lib",
		},
	} {
		// "both" saves the importing file first, "library only" never does.
		for _, saveImporter := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s/%v", tc.name, saveImporter), func(t *testing.T) {
				root := t.TempDir()
				put := func(name, text string) string {
					path := filepath.Join(root, filepath.FromSlash(name))
					if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
						t.Fatal(err)
					}
					return path
				}
				for name, text := range tc.fixed {
					put(name, text)
				}
				put(tc.file, tc.text)
				put(tc.library, tc.libraryText)
				entries := []config.RepoEntry{
					{Name: "app", Path: filepath.Join(root, "app"), Workspace: "shared"},
					{Name: tc.repo, Path: filepath.Join(root, "lib"), Workspace: "shared"},
				}
				open := func(idx *Indexer, store graph.Store) *MultiIndexer {
					cfg := &config.GlobalConfig{Repos: entries}
					cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
					if err := cfg.Save(); err != nil {
						t.Fatal(err)
					}
					manager, err := config.NewConfigManager(cfg.ConfigPath())
					if err != nil {
						t.Fatal(err)
					}
					return NewMultiIndexer(store, idx.registry, search.NewNull(), manager, zap.NewNop())
				}
				order := "both saved"
				if !saveImporter {
					order = "only the library saved"
				}
				show := func(store graph.Store, when string) {
					var got []string
					for _, e := range store.AllEdges() {
						if e.FilePath == tc.file && (e.Kind == graph.EdgeImports || e.Kind == graph.EdgeCalls) {
							got = append(got, fmt.Sprintf("%02d %s %s", e.Line, e.Kind, e.To))
						}
					}
					slices.Sort(got)
					fmt.Printf("STATE %s, %s | %s | %s\n", tc.name, order, when, strings.Join(got, "; "))
				}
				idx, store := newSQLiteIndexer(t)
				mi := open(idx, store)
				save := func(repo, path string) {
					if _, err := mi.IncrementalReindexRepo(repo, []string{path}); err != nil {
						t.Fatal(err)
					}
				}
				if _, err := mi.IndexAll(); err != nil {
					t.Fatal(err)
				}
				show(store, "1 index")
				if saveImporter {
					save("app", put(tc.file, tc.text+tc.more))
					show(store, "2 save of the importing file with a new call")
					freshIdx, freshStore := newSQLiteIndexer(t)
					fresh := open(freshIdx, freshStore)
					if _, err := fresh.IndexAll(); err != nil {
						t.Fatal(err)
					}
					show(freshStore, "3 for comparison: new index")
					_ = fresh.Close(context.Background())
				}
				save(tc.repo, put(tc.library, tc.libraryText+tc.libraryMore))
				show(store, "4 save of the library")
				times := map[string]map[string]int64{"app": mi.FileMtimes("app"), tc.repo: mi.FileMtimes(tc.repo)}
				if err := mi.Close(context.Background()); err != nil {
					t.Fatal(err)
				}
				mi = open(idx, store)
				for _, entry := range entries {
					if _, err := mi.ReconcileRepoCtx(t.Context(), entry, times[entry.Name]); err != nil {
						t.Fatal(err)
					}
				}
				if err := mi.RunPreEnrichResolve(t.Context(), nil, nil); err != nil {
					t.Fatal(err)
				}
				if err := mi.RunGlobalResolveContext(t.Context()); err != nil {
					t.Fatal(err)
				}
				show(store, "5 new start")
				save(tc.repo, put(tc.library, tc.libraryText))
				show(store, "6 save of the library after the start")
				_ = mi.Close(context.Background())
			})
		}
	}
}
END_OF_TEST

put() { mkdir -p "$(dirname "$1")"; printf '%b' "$2" > "$1"; }
files() { # folder
	put "$1/app/go.mod" 'module example.org/app\n\ngo 1.22\n\nrequire example.org/lib v1.0.0\n'
	put "$1/app/main.go" 'package app\n\nimport "example.org/lib/names"\n\nfunc Use() {\n\tfor _, v := range names.All() {\n\t\tv.Hello()\n\t}\n}\n'
	put "$1/lib/go.mod" 'module example.org/lib\n\ngo 1.22\n'
	put "$1/lib/names/names.go" 'package names\n\ntype V struct{}\n\nfunc (V) Hello() {}\n\nfunc (V) Later() {}\n\nfunc All() []V { return nil }\n'
	for repo in app lib; do
		git -C "$1/$repo" init -q && git -C "$1/$repo" add -A && git -C "$1/$repo" -c user.name=user -c user.email=user@example.org commit -qm first
	done
}
# The program gets its own home folder, and no Go compiler or network.
gx() { (cd "$home/app" && env -i HOME="$home" USER=user LANG=C.UTF-8 TMPDIR="$home/tmp" PATH=/usr/bin:/bin GOPROXY=off GOTOOLCHAIN=local timeout 120 "$program" "$@"); }
start() { gx daemon start --detach > "$home/start.txt" 2>&1 || { echo "the start failed:"; tail -5 "$home/start.txt"; return 1; }; }
begin() { # folder
	home=$1; mkdir -p "$home/.gortex" "$home/tmp"; files "$home"
	printf 'repos:\n  - path: %s\n    name: app\n    workspace: shared\n  - path: %s\n    name: lib\n    workspace: shared\n' "$home/app" "$home/lib" > "$home/.gortex/config.yaml"
}
call() { gx call "$1" --quiet --format json --index "$home/app" --arg "id=$2"; }
known() { # id: wait until the program knows this symbol
	for _ in $(seq 1 90); do
		[[ $(call get_symbol_source "$1" 2>/dev/null) == *'"source"'* ]] && { sleep 8; return 0; }
		sleep 1
	done
	echo "RESULT $version: $1 never appeared"; bad=1; call get_symbol_source "$1" 2>&1 | head -c 600; return 1
}
ask() { # label
	for tool in find_usages get_dependents; do
		for id in lib/names/names.go lib/names/names.go::V.Hello lib/names/names.go::V.Later; do
			call $tool "$id" > "$home/answer.json" 2> "$home/error.txt"; code=$?
			echo "ANSWER $version | $1 | $tool $id | $(grep -oE '"app/[^"]*"' "$home/answer.json" | sort -u | tr -d '"' | tr '\n' ' ')"
			[ $code = 0 ] || { echo "  exit $code: $(head -c 300 "$home/answer.json") $(head -c 300 "$home/error.txt")"; }
		done
	done
}
more='\nfunc More() {\n\tfor _, v := range names.All() {\n\t\tv.Later()\n\t}\n}\n'

for version in v0.64.14 510da38bbca540e32d0d8d670671d319eb0b9231; do
	name=$(git log -1 --format=%h "$version") || { echo "RESULT $version: no such commit"; bad=1; continue; }
	echo "== $version is $name ($(date +%T))"
	git worktree add -q --detach "$work/$name" "$version" || { bad=1; continue; }
	program=$work/$name.gortex
	(cd "$work/$name" && go build -o "$program" ./cmd/gortex) || { echo "RESULT $version: not built"; bad=1; continue; }

	echo "-- the running program ($(date +%T))"
	begin "$work/$name-home"
	if start && known app/main.go::Use && known lib/names/names.go::All; then
		ask "1 index"
		printf '%b' "$more" >> "$home/app/main.go"
		if known app/main.go::More; then ask "2 save of the importing file with a new call"; fi
		printf '%b' '\nfunc Added() {}\n' >> "$home/lib/names/names.go"
		if known lib/names/names.go::Added; then ask "3 save of the library"; fi
		gx daemon stop > /dev/null 2>&1
		start && known app/main.go::More && ask "4 new start"
	else
		bad=1; gx daemon status 2>&1 | head -30
	fi
	gx daemon stop > /dev/null 2>&1
	begin "$work/$name-new"
	printf '%b' "$more" >> "$home/app/main.go"; printf '%b' '\nfunc Added() {}\n' >> "$home/lib/names/names.go"
	if start && known app/main.go::More && known lib/names/names.go::Added; then ask "5 for comparison: new index"; else bad=1; fi
	gx daemon stop > /dev/null 2>&1

	echo "-- the steps in a test ($(date +%T))"
	cp "$work/over_time_test.go" "$work/$name/internal/indexer/zz_import_over_time_test.go"
	shown=$work/$name.txt; : > "$shown"
	(
		cd "$work/$name/internal/indexer" || exit 2
		go test -vet=off -c -o "$work/$name.test" . || exit 3
		"$work/$name.test" -test.count=2 -test.timeout 10m -test.run '^TestImportOverTime$' > "$shown" 2>&1
	)
	code=$?
	grep '^STATE' "$shown" | sort | uniq -c
	if [ $code != 0 ]; then bad=1; grep -vE 'store_sqlite: |^STATE' "$shown" | tail -40; fi
	echo "RESULT $version: test exit $code"
done

# The changed test without the rule of the cross-repository pass: it has to
# fail at the call that two types of the caller's own repository declare.
version=510da38bbca540e32d0d8d670671d319eb0b9231; tree=$work/$(git log -1 --format=%h "$version")
echo "-- the changed test without the rule ($(date +%T))"
file=internal/resolver/cross_repo.go; test=internal/indexer/save_ambiguous_call_test.go
git show "761bcf8b4dd931d6e011cca8ea93e0b76919f12c:$file" > "$work/without.go" || exit 2
printf '{"Replace":{"%s":"%s"}}' "$tree/$file" "$work/without.go" > "$work/without.json"
line=$(grep -m1 -nF 'require.True(t, graph.IsUnresolvedTarget(got[8])' "$tree/$test" | cut -d: -f1)
if (cd "$tree" && go test -vet=off -c -overlay "$work/without.json" -o "$work/without.test" ./internal/indexer); then
	(cd "$tree/internal/indexer" && "$work/without.test" -test.v -test.timeout 5m -test.run '^TestSaveKeepsCrossRepositoryCalls$') > "$work/without.txt" 2>&1
	code=$?
	grep -E '^ *--- |Error Trace|Messages|imports: |app/main\.go::Use -calls->' "$work/without.txt" | cut -c1-220
	places=$(grep -c "Error Trace:.*save_ambiguous_call_test.go:$line\$" "$work/without.txt")
	others=$(grep 'Error Trace:' "$work/without.txt" | grep -vc "save_ambiguous_call_test.go:$line\$")
	reason=$(grep -c 'bound to app/own/own.go::' "$work/without.txt")
	echo "exit $code; $places failures in line $line (v.Close), $others elsewhere, $reason with the wrong target"
	if [ $code != 0 ] && [ "$places" = 3 ] && [ "$others" = 0 ] && [ "$reason" = 3 ]; then
		echo "RESULT ok   without the rule the changed test fails at v.Close in all three steps"
	else
		echo "RESULT BAD  without the rule the changed test does not fail only at v.Close"; bad=1
	fi
else
	echo "RESULT BAD  the version without the rule was not built"; bad=1
fi
exit $bad
