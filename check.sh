#!/usr/bin/env bash
# A call that can only be linked by its name, when a function or method of the
# caller's repository has that name with overloads.
# PART 1: every test of internal/resolver, and the table test without parts of
#         the change (go build -overlay): then it has to fail.
# PART 2: the end-to-end tests in internal/indexer, and the linter.
# PART 3 and 4: public projects in three versions: v0.64.14, before the change
#         and now. Which links of v0.64.14 are there after a start?
set -uo pipefail
cd "$(git rev-parse --show-toplevel)" || exit 2
work=$(mktemp -d)
flags=(-race '-gcflags=modernc.org/sqlite/lib=-race=false' '-gcflags=modernc.org/libc/...=-race=false')
before=510da38bbca540e32d0d8d670671d319eb0b9231
released=9c9e5c224a63a3d6104ede376fc38ddbf76a17e2 # v0.64.14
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

case ${PART:-0} in
1)
	all ./internal/resolver
	table=TestCrossRepoResolveAll_OnlyDeclarationGetsItsLink
	gate=internal/resolver/fn_value_gate.go
	pass=internal/resolver/cross_repo.go
	old change $before $pass $gate
	edit types $gate 'return owner == nodeReceiverType(b) && (owner != "" || a.Kind == graph.KindFunction)' 'return owner == nodeReceiverType(a)'
	edit files $gate 'if a.Kind != b.Kind || a.FilePath != b.FilePath {' 'if a.Kind != b.Kind {'
	edit order $gate 'if n.StartLine < only.StartLine || n.StartLine == only.StartLine && n.ID < only.ID {' 'if n.StartLine < 0 {'
	edit receiver $pass 'if !overloaded || receiver != "" && !cr.declaresType(caller.RepoPrefix, receiver) {' 'if !overloaded || receiver == "?" {'
	edit beside $pass 'if overloaded && slices.ContainsFunc(' 'if overloaded && only == nil && slices.ContainsFunc('
	edit java $pass 'case "java":' 'case "java":
		return ""
	case "none":'
	for part in change types files order receiver beside java; do without $part ./internal/resolver $table; done
	exit $bad
	;;
2)
	package=./internal/indexer
	mapfile -t names < <(cd internal/indexer && tests save_ambiguous_call_test.go)
	with "$package" "${names[@]}"
	old change $before internal/resolver/cross_repo.go internal/resolver/fn_value_gate.go
	pass=internal/resolver/cross_repo.go
	edit beside $pass 'if overloaded && slices.ContainsFunc(' 'if overloaded && only == nil && slices.ContainsFunc('
	edit java $pass 'case "java":' 'case "java":
		return ""
	case "none":'
	for part in change beside java; do without $part "$package" TestSaveKeepsCallsAcrossFolders; done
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
3) projects=(
	google/gson jhy/jsoup square/javapoet InsertKoinIO/koin com-lihaoyi/os-lib) ;;
4) projects=(
	pallets/flask guzzle/guzzle DapperLib/Dapper spf13/cobra clap-rs/clap
	google/leveldb libuv/libuv vapor/vapor radzenhq/radzen-blazor) ;;
*)
	echo "PART is 1, 2, 3 or 4"
	exit 2
	;;
esac

test=internal/indexer/links_check_test.go
cat > $test <<'GO'
//go:build !gortex_indexer_sharded || gortex_indexer_shard1

package indexer

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"path/filepath"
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

// Adds the repository CHECK_REPO to an empty graph, starts, and writes to
// CHECK_OUT every function and method (N) and every reference to one of them,
// or to a name that is still open (E).
func TestLinksCheckOfRepository(t *testing.T) {
	dir, target := os.Getenv("CHECK_REPO"), os.Getenv("CHECK_OUT")
	if dir == "" {
		t.Skip("CHECK_REPO is not set")
	}
	cfg := &config.GlobalConfig{}
	cfg.SetConfigPath(filepath.Join(t.TempDir(), "config.yaml"))
	require.NoError(t, cfg.Save())
	manager, err := config.NewConfigManager(cfg.ConfigPath())
	require.NoError(t, err)
	_, store := newSQLiteIndexer(t)
	reg := parser.NewRegistry()
	languages.RegisterAll(reg)
	mi := NewMultiIndexer(store, reg, search.NewNull(), manager, zap.NewNop())
	t.Cleanup(func() { _ = mi.Close(context.Background()) })
	_, err = mi.TrackRepoCtx(t.Context(), config.RepoEntry{Name: "repo", Path: dir})
	require.NoError(t, err)
	require.NoError(t, mi.RunPreEnrichResolve(t.Context(), nil, nil))

	file, err := os.Create(target)
	require.NoError(t, err)
	defer func() { require.NoError(t, file.Close()) }()
	out := bufio.NewWriter(file)
	defer func() { require.NoError(t, out.Flush()) }()
	clean := strings.NewReplacer("\t", " ", "\n", " ", "\r", " ")
	row := func(fields ...string) {
		for i := range fields {
			fields[i] = clean.Replace(fields[i])
		}
		_, _ = fmt.Fprintln(out, strings.Join(fields, "\t"))
	}

	nodes := make(map[string]*graph.Node)
	types := make(map[string]bool)
	callable := func(n *graph.Node) bool {
		return n != nil && (n.Kind == graph.KindFunction || n.Kind == graph.KindMethod) && n.RepoPrefix == "repo" && !graph.IsStub(n.ID)
	}
	place := func(n *graph.Node) string { return n.FilePath + ":" + strconv.Itoa(n.StartLine) }
	for _, n := range store.AllNodes() {
		nodes[n.ID] = n
		if n.RepoPrefix == "repo" && (n.Kind == graph.KindType || n.Kind == graph.KindInterface) {
			types[n.Name] = true
		}
		if callable(n) {
			owner, _ := n.Meta["receiver"].(string)
			prototype, _ := n.Meta["prototype"].(bool)
			row("N", n.Language, n.Name, string(n.Kind), owner, place(n), strconv.FormatBool(prototype))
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
			name, to, kind = n.Name, place(n), string(n.Kind)
		}
		if name == "" {
			continue
		}
		receiver, _ := e.Meta["receiver_type"].(string)
		switch {
		case receiver == "":
			receiver = "-"
		case types[receiver]:
			receiver = "own type"
		default:
			receiver = "outside type"
		}
		row("E", from.Language, e.FilePath, strconv.Itoa(e.Line), string(e.Kind), name, form, to, kind, e.Origin, receiver)
	}
}
GO
cat > "$work/compare.py" <<'PY'
import collections
import os
import random
import sys

# usage: compare.py PROJECT FOLDER v0.64.14.tsv before.tsv now.tsv
project, root, *paths = sys.argv[1:]
VERSIONS = ("v0.64.14", "before", "now")

Row = collections.namedtuple("Row", "language form to kind origin receiver")


def read(path):
    links, declared = collections.defaultdict(set), collections.defaultdict(list)
    for line in open(path, encoding="utf-8", errors="replace"):
        fields = line.rstrip("\n").split("\t")
        if fields[0] == "N":
            _, language, name, kind, owner, place, prototype = fields
            declared[language, name].append((kind, owner, place, prototype == "true"))
        elif fields[0] == "E":
            _, language, file, number, kind, name, form, to, target, origin, receiver = fields
            links[file, int(number), kind, name].add(Row(language, form, to, target, origin, receiver))
    return links, declared


texts = {}


def text(place, before=0):
    file, _, number = place.rpartition(":")
    if file not in texts:
        try:
            with open(os.path.join(root, file.removeprefix("repo/")), encoding="utf-8", errors="replace") as source:
                texts[file] = source.read().split("\n")
        except OSError:
            texts[file] = []
    lines, number = texts[file], int(number)
    if not 0 < number <= len(lines):
        return "?"
    got = lines[number - 1].strip()
    while before and number > 1 and got[:1] in (".", "?", "-", "&"):
        number, before = number - 1, before - 1
        got = lines[number - 1].strip() + " " + got
    return got[:170]


def declaration(place):
    # An annotation or a comment can be the first line of a declaration.
    file, _, number = place.rpartition(":")
    for more in range(6):
        got = text(f"{file}:{int(number) + more}")
        if got and got[:1] not in ("@", "/", "*", "[", "#"):
            return got
    return text(place)


def how(language, name, kind):
    """How the repository declares the name: once, with overloads, or several times."""
    rows = [row for row in declared[language, name] if row[0] == kind]
    rows = [row for row in rows if not row[3]] or rows
    groups = {(owner, place.rpartition(":")[0]) for _, owner, place, _ in rows}
    if len(rows) <= 1:
        return "one"
    if len(groups) == 1 and (kind == "function" or rows[0][1]):
        return "overloads"
    return "several"


versions = [read(path) for path in paths]
links = [version[0] for version in versions]
declared = versions[2][1]

totals = collections.defaultdict(collections.Counter)
groups = collections.defaultdict(list)
skipped = collections.Counter()
for key, old in links[0].items():
    rows = [old, links[1].get(key, set()), links[2].get(key, set())]
    if all(row.to == "open" for row in old):
        continue
    if any(len({row.to for row in version}) != 1 for version in rows):
        skipped["with several targets or missing"] += 1
        continue
    old, before, now = (next(iter(version)) for version in rows)
    language = old.language
    totals[language]["linked"] += 1
    state = {}
    for version, row in (("before", before), ("now", now)):
        state[version] = "kept" if row.to == old.to else "open" if row.to == "open" else "elsewhere"
        totals[language][version, state[version]] += 1
    if state["before"] != "kept" or state["now"] != "kept":
        form = before.form if before.to == "open" else now.form
        kind = how(language, key[3], old.kind)
        other = "function" if old.kind == "method" else "method"
        both = any(row[0] == other for row in declared[language, key[3]])
        groups[language, kind, state["before"], state["now"]].append((key, old, form, before.receiver, now.to, both))
new = collections.Counter()
for key, now in links[2].items():
    old = links[0].get(key, set())
    if all(row.to == "open" for row in old) and old and all(row.to != "open" for row in now):
        new[next(iter(now)).language] += 1

print(f"\n### {project}: links of v0.64.14 after a start, not compared {dict(skipped)}")
for language, count in sorted(totals.items(), key=lambda item: -item[1]["linked"]):
    parts = [f"{version}: " + ", ".join(f"{what} {count[version, what]}" for what in ("kept", "open", "elsewhere")) for version in ("before", "now")]
    print(f"TOTAL {project} {language}: linked {count['linked']}; " + "; ".join(parts) + f"; new links now {new[language]}")
order = sorted(groups, key=lambda group: (group[0], -len(groups[group])))
for group in order:
    language, kind, before, now = group
    rows = groups[group]
    shapes = collections.Counter((key[2], form, old.kind, receiver, "both kinds" if both else "one kind") for key, old, form, receiver, _, both in rows)
    print(f"GROUP {project} {language} declared {kind}, before {before}, now {now}: {len(rows)}")
    for shape, count in shapes.most_common(8):
        print(f"  SHAPE {count} {' / '.join(shape)}")
    names = collections.Counter(key[3] for key, *_ in rows)
    print("  NAMES " + ", ".join(f"{name} {count}" for name, count in names.most_common(40)))
random.seed(7)
for group in order:
    language, kind, before, now = group
    rows = groups[group]
    want = 40 if kind == "overloads" and language in ("java", "typescript", "tsx", "kotlin") else 25 if kind == "overloads" else 14
    for key, old, form, receiver, target, _ in random.sample(sorted(rows, key=lambda row: row[0][:4]), min(len(rows), want)):
        place = f"{key[0]}:{key[1]}"
        moved = "" if target in ("open", old.to) else f" | now {target} | {declaration(target)}"
        print(f"SAMPLE {language} {kind} now {now} | {key[3]} | {place} | {text(place, 3)} | -> {old.to} | {declaration(old.to)} | {receiver}{moved}")
# Every Java link to overloads, to count the wrong ones by the kind of receiver.
for group in order:
    language, kind, before, now = group
    if language != "java" or kind != "overloads" or now == "open":
        continue
    for key, old, form, receiver, target, _ in sorted(groups[group], key=lambda row: row[0][:4]):
        print(f"LINK {project} | {now} | {key[3]} | {key[0]}:{key[1]} | {receiver} | {old.to}")
PY
echo "== building ($(date -u +%T))"
go test -c "${flags[@]}" -o "$work/now.test" ./internal/indexer || exit 1
old before $before internal/resolver/cross_repo.go internal/resolver/fn_value_gate.go
go test -c "${flags[@]}" -overlay "$work/before.json" -o "$work/before.test" ./internal/indexer || exit 1
git worktree add -q --detach "$work/released" $released || exit 1
cp $test "$work/released/$test"
(cd "$work/released" && go test -c "${flags[@]}" -o "$work/released.test" ./internal/indexer) || exit 1
echo "== built ($(date -u +%T))"
declare -A folder=([released]="$work/released/internal/indexer" [before]="$PWD/internal/indexer" [now]="$PWD/internal/indexer")
for project in "${projects[@]}"; do
	dir=$work/projects/${project#*/}
	if ! git clone -q --depth 1 "https://github.com/$project" "$dir"; then
		echo "RESULT BAD  $project could not be fetched"
		bad=1
		continue
	fi
	echo "== $project $(git -C "$dir" rev-parse HEAD) ($(date -u +%T))"
	for version in released before now; do
		(cd "${folder[$version]}" && CHECK_REPO=$dir CHECK_OUT=$work/$version.tsv timeout 20m "$work/$version.test" -test.run '^TestLinksCheckOfRepository$' -test.timeout=19m) > "$work/$version.log" 2>&1 && continue
		echo "RESULT BAD  $project, $version"
		tail -n 30 "$work/$version.log"
		bad=1
	done
	python3 "$work/compare.py" "$project" "$dir" "$work/released.tsv" "$work/before.tsv" "$work/now.tsv" || bad=1
	rm -rf "$dir" "$work"/*.tsv
done
echo "== finished ($(date -u +%T))"
exit $bad
