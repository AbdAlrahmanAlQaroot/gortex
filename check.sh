#!/usr/bin/env bash
# Calls by name inside one repository, and the dependencies of a saved go.mod.
# PART 1: every test of internal/resolver, and the linter for both packages.
# PART 2: the tests of the changed test files of internal/indexer, and the
#         other go.mod tests there.
# PART 3: each new test fails when its fix is taken out (go build -overlay).
# PART 4: calls by name, before the change and now: which of them are linked in
#         small projects of many languages, and in public projects.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d)
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
bad=0

# old NAME COMMIT FILE...: overlay NAME has the files as they were at COMMIT.
old() {
	local name=$1 commit=$2 separator='' file
	shift 2
	{
		printf '{"Replace":{'
		for file in "$@"; do
			mkdir -p "$work/$name/$(dirname "$file")"
			git show "$commit:$file" > "$work/$name/$file" || exit 2
			printf '%s"%s":"%s"' "$separator" "$PWD/$file" "$work/$name/$file"
			separator=,
		done
		printf '}}'
	} > "$work/$name.json"
}

# edit NAME FILE TEXT REPLACEMENT: overlay NAME has FILE with TEXT, which it
# must have exactly once, replaced.
edit() {
	mkdir -p "$work/$1/$(dirname "$2")"
	python3 - "$2" "$work/$1/$2" "$3" "$4" <<'PY' || exit 2
import sys
source, target, text, replacement = sys.argv[1:]
data = open(source, encoding="utf-8").read()
if data.count(text) != 1:
    sys.exit(f"{source}: the text occurs {data.count(text)} times")
open(target, "w", encoding="utf-8").write(data.replace(text, replacement))
PY
	printf '{"Replace":{"%s":"%s"}}' "$PWD/$2" "$work/$1/$2" > "$work/$1.json"
}

# run WANT BINARY PACKAGE TEST: runs one test in its own process. WANT is
# passes, fails, or any (then the outcome is only reported).
run() {
	local want=$1 binary=$2 package=$3 test=$4 got='did not run' code log="$work/run.log"
	(cd "$package" && "$binary" -test.run "^$test\$" -test.v -test.count=1 -test.timeout=15m) > "$log" 2>&1
	code=$?
	if grep -q "^--- FAIL: $test " "$log"; then
		got=fails
	elif [ $code = 0 ] && grep -q "^--- PASS: $test " "$log"; then
		got=passes
	fi
	local mark=ok
	if [ "$want" = any ]; then
		mark=info
	elif [ "$got" != "$want" ]; then
		mark=BAD
		bad=1
	fi
	printf 'RESULT %-4s %-24s %-7s %s %s\n' "$mark" "$label" "$got" "$package" "$test"
	if [ "$got" != passes ]; then
		grep -nE '^ *--- FAIL|Error:|Error Trace|Messages:|_test\.go:[0-9]+: |^panic|not equal|expected *:|actual *:' "$log" | head -40
		echo "::group::full output of $test"
		head -n 1500 "$log"
		echo "::endgroup::"
	fi
}

# with PACKAGE TEST...: the tests pass with the fix.
with() {
	local package=$1 test
	shift
	label='with the fix'
	echo "== building $package with the fix ($(date -u +%T))"
	if ! go test -c "${flags[@]}" -o "$work/with.test" "$package"; then
		echo "RESULT BAD  the build failed: $package"
		bad=1
		return
	fi
	for test in "$@"; do run passes "$work/with.test" "$package" "$test"; done
}

# without NAME PACKAGE TEST...: the tests fail with overlay NAME. A test
# written as any:TEST is only reported.
without() {
	local name=$1 package=$2 test want
	shift 2
	label="without $name"
	echo "== building $package without $name ($(date -u +%T))"
	if ! go test -c "${flags[@]}" -overlay "$work/$name.json" -o "$work/without.test" "$package"; then
		echo "RESULT BAD  the build failed: $package without $name"
		bad=1
		return
	fi
	for test in "$@"; do
		want=fails
		case $test in any:*) want=any ;; esac
		run "$want" "$work/without.test" "$package" "${test#any:}"
	done
}

# all PACKAGE: every test of the package, in one process.
all() {
	local package=$1 log="$work/all.log" code
	echo "== building $package ($(date -u +%T))"
	if ! go test -c "${flags[@]}" -o "$work/all.test" "$package"; then
		echo "RESULT BAD  the build failed: $package"
		bad=1
		return
	fi
	echo "== running $package ($(date -u +%T))"
	(cd "$package" && "$work/all.test" -test.v -test.count=1 -test.timeout=75m) > "$log" 2>&1
	code=$?
	[ $code = 0 ] || bad=1
	printf 'RESULT %-4s %s: exit %s, %s passed, %s failed, %s skipped (%s)\n' "$([ $code = 0 ] && echo ok || echo BAD)" "$package" $code \
		"$(grep -c '^--- PASS' "$log")" "$(grep -c '^--- FAIL' "$log")" "$(grep -c '^--- SKIP' "$log")" "$(date -u +%T)"
	if [ $code != 0 ]; then
		grep -nE '^ *--- FAIL|^panic|^fatal|DATA RACE' "$log" | head -60
		grep -nE 'Error:|Error Trace|Messages:|_test\.go:[0-9]+: |expected *:|actual *:' "$log" | head -200
		echo "::group::end of the output"
		tail -n 400 "$log"
		echo "::endgroup::"
	fi
}

# tests FILE...: the names of the tests in these files.
tests() { grep -hoE '^func Test[A-Za-z0-9_]+' "$@" | sed 's/^func //'; }

package=./internal/indexer
case ${PART:-0} in
1)
	all ./internal/resolver
	# The linter in the version that ci.yml pins. With the flags of the tests it
	# finds the other packages in the build cache.
	version=2.14.0
	linter=golangci-lint-$version-linux-amd64
	url=https://github.com/golangci/golangci-lint/releases/download/v$version
	if curl -fsSL "$url/$linter.tar.gz" -o "$work/$linter.tar.gz" && curl -fsSL "$url/golangci-lint-$version-checksums.txt" -o "$work/sums.txt" &&
		(cd "$work" && grep " $linter.tar.gz\$" sums.txt | sha256sum -c - && tar -xzf "$linter.tar.gz"); then
		if GOFLAGS="${flags[*]}" "$work/$linter/golangci-lint" run --timeout=30m ./internal/resolver/... ./internal/indexer/...; then
			echo "RESULT ok   golangci-lint for internal/resolver and internal/indexer ($(date -u +%T))"
		else
			echo "RESULT BAD  golangci-lint for internal/resolver and internal/indexer"
			bad=1
		fi
	else
		echo "RESULT BAD  the linter could not be fetched"
		bad=1
	fi
	exit $bad
	;;
2)
	mapfile -t names < <(cd internal/indexer && tests save_ambiguous_call_test.go gomod_save_dependencies_test.go \
		deferred_gomod_test.go builder_gomod_delta_test.go repository_teardown_batch_gomod_test.go)
	with "$package" "${names[@]}"
	exit $bad
	;;
3)
	# The workspace and the project of a dependency that a save restores.
	old workspace 177a3f59651e4151d5315b8626f9d6e852c0774a internal/indexer/indexer.go
	# Of several declarations of a name none is taken.
	old rule 761bcf8b4dd931d6e011cca8ea93e0b76919f12c internal/resolver/cross_repo.go
	# The only declaration of a name keeps its link.
	old exception 177a3f59651e4151d5315b8626f9d6e852c0774a internal/resolver/cross_repo.go
	without workspace "$package" TestSavedGoModKeepsItsDependencies
	without rule "$package" TestSaveKeepsAmbiguousMethodCallsUnresolved TestSaveKeepsCrossRepositoryCalls TestSaveKeepsRazorCallsAcrossFolders
	without exception "$package" TestSaveKeepsRazorCallsAcrossFolders
	without rule ./internal/resolver TestCrossRepoResolveAll_SameRepoNameStaysUnresolved TestCrossRepoResolveAll_SameRepoMethodNameStaysUnresolved TestCrossRepoResolveAll_OnlyDeclarationGetsItsLink
	without exception ./internal/resolver TestCrossRepoResolveAll_OnlyDeclarationGetsItsLink TestCrossRepo_RazorCallerKeepsNameFallback TestJSTSRenamedImportPreservesSameRepoCall
	exit $bad
	;;
4) ;;
*)
	echo "PART is 1, 2, 3 or 4"
	exit 2
	;;
esac

changed=internal/resolver/cross_repo.go # "before" is the version that takes the first declaration

cat > internal/indexer/call_links_check_test.go <<'GO'
//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	"go.uber.org/zap"

	"github.com/zzet/gortex/internal/config"
	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/parser"
	"github.com/zzet/gortex/internal/parser/languages"
	"github.com/zzet/gortex/internal/search"
)

func callLinksIndexer(t *testing.T, repos ...config.RepoEntry) (*MultiIndexer, graph.Store) {
	t.Helper()
	cfg := &config.GlobalConfig{Repos: repos}
	cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
	require.NoError(t, cfg.Save())
	manager, err := config.NewConfigManager(cfg.ConfigPath())
	require.NoError(t, err)
	_, store := newSQLiteIndexer(t)
	reg := parser.NewRegistry()
	languages.RegisterAll(reg)
	mi := NewMultiIndexer(store, reg, search.NewNull(), manager, zap.NewNop())
	t.Cleanup(func() { _ = mi.Close(context.Background()) })
	_, err = mi.IndexAll()
	require.NoError(t, err)
	return mi, store
}

func callLinksTracked(t *testing.T, entry config.RepoEntry) (*MultiIndexer, graph.Store) {
	t.Helper()
	mi, store := callLinksIndexer(t)
	_, err := mi.TrackRepoCtx(t.Context(), entry)
	require.NoError(t, err)
	return mi, store
}

// callLinksCase is one repository. The first file calls, by name only:
//
//	refreshNear, computeNear    one declaration, in the caller's folder
//	refreshStore, computeTotal  one declaration, in another folder
//	refreshMany, computeMany    two declarations, in two other folders
type callLinksCase struct {
	name  string
	files []string // path, text, path, text, ...
}

var callLinksCases = []callLinksCase{
	{"go", []string{
		"ui/page.go", "package ui\n\nimport \"example.org/missing\"\n\nfunc Use() {\n\tx := missing.New()\n\tx.refreshNear()\n\tx.refreshStore()\n\tx.refreshMany()\n\tcomputeNear()\n\tcomputeTotal()\n\tcomputeMany()\n}\n",
		"ui/near.go", "package ui\n\ntype Near struct{}\n\nfunc (Near) refreshNear() {}\n\nfunc computeNear() {}\n",
		"store/store.go", "package store\n\ntype Store struct{}\n\nfunc (Store) refreshStore() {}\n\nfunc (Store) refreshMany() {}\n\nfunc computeTotal() {}\n\nfunc computeMany() {}\n",
		"more/more.go", "package more\n\ntype More struct{}\n\nfunc (More) refreshMany() {}\n\nfunc computeMany() {}\n",
	}},
	{"typescript", []string{
		"ui/page.ts", "export function use(x: any) {\n  x.refreshNear();\n  x.refreshStore();\n  x.refreshMany();\n  computeNear();\n  computeTotal();\n  computeMany();\n}\n",
		"ui/near.ts", "class Near {\n  refreshNear() {}\n}\n\nfunction computeNear() {}\n",
		"store/store.ts", "class Store {\n  refreshStore() {}\n  refreshMany() {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/more.ts", "class More {\n  refreshMany() {}\n}\n\nfunction computeMany() {}\n",
	}},
	{"javascript", []string{
		"ui/page.js", "function use(x) {\n  x.refreshNear();\n  x.refreshStore();\n  x.refreshMany();\n  computeNear();\n  computeTotal();\n  computeMany();\n}\n",
		"ui/near.js", "class Near {\n  refreshNear() {}\n}\n\nfunction computeNear() {}\n",
		"store/store.js", "class Store {\n  refreshStore() {}\n  refreshMany() {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/more.js", "class More {\n  refreshMany() {}\n}\n\nfunction computeMany() {}\n",
	}},
	{"vue", []string{
		"ui/Page.vue", "<template>\n  <div />\n</template>\n\n<script>\nexport default {\n  methods: {\n    use(x) {\n      x.refreshNear();\n      x.refreshStore();\n      x.refreshMany();\n      computeNear();\n      computeTotal();\n      computeMany();\n    },\n  },\n};\n</script>\n",
		"ui/near.js", "class Near {\n  refreshNear() {}\n}\n\nfunction computeNear() {}\n",
		"store/store.js", "class Store {\n  refreshStore() {}\n  refreshMany() {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/more.js", "class More {\n  refreshMany() {}\n}\n\nfunction computeMany() {}\n",
	}},
	{"svelte", []string{
		"ui/Page.svelte", "<script>\n  export let x;\n\n  function use() {\n    x.refreshNear();\n    x.refreshStore();\n    x.refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n  }\n</script>\n\n<button on:click={use}>Go</button>\n",
		"ui/near.js", "class Near {\n  refreshNear() {}\n}\n\nfunction computeNear() {}\n",
		"store/store.js", "class Store {\n  refreshStore() {}\n  refreshMany() {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/more.js", "class More {\n  refreshMany() {}\n}\n\nfunction computeMany() {}\n",
	}},
	{"python", []string{
		"ui/page.py", "def use(x):\n    x.refreshNear()\n    x.refreshStore()\n    x.refreshMany()\n    computeNear()\n    computeTotal()\n    computeMany()\n",
		"ui/near.py", "class Near:\n    def refreshNear(self):\n        pass\n\n\ndef computeNear():\n    pass\n",
		"store/store.py", "class Store:\n    def refreshStore(self):\n        pass\n\n    def refreshMany(self):\n        pass\n\n\ndef computeTotal():\n    pass\n\n\ndef computeMany():\n    pass\n",
		"more/more.py", "class More:\n    def refreshMany(self):\n        pass\n\n\ndef computeMany():\n    pass\n",
	}},
	{"ruby", []string{
		"ui/page.rb", "class Page\n  def use(x)\n    x.refreshNear\n    x.refreshStore\n    x.refreshMany\n    computeNear()\n    computeTotal()\n    computeMany()\n  end\nend\n",
		"ui/near.rb", "class Near\n  def refreshNear\n  end\nend\n\ndef computeNear\nend\n",
		"store/store.rb", "class Store\n  def refreshStore\n  end\n\n  def refreshMany\n  end\nend\n\ndef computeTotal\nend\n\ndef computeMany\nend\n",
		"more/more.rb", "class More\n  def refreshMany\n  end\nend\n\ndef computeMany\nend\n",
	}},
	{"java", []string{
		"ui/Page.java", "package app.ui;\n\nclass Page {\n  void use(Object x) {\n    x.refreshNear();\n    x.refreshStore();\n    x.refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n  }\n}\n",
		"ui/Near.java", "package app.ui;\n\nclass Near {\n  void refreshNear() {}\n\n  static void computeNear() {}\n}\n",
		"store/Store.java", "package app.store;\n\nclass Store {\n  void refreshStore() {}\n\n  void refreshMany() {}\n\n  static void computeTotal() {}\n\n  static void computeMany() {}\n}\n",
		"more/More.java", "package app.more;\n\nclass More {\n  void refreshMany() {}\n\n  static void computeMany() {}\n}\n",
	}},
	{"kotlin", []string{
		"ui/Page.kt", "package app.ui\n\nfun use(x: Any) {\n  x.refreshNear()\n  x.refreshStore()\n  x.refreshMany()\n  computeNear()\n  computeTotal()\n  computeMany()\n}\n",
		"ui/Near.kt", "package app.ui\n\nclass Near {\n  fun refreshNear() {}\n}\n\nfun computeNear() {}\n",
		"store/Store.kt", "package app.store\n\nclass Store {\n  fun refreshStore() {}\n  fun refreshMany() {}\n}\n\nfun computeTotal() {}\n\nfun computeMany() {}\n",
		"more/More.kt", "package app.more\n\nclass More {\n  fun refreshMany() {}\n}\n\nfun computeMany() {}\n",
	}},
	{"scala", []string{
		"ui/Page.scala", "package app.ui\n\nobject Page {\n  def use(x: Any): Unit = {\n    x.refreshNear()\n    x.refreshStore()\n    x.refreshMany()\n    computeNear()\n    computeTotal()\n    computeMany()\n  }\n}\n",
		"ui/Near.scala", "package app.ui\n\nclass Near {\n  def refreshNear(): Unit = {}\n}\n\ndef computeNear(): Unit = {}\n",
		"store/Store.scala", "package app.store\n\nclass Store {\n  def refreshStore(): Unit = {}\n  def refreshMany(): Unit = {}\n}\n\ndef computeTotal(): Unit = {}\n\ndef computeMany(): Unit = {}\n",
		"more/More.scala", "package app.more\n\nclass More {\n  def refreshMany(): Unit = {}\n}\n\ndef computeMany(): Unit = {}\n",
	}},
	{"rust", []string{
		"ui/page.rs", "pub fn use_it(x: Thing) {\n    x.refreshNear();\n    x.refreshStore();\n    x.refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.rs", "pub struct Near;\n\nimpl Near {\n    pub fn refreshNear(&self) {}\n}\n\npub fn computeNear() {}\n",
		"store/store.rs", "pub struct Store;\n\nimpl Store {\n    pub fn refreshStore(&self) {}\n    pub fn refreshMany(&self) {}\n}\n\npub fn computeTotal() {}\n\npub fn computeMany() {}\n",
		"more/more.rs", "pub struct More;\n\nimpl More {\n    pub fn refreshMany(&self) {}\n}\n\npub fn computeMany() {}\n",
	}},
	{"php", []string{
		"ui/page.php", "<?php\n\nfunction useIt($x)\n{\n    $x->refreshNear();\n    $x->refreshStore();\n    $x->refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.php", "<?php\n\nclass Near\n{\n    public function refreshNear() {}\n}\n\nfunction computeNear() {}\n",
		"store/store.php", "<?php\n\nclass Store\n{\n    public function refreshStore() {}\n\n    public function refreshMany() {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/more.php", "<?php\n\nclass More\n{\n    public function refreshMany() {}\n}\n\nfunction computeMany() {}\n",
	}},
	{"csharp", []string{
		"ui/Page.cs", "namespace App.Ui\n{\n    public class Page\n    {\n        public void Use(dynamic x)\n        {\n            x.refreshNear();\n            x.refreshStore();\n            x.refreshMany();\n            computeNear();\n            computeTotal();\n            computeMany();\n        }\n    }\n}\n",
		"ui/Near.cs", "namespace App.Ui\n{\n    public class Near\n    {\n        public void refreshNear() {}\n\n        public static void computeNear() {}\n    }\n}\n",
		"store/Store.cs", "namespace App.Data\n{\n    public class Store\n    {\n        public void refreshStore() {}\n\n        public void refreshMany() {}\n\n        public static void computeTotal() {}\n\n        public static void computeMany() {}\n    }\n}\n",
		"more/More.cs", "namespace App.More\n{\n    public class More\n    {\n        public void refreshMany() {}\n\n        public static void computeMany() {}\n    }\n}\n",
	}},
	{"razor", []string{
		"ui/Page.razor", "<Near @ref=\"near\" />\n<Store @ref=\"store\" />\n\n@code {\n    private Near near;\n    private Store store;\n    private dynamic x;\n\n    private void Use()\n    {\n        near.refreshNear();\n        store.refreshStore();\n        x.refreshMany();\n        computeNear();\n        computeTotal();\n        computeMany();\n    }\n}\n",
		"ui/Near.razor", "<p>Near</p>\n\n@code {\n    public void refreshNear() {}\n\n    public static void computeNear() {}\n}\n",
		"store/Store.razor", "<p>Store</p>\n\n@code {\n    public void refreshStore() {}\n\n    public void refreshMany() {}\n\n    public static void computeTotal() {}\n\n    public static void computeMany() {}\n}\n",
		"more/More.razor", "<p>More</p>\n\n@code {\n    public void refreshMany() {}\n\n    public static void computeMany() {}\n}\n",
	}},
	{"razor-using", []string{
		"ui/Page.razor", "@using App.store\n\n<Near @ref=\"near\" />\n<Store @ref=\"store\" />\n\n@code {\n    private Near near;\n    private Store store;\n    private dynamic x;\n\n    private void Use()\n    {\n        near.refreshNear();\n        store.refreshStore();\n        x.refreshMany();\n        computeNear();\n        computeTotal();\n        computeMany();\n    }\n}\n",
		"ui/Near.razor", "<p>Near</p>\n\n@code {\n    public void refreshNear() {}\n\n    public static void computeNear() {}\n}\n",
		"store/Store.razor", "<p>Store</p>\n\n@code {\n    public void refreshStore() {}\n\n    public void refreshMany() {}\n\n    public static void computeTotal() {}\n\n    public static void computeMany() {}\n}\n",
		"more/More.razor", "<p>More</p>\n\n@code {\n    public void refreshMany() {}\n\n    public static void computeMany() {}\n}\n",
	}},
	{"razor-to-csharp", []string{
		"ui/Page.razor", "@inject Store store\n\n@code {\n    private Near near;\n    private dynamic x;\n\n    private void Use()\n    {\n        near.refreshNear();\n        store.refreshStore();\n        x.refreshMany();\n        computeNear();\n        computeTotal();\n        computeMany();\n    }\n}\n",
		"ui/Near.cs", "namespace App.Ui\n{\n    public class Near\n    {\n        public void refreshNear() {}\n\n        public static void computeNear() {}\n    }\n}\n",
		"store/Store.cs", "namespace App.Data\n{\n    public class Store\n    {\n        public void refreshStore() {}\n\n        public void refreshMany() {}\n\n        public static void computeTotal() {}\n\n        public static void computeMany() {}\n    }\n}\n",
		"more/More.cs", "namespace App.More\n{\n    public class More\n    {\n        public void refreshMany() {}\n\n        public static void computeMany() {}\n    }\n}\n",
	}},
	{"fsharp", []string{
		"ui/Page.fs", "module Page\n\nlet useIt x =\n    x.refreshNear()\n    x.refreshStore()\n    x.refreshMany()\n    computeNear ()\n    computeTotal ()\n    computeMany ()\n",
		"ui/Near.fs", "module Near\n\ntype Near() =\n    member this.refreshNear() = ()\n\nlet computeNear () = ()\n",
		"store/Store.fs", "module Store\n\ntype Store() =\n    member this.refreshStore() = ()\n    member this.refreshMany() = ()\n\nlet computeTotal () = ()\n\nlet computeMany () = ()\n",
		"more/More.fs", "module More\n\ntype More() =\n    member this.refreshMany() = ()\n\nlet computeMany () = ()\n",
	}},
	{"swift", []string{
		"ui/Page.swift", "class Page {\n    func use(x: Thing) {\n        x.refreshNear()\n        x.refreshStore()\n        x.refreshMany()\n        computeNear()\n        computeTotal()\n        computeMany()\n    }\n}\n",
		"ui/Near.swift", "class Near {\n    func refreshNear() {}\n}\n\nfunc computeNear() {}\n",
		"store/Store.swift", "class Store {\n    func refreshStore() {}\n    func refreshMany() {}\n}\n\nfunc computeTotal() {}\n\nfunc computeMany() {}\n",
		"more/More.swift", "class More {\n    func refreshMany() {}\n}\n\nfunc computeMany() {}\n",
	}},
	{"objc", []string{
		"ui/Page.m", "#import \"../include/Store.h\"\n\n@implementation Page\n\n- (void)use:(id)x {\n    [x refreshNear];\n    [x refreshStore];\n    [x refreshMany];\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n\n@end\n",
		"ui/Near.m", "#import \"../include/Store.h\"\n\n@implementation Near\n\n- (void)refreshNear {\n}\n\n@end\n\nvoid computeNear(void) {\n}\n",
		"store/Store.m", "#import \"../include/Store.h\"\n\n@implementation Store\n\n- (void)refreshStore {\n}\n\n- (void)refreshMany {\n}\n\n@end\n\nvoid computeTotal(void) {\n}\n\nvoid computeMany(void) {\n}\n",
		"more/More.m", "#import \"../include/Store.h\"\n\n@implementation More\n\n- (void)refreshMany {\n}\n\n@end\n\nvoid computeMany(void) {\n}\n",
		"include/Store.h", "#import <Foundation/Foundation.h>\n\n@interface Store : NSObject\n@end\n\n@interface Near : NSObject\n@end\n\n@interface More : NSObject\n@end\n\n@interface Page : NSObject\n@end\n",
	}},
	{"c", []string{
		"ui/page.c", "#include \"../include/store.h\"\n\nvoid use(void) {\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.c", "#include \"../include/store.h\"\n\nvoid computeNear(void) {\n}\n",
		"store/store.c", "#include \"../include/store.h\"\n\nvoid computeTotal(void) {\n}\n\nvoid computeMany(void) {\n}\n",
		"more/more.c", "#include \"../include/store.h\"\n\nvoid computeMany(void) {\n}\n",
		"include/store.h", "void computeNear(void);\nvoid computeTotal(void);\nvoid computeMany(void);\n",
	}},
	{"cpp", []string{
		"ui/page.cpp", "#include \"../include/store.h\"\n\nvoid use(Thing* x) {\n    x->refreshNear();\n    x->refreshStore();\n    x->refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.cpp", "#include \"../include/store.h\"\n\nvoid Near::refreshNear() {\n}\n\nvoid computeNear() {\n}\n",
		"store/store.cpp", "#include \"../include/store.h\"\n\nvoid Store::refreshStore() {\n}\n\nvoid Store::refreshMany() {\n}\n\nvoid computeTotal() {\n}\n\nvoid computeMany() {\n}\n",
		"more/more.cpp", "#include \"../include/store.h\"\n\nvoid More::refreshMany() {\n}\n\nvoid computeMany() {\n}\n",
		"include/store.h", "class Near;\nclass Store;\nclass More;\n\nvoid computeNear();\nvoid computeTotal();\nvoid computeMany();\n",
	}},
	{"dart", []string{
		"ui/page.dart", "void use(dynamic x) {\n  x.refreshNear();\n  x.refreshStore();\n  x.refreshMany();\n  computeNear();\n  computeTotal();\n  computeMany();\n}\n",
		"ui/near.dart", "class Near {\n  void refreshNear() {}\n}\n\nvoid computeNear() {}\n",
		"store/store.dart", "class Store {\n  void refreshStore() {}\n  void refreshMany() {}\n}\n\nvoid computeTotal() {}\n\nvoid computeMany() {}\n",
		"more/more.dart", "class More {\n  void refreshMany() {}\n}\n\nvoid computeMany() {}\n",
	}},
	{"lua", []string{
		"ui/page.lua", "local function use(x)\n  x:refreshNear()\n  x:refreshStore()\n  x:refreshMany()\n  computeNear()\n  computeTotal()\n  computeMany()\nend\n",
		"ui/near.lua", "Near = {}\n\nfunction Near:refreshNear()\nend\n\nfunction computeNear()\nend\n",
		"store/store.lua", "Store = {}\n\nfunction Store:refreshStore()\nend\n\nfunction Store:refreshMany()\nend\n\nfunction computeTotal()\nend\n\nfunction computeMany()\nend\n",
		"more/more.lua", "More = {}\n\nfunction More:refreshMany()\nend\n\nfunction computeMany()\nend\n",
	}},
	{"luau", []string{
		"ui/page.luau", "local function use(x)\n  x:refreshNear()\n  x:refreshStore()\n  x:refreshMany()\n  computeNear()\n  computeTotal()\n  computeMany()\nend\n",
		"ui/near.luau", "Near = {}\n\nfunction Near:refreshNear()\nend\n\nfunction computeNear()\nend\n",
		"store/store.luau", "Store = {}\n\nfunction Store:refreshStore()\nend\n\nfunction Store:refreshMany()\nend\n\nfunction computeTotal()\nend\n\nfunction computeMany()\nend\n",
		"more/more.luau", "More = {}\n\nfunction More:refreshMany()\nend\n\nfunction computeMany()\nend\n",
	}},
	{"elixir", []string{
		"ui/page.ex", "defmodule Page do\n  def use_it(x) do\n    Near.refreshNear(x)\n    Store.refreshStore(x)\n    x.refreshMany(x)\n    computeNear()\n    computeTotal()\n    computeMany()\n  end\nend\n",
		"ui/near.ex", "defmodule Near do\n  def refreshNear(x) do\n    x\n  end\n\n  def computeNear() do\n    :ok\n  end\nend\n",
		"store/store.ex", "defmodule Store do\n  def refreshStore(x) do\n    x\n  end\n\n  def refreshMany(x) do\n    x\n  end\n\n  def computeTotal() do\n    :ok\n  end\n\n  def computeMany() do\n    :ok\n  end\nend\n",
		"more/more.ex", "defmodule More do\n  def refreshMany(x) do\n    x\n  end\n\n  def computeMany() do\n    :ok\n  end\nend\n",
	}},
	{"erlang", []string{
		"ui/page.erl", "-module(page).\n-export([use_it/1]).\n\nuse_it(X) ->\n    near:refreshNear(X),\n    store:refreshStore(X),\n    X:refreshMany(X),\n    computeNear(),\n    computeTotal(),\n    computeMany().\n",
		"ui/near.erl", "-module(near).\n-export([refreshNear/1, computeNear/0]).\n\nrefreshNear(X) -> X.\n\ncomputeNear() -> ok.\n",
		"store/store.erl", "-module(store).\n-export([refreshStore/1, refreshMany/1, computeTotal/0, computeMany/0]).\n\nrefreshStore(X) -> X.\n\nrefreshMany(X) -> X.\n\ncomputeTotal() -> ok.\n\ncomputeMany() -> ok.\n",
		"more/more.erl", "-module(more).\n-export([refreshMany/1, computeMany/0]).\n\nrefreshMany(X) -> X.\n\ncomputeMany() -> ok.\n",
	}},
	{"gdscript", []string{
		"ui/page.gd", "extends Node\n\nfunc use(x):\n\tx.refreshNear()\n\tx.refreshStore()\n\tx.refreshMany()\n\tcomputeNear()\n\tcomputeTotal()\n\tcomputeMany()\n",
		"ui/near.gd", "class_name Near\nextends Node\n\nfunc refreshNear():\n\tpass\n\nfunc computeNear():\n\tpass\n",
		"store/store.gd", "class_name Store\nextends Node\n\nfunc refreshStore():\n\tpass\n\nfunc refreshMany():\n\tpass\n\nfunc computeTotal():\n\tpass\n\nfunc computeMany():\n\tpass\n",
		"more/more.gd", "class_name More\nextends Node\n\nfunc refreshMany():\n\tpass\n\nfunc computeMany():\n\tpass\n",
	}},
	{"bash", []string{
		"ui/page.sh", "#!/bin/bash\nsource ../store/store.sh\n\nuse() {\n  computeNear\n  computeTotal\n  computeMany\n}\n",
		"ui/near.sh", "#!/bin/bash\n\ncomputeNear() {\n  echo near\n}\n",
		"store/store.sh", "#!/bin/bash\n\ncomputeTotal() {\n  echo total\n}\n\ncomputeMany() {\n  echo many\n}\n",
		"more/more.sh", "#!/bin/bash\n\ncomputeMany() {\n  echo many\n}\n",
	}},
	{"powershell", []string{
		"ui/page.ps1", "function Use-It($x) {\n    $x.refreshNear()\n    $x.refreshStore()\n    $x.refreshMany()\n    computeNear\n    computeTotal\n    computeMany\n}\n",
		"ui/near.ps1", "class Near {\n    [void] refreshNear() {}\n}\n\nfunction computeNear {\n}\n",
		"store/store.ps1", "class Store {\n    [void] refreshStore() {}\n    [void] refreshMany() {}\n}\n\nfunction computeTotal {\n}\n\nfunction computeMany {\n}\n",
		"more/more.ps1", "class More {\n    [void] refreshMany() {}\n}\n\nfunction computeMany {\n}\n",
	}},
	{"perl", []string{
		"ui/page.pl", "use strict;\n\nsub use_it {\n    my ($x) = @_;\n    $x->refreshNear();\n    $x->refreshStore();\n    $x->refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.pl", "use strict;\n\nsub refreshNear {\n    return 1;\n}\n\nsub computeNear {\n    return 1;\n}\n",
		"store/store.pl", "use strict;\n\nsub refreshStore {\n    return 1;\n}\n\nsub refreshMany {\n    return 1;\n}\n\nsub computeTotal {\n    return 1;\n}\n\nsub computeMany {\n    return 1;\n}\n",
		"more/more.pl", "use strict;\n\nsub refreshMany {\n    return 1;\n}\n\nsub computeMany {\n    return 1;\n}\n",
	}},
	{"r", []string{
		"ui/page.R", "use_it <- function(x) {\n  x$refreshNear()\n  x$refreshStore()\n  x$refreshMany()\n  computeNear()\n  computeTotal()\n  computeMany()\n}\n",
		"ui/near.R", "refreshNear <- function() {\n  1\n}\n\ncomputeNear <- function() {\n  1\n}\n",
		"store/store.R", "refreshStore <- function() {\n  1\n}\n\nrefreshMany <- function() {\n  1\n}\n\ncomputeTotal <- function() {\n  1\n}\n\ncomputeMany <- function() {\n  1\n}\n",
		"more/more.R", "refreshMany <- function() {\n  1\n}\n\ncomputeMany <- function() {\n  1\n}\n",
	}},
	{"julia", []string{
		"ui/page.jl", "function use_it(x)\n    computeNear()\n    computeTotal()\n    computeMany()\nend\n",
		"ui/near.jl", "function computeNear()\n    1\nend\n",
		"store/store.jl", "function computeTotal()\n    1\nend\n\nfunction computeMany()\n    1\nend\n",
		"more/more.jl", "function computeMany()\n    1\nend\n",
	}},
	{"zig", []string{
		"ui/page.zig", "pub fn use(x: anytype) void {\n    x.refreshNear();\n    x.refreshStore();\n    x.refreshMany();\n    computeNear();\n    computeTotal();\n    computeMany();\n}\n",
		"ui/near.zig", "pub const Near = struct {\n    pub fn refreshNear(self: *Near) void {\n        _ = self;\n    }\n};\n\npub fn computeNear() void {}\n",
		"store/store.zig", "pub const Store = struct {\n    pub fn refreshStore(self: *Store) void {\n        _ = self;\n    }\n    pub fn refreshMany(self: *Store) void {\n        _ = self;\n    }\n};\n\npub fn computeTotal() void {}\n\npub fn computeMany() void {}\n",
		"more/more.zig", "pub const More = struct {\n    pub fn refreshMany(self: *More) void {\n        _ = self;\n    }\n};\n\npub fn computeMany() void {}\n",
	}},
	{"solidity", []string{
		"ui/Page.sol", "pragma solidity ^0.8.0;\n\ncontract Page {\n    function use(Thing x) public {\n        x.refreshNear();\n        x.refreshStore();\n        x.refreshMany();\n        computeNear();\n        computeTotal();\n        computeMany();\n    }\n}\n",
		"ui/Near.sol", "pragma solidity ^0.8.0;\n\ncontract Near {\n    function refreshNear() public {}\n}\n\nfunction computeNear() {}\n",
		"store/Store.sol", "pragma solidity ^0.8.0;\n\ncontract Store {\n    function refreshStore() public {}\n\n    function refreshMany() public {}\n}\n\nfunction computeTotal() {}\n\nfunction computeMany() {}\n",
		"more/More.sol", "pragma solidity ^0.8.0;\n\ncontract More {\n    function refreshMany() public {}\n}\n\nfunction computeMany() {}\n",
	}},
}

var callLinksName = regexp.MustCompile(`(refresh|compute)(Near|Store|Total|Many)`)

func callLinksOnPage(store graph.Store, page, text string) map[string]string {
	lines := strings.Split(text, "\n")
	found := make(map[string][]string)
	for _, e := range store.AllEdges() {
		if e.Kind != graph.EdgeCalls || e.FilePath != page || e.Line < 1 || e.Line > len(lines) {
			continue
		}
		name := callLinksName.FindString(lines[e.Line-1])
		if name == "" {
			continue
		}
		to := e.To
		if graph.IsUnresolvedTarget(to) {
			to = "open"
		} else if n := store.GetNode(to); n != nil && n.FilePath != "" {
			to = filepath.Base(filepath.Dir(n.FilePath)) + "/"
		}
		if !slices.Contains(found[name], to) {
			found[name] = append(found[name], to)
		}
	}
	out := make(map[string]string, len(found))
	for name, targets := range found {
		slices.Sort(targets)
		out[name] = strings.Join(targets, "+")
	}
	return out
}

func writeCallLinksCase(t *testing.T, files []string) string {
	t.Helper()
	root := t.TempDir()
	for i := 0; i < len(files); i += 2 {
		writeFileMk(t, filepath.Join(root, filepath.FromSlash(files[i])), files[i+1])
	}
	return root
}

func TestCallLinksPerLanguage(t *testing.T) {
	for _, tc := range callLinksCases {
		t.Run(tc.name, func(t *testing.T) {
			page, text := "repo/"+tc.files[0], tc.files[1]
			phases := []string{"track", "index", "start", "save", "two"}
			got := make(map[string]map[string]string)

			entry := config.RepoEntry{Name: "repo", Path: writeCallLinksCase(t, tc.files)}
			_, store := callLinksTracked(t, entry)
			got["track"] = callLinksOnPage(store, page, text)

			mi, store := callLinksIndexer(t, entry)
			got["index"] = callLinksOnPage(store, page, text)
			require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
			got["start"] = callLinksOnPage(store, page, text)

			entry.Path = writeCallLinksCase(t, tc.files)
			mi, store = callLinksIndexer(t, entry)
			path := filepath.Join(entry.Path, filepath.FromSlash(tc.files[2]))
			writeFile(t, path, tc.files[3]+"\n")
			_, err := mi.IncrementalReindexRepo("repo", []string{path})
			require.NoError(t, err)
			got["save"] = callLinksOnPage(store, page, text)

			other := t.TempDir()
			writeFile(t, filepath.Join(other, "other.go"), "package other\n\nfunc Other() {}\n")
			_, store = callLinksIndexer(t, entry, config.RepoEntry{Name: "other", Path: other})
			got["two"] = callLinksOnPage(store, page, text)

			for _, name := range []string{"refreshNear", "refreshStore", "refreshMany", "computeNear", "computeTotal", "computeMany"} {
				row := []string{"CALLS", tc.name, name}
				for _, phase := range phases {
					target := got[phase][name]
					if target == "" {
						target = "-"
					}
					row = append(row, target)
				}
				fmt.Println(strings.Join(row, "\t"))
			}
		})
	}
}

// A call of f in a file that imports another f under the name g.
func TestCallLinksRenamedImport(t *testing.T) {
	for _, folder := range []string{"src", "other"} {
		t.Run(folder, func(t *testing.T) {
			lib, app := t.TempDir(), t.TempDir()
			writeFile(t, filepath.Join(lib, "package.json"), `{"name":"p"}`)
			writeFile(t, filepath.Join(lib, "index.ts"), "export function f(): number {\n  return 42;\n}\n")
			writeFile(t, filepath.Join(app, "package.json"), `{"name":"app","dependencies":{"p":"^1.0.0"}}`)
			writeFileMk(t, filepath.Join(app, "src", "a.ts"), "import { f as g } from \"p\";\n\nexport function run(): number {\n  g();\n  return f();\n}\n")
			writeFileMk(t, filepath.Join(app, folder, "b.ts"), "function f(): number {\n  return 0;\n}\n")
			repos := []config.RepoEntry{{Name: "lib", Path: lib, Workspace: "shared"}, {Name: "app", Path: app, Workspace: "shared"}}
			mi, store := callLinksIndexer(t, repos...)
			show := func(phase string) {
				for _, e := range store.GetOutEdges("app/src/a.ts::run") {
					if e.Kind == graph.EdgeCalls {
						fmt.Printf("RENAMED\t%s\t%s\tline %d\t%s\n", folder, phase, e.Line, e.To)
					}
				}
			}
			show("index")
			require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
			show("start")
			path := filepath.Join(app, folder, "b.ts")
			writeFile(t, path, "function f(): number {\n  return 1;\n}\n")
			_, err := mi.IncrementalReindexRepo("app", []string{path})
			require.NoError(t, err)
			show("save")
		})
	}
}

// Writes every reference to a function or method of the repository, or to a
// name that is still open, after the repository was added and after a start.
func TestCallLinksOfRepository(t *testing.T) {
	dir, target := os.Getenv("CALLS_REPO"), os.Getenv("CALLS_OUT")
	if dir == "" {
		t.Skip("CALLS_REPO is not set")
	}
	file, err := os.Create(target)
	require.NoError(t, err)
	defer func() { require.NoError(t, file.Close()) }()
	out := bufio.NewWriter(file)
	defer func() { require.NoError(t, out.Flush()) }()

	mi, store := callLinksTracked(t, config.RepoEntry{Name: "repo", Path: dir})
	write := func(phase string) {
		nodes := make(map[string]*graph.Node)
		sameLanguage, anyLanguage := make(map[string]int), make(map[string]int)
		callable := func(n *graph.Node) bool {
			return n != nil && (n.Kind == graph.KindFunction || n.Kind == graph.KindMethod) && n.RepoPrefix == "repo" && !graph.IsStub(n.ID)
		}
		for _, n := range store.AllNodes() {
			nodes[n.ID] = n
			if callable(n) {
				sameLanguage[n.Language+"\t"+n.Name]++
				anyLanguage[n.Name]++
			}
		}
		for _, e := range store.AllEdges() {
			from := nodes[e.From]
			if from == nil {
				continue
			}
			name, form, to, kind := "", "-", "open", "-"
			if graph.IsUnresolvedTarget(e.To) {
				name, form = graph.UnresolvedName(e.To), "bare"
				if strings.HasPrefix(name, "*.") {
					name, form = name[2:], "member"
				}
				if strings.ContainsAny(name, ":./") {
					continue
				}
			} else if n := nodes[e.To]; callable(n) {
				name, to, kind = n.Name, n.FilePath+":"+strconv.Itoa(n.StartLine), string(n.Kind)
			}
			if name == "" {
				continue
			}
			fmt.Fprintln(out, strings.Join([]string{
				phase, e.From, e.FilePath, strconv.Itoa(e.Line), string(e.Kind), name,
				form, to, kind, e.Origin, from.Language,
				strconv.Itoa(sameLanguage[from.Language+"\t"+name]), strconv.Itoa(anyLanguage[name]),
			}, "\t"))
		}
	}
	write("track")
	require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))
	write("start")
}
GO

mkdir -p "$work/before/$(dirname "$changed")"
git show 761bcf8b4dd931d6e011cca8ea93e0b76919f12c:"$changed" > "$work/before/$changed" || exit 2
printf '{"Replace":{"%s":"%s"}}' "$PWD/$changed" "$work/before/$changed" > "$work/before.json"
echo "== building ($(date -u +%T))"
go test -c "${flags[@]}" -o "$work/after.test" ./internal/indexer || exit 1
go test -c "${flags[@]}" -overlay "$work/before.json" -o "$work/before.test" ./internal/indexer || exit 1
echo "== built ($(date -u +%T))"
top=$PWD
bad=0

	for version in before after; do
		(cd internal/indexer && "$work/$version.test" -test.run '^TestCallLinks(PerLanguage|RenamedImport)$' -test.timeout=60m) > "$work/$version.log" 2>&1 || bad=1
		echo "== $version: $(tail -1 "$work/$version.log") ($(date -u +%T))"
		grep -nE '^ *--- FAIL|Error:|Error Trace|Messages:|^panic|^fatal' "$work/$version.log" | head -40
	done
	python3 - "$work/before.log" "$work/after.log" <<'PY'
import sys

def read(path):
    calls, renamed = {}, []
    for line in open(path, encoding="utf-8", errors="replace"):
        fields = line.rstrip("\n").split("\t")
        if fields[0] == "CALLS":
            calls[fields[1], fields[2]] = fields[3:]
        elif fields[0] == "RENAMED":
            renamed.append(" ".join(fields[1:]))
    return calls, renamed

(before, renamed_before), (after, renamed_after) = read(sys.argv[1]), read(sys.argv[2])
states = ["track", "index", "start", "save", "two"]
print("\n%-16s %-13s %-42s %s" % ("language", "call", "before: " + " ".join(states), "after"))
for key in before:
    old, new = before[key], after.get(key, ["?"] * 5)
    print("%-16s %-13s %-42s %-42s %s" % (*key, " ".join(old), " ".join(new), "" if old == new else "<-- differs"))
print("\nrenamed import, before")
print("\n".join(renamed_before))
print("\nrenamed import, after")
print("\n".join(renamed_after))
PY

# Public projects: which links does the change drop, and which does the second
# pass still make?
projects=(
	vuejs/vitepress socketio/socket.io nestjs/nest
	pallets/flask pallets/click encode/httpx
	expressjs/express koajs/koa MagicMirrorOrg/MagicMirror
	guzzle/guzzle WordPress/performance
	InsertKoinIO/koin DapperLib/Dapper radzenhq/radzen-blazor
)
cat > "$work/compare.py" <<'PY'
import collections
import os
import random
import sys

project, root, old_path, new_path = sys.argv[1:]

def read(path):
    rows = collections.defaultdict(list)
    for line in open(path, encoding="utf-8", errors="replace"):
        phase, source, file, number, kind, name, *rest = line.rstrip("\n").split("\t")
        rows[phase, source, file, number, kind, name].append(rest)
    return rows

texts = {}
def text(place):
    file, _, number = place.rpartition(":")
    if file not in texts:
        try:
            texts[file] = open(os.path.join(root, file.removeprefix("repo/")), encoding="utf-8", errors="replace").read().split("\n")
        except OSError:
            texts[file] = []
    lines = texts[file]
    number = int(number)
    return lines[number - 1].strip()[:130] if 0 < number <= len(lines) else "?"

def show(title, groups):
    for group in sorted(groups, key=lambda group: (group[0], -len(groups[group]))):
        rows = groups[group]
        names = collections.Counter(key[5] for key, _ in rows).most_common(12)
        print(f"{title} {project} {' '.join(group)}: {len(rows)} ({', '.join(f'{name} {count}' for name, count in names)})")
    random.seed(7)
    for group in sorted(groups, key=lambda group: (group[0], -len(groups[group]))):
        rows = groups[group]
        for key, to in random.sample(rows, min(len(rows), 10 if group[4] == "one" else 3)):
            place = f"{key[2]}:{key[3]}"
            print(f"SAMPLE {title} {' '.join(group)} | {key[5]} | {place} | {text(place)} | -> {to} | {text(to)}")

old, new = read(old_path), read(new_path)
totals = collections.Counter()
dropped, linked = collections.defaultdict(list), collections.defaultdict(list)
for key, olds in old.items():
    news = new.get(key, [])
    if key[0] != "start" or len(olds) != 1 or len(news) != 1:
        continue
    (_, was, kind, _, language, same, _), = olds
    (form, now, _, _, _, _, _), = news
    count = "one" if same == "1" else "several"
    if was == "open" and now == "open":
        totals[language, "open in both"] += 1
    elif was == now:
        totals[language, "linked in both"] += 1
        first = new.get(("track", *key[1:]), [])
        if len(first) == 1 and first[0][1] == "open":
            linked[language, key[4], first[0][0], kind, count].append((key, now))
    elif now == "open":
        totals[language, "only before"] += 1
        dropped[language, key[4], form, kind, count].append((key, was))
    elif was == "open":
        totals[language, "only now"] += 1
    else:
        totals[language, "elsewhere"] += 1
for language in sorted({language for language, _ in totals}):
    parts = [f"{what} {totals[language, what]}" for what in ("linked in both", "open in both", "only before", "only now", "elsewhere")]
    print(f"TOTAL {project} {language}: " + ", ".join(parts))
show("DROPPED", dropped)
show("SECOND", linked)
PY
for project in "${projects[@]}"; do
	dir=$work/projects/${project#*/}
	if ! git clone -q --depth 1 "https://github.com/$project" "$dir"; then
		echo "RESULT BAD  $project could not be fetched"
		bad=1
		continue
	fi
	echo "== $project $(git -C "$dir" rev-parse HEAD) ($(date -u +%T))"
	for version in before after; do
		(cd "$top/internal/indexer" && CALLS_REPO=$dir CALLS_OUT=$work/$version.tsv timeout 15m "$work/$version.test" -test.run '^TestCallLinksOfRepository$' -test.timeout=14m) > "$work/$version.log" 2>&1 && continue
		echo "RESULT BAD  $project, $version"
		tail -n 30 "$work/$version.log"
		bad=1
	done
	python3 "$work/compare.py" "$project" "$dir" "$work/before.tsv" "$work/after.tsv"
	rm -rf "$dir" "$work"/before.tsv "$work"/after.tsv
done
echo "== finished ($(date -u +%T))"
exit $bad
