#!/bin/bash
# Which files does the layer of a worktree store over its published base, and why does it store files that the branch does not change?
# The base is either copied from the main index or read again from Git. A layer drops a file it only read when the file's symbols and links
# are the same as in the base. This prints, column by column, what is not the same.
# 1. A generated TypeScript project: the new version with both kinds of base, and v0.64.14 with a copied base.
# 2. Three real projects (Go, TypeScript, Python), the new version with both kinds of base.
# Each one: a new worktree, a second commit in it, and a save without a commit. Nothing here passes or fails. It only explains.
set -uo pipefail
fix=$(git rev-parse HEAD^)
W=/mnt/rows
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/rows
sudo mkdir -p $W && sudo chown "$(id -u)" $W || exit 1
nproc; free -m | sed -n 2p
start=$(date +%s)
git worktree add -q --detach $W/src "$fix" && git worktree add -q --detach $W/src-old v0.64.14 || exit 1
cat > $W/src/internal/indexer/zz_layer_rows_test.go <<'GO'
package indexer

import (
	"fmt"
	"os"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/zzet/gortex/internal/graph"
	"github.com/zzet/gortex/internal/graph/store_sqlite"
)

func layerRowsStore(t *testing.T, name string) *store_sqlite.Store {
	file, layer, ok := strings.Cut(os.Getenv(name), "@")
	if !ok {
		t.Skip("no stores given")
	}
	number, err := strconv.ParseInt(layer, 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	store, err := store_sqlite.Open(file)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store.AtGeneration(number)
}

func layerRowsWords(name string) map[string]struct{} {
	out := make(map[string]struct{})
	for _, word := range strings.Fields(os.Getenv(name)) {
		out[word] = struct{}{}
	}
	return out
}

// layerRowsDiffer lists the fields, and the entries of the metadata, in which two rows differ.
func layerRowsDiffer(left, right any) string {
	var out []string
	a, b := reflect.ValueOf(left), reflect.ValueOf(right)
	for i := 0; i < a.NumField(); i++ {
		field := a.Type().Field(i)
		if !field.IsExported() || field.Name == "FetchedAt" || field.Name == "AbsoluteFilePath" {
			continue
		}
		x, y := a.Field(i).Interface(), b.Field(i).Interface()
		if field.Name != "Meta" {
			if !reflect.DeepEqual(x, y) {
				out = append(out, field.Name)
			}
			continue
		}
		one, _ := x.(map[string]any)
		two, _ := y.(map[string]any)
		keys := make(map[string]struct{}, len(one)+len(two))
		for key := range one {
			keys[key] = struct{}{}
		}
		for key := range two {
			keys[key] = struct{}{}
		}
		for key := range keys {
			first, inOne := one[key]
			second, inTwo := two[key]
			switch {
			case !inTwo:
				out = append(out, "meta."+key+" (only in the build)")
			case !inOne:
				out = append(out, "meta."+key+" (only in the base)")
			case !reflect.DeepEqual(first, second):
				out = append(out, "meta."+key)
			}
		}
		if len(keys) == 0 && (one == nil) != (two == nil) {
			out = append(out, "meta empty or missing")
		}
	}
	sort.Strings(out)
	return strings.Join(out, ", ")
}

func layerRowsEdge(edge *graph.Edge) string {
	return fmt.Sprintf("to=%s origin=%s tier=%s confidence=%.2f label=%s meta=%v", edge.To, edge.Origin, edge.Tier, edge.Confidence, edge.ConfidenceLabel, edge.Meta)
}

// TestLayerRows compares, file by file, what a layer build derives (ROWS_BUILD) with what the published base holds (ROWS_BASE), both given
// as "store@layer", with the functions the build itself uses. ROWS_CHANGED lists the files of the branch, ROWS_RAN the languages whose type
// checker ran during the build.
func TestLayerRows(t *testing.T) {
	build, base := layerRowsStore(t, "ROWS_BUILD"), layerRowsStore(t, "ROWS_BASE")
	changed := layerRowsWords("ROWS_CHANGED")
	nodes, edges := build.AllNodes(), build.AllEdges()
	candidates := make(map[string]struct{})
	for _, node := range nodes {
		if _, touched := changed[node.FilePath]; !touched && node.FilePath != "" {
			candidates[node.FilePath] = struct{}{}
		}
	}
	paths := make([]string, 0, len(candidates))
	for path := range candidates {
		paths = append(paths, path)
	}
	sort.Strings(paths)
	carried := newBuilderPathPayload(nodes, edges, candidates)
	carried.survivors = builderChangeSurvivors(nodes, changed)
	carried.rederived = layerRowsWords("ROWS_RAN")
	baseNodes := base.GetFileNodesByPaths(paths)
	ids := carried.sourceIDs(paths, baseNodes)
	out, in := base.GetOutEdgesByNodeIDs(ids), base.GetInEdgesByNodeIDs(ids)

	equal := 0
	rows, files, sets := map[string]int{}, map[string]int{}, map[string]int{}
	excusedRows, excusedFiles := map[string]int{}, map[string]int{}
	examples := map[string][]string{}
	for _, path := range paths {
		same := carried.matchesBase(path, baseNodes[path], out, in, changed)
		found, excused := map[string]bool{}, map[string]bool{}
		note := func(reason, example string) {
			rows[reason]++
			if !found[reason] {
				found[reason] = true
				files[reason]++
			}
			if len(examples[reason]) < 2 {
				examples[reason] = append(examples[reason], example)
			}
		}
		excuse := func(reason string) {
			excusedRows[reason]++
			if !excused[reason] {
				excused[reason] = true
				excusedFiles[reason]++
			}
		}
		if _, foreign := carried.foreignSource[path]; foreign {
			note("a link that touches no symbol of its file", path)
		}
		if _, content := carried.contentBody[path]; content {
			note("text in an index of its own", path)
		}
		providerBelow := carried.providerBelowApplies(path, baseNodes[path])
		below := map[string]*graph.Node{}
		for _, node := range baseNodes[path] {
			below[node.ID] = node
		}
		for _, node := range carried.nodesByPath[path] {
			other := below[node.ID]
			delete(below, node.ID)
			switch {
			case other == nil:
				note("symbol "+string(node.Kind)+": only in the build", node.ID)
			case builderNodeEquivalent(node, other):
			case providerBelow && builderNodeEquivalentBelow(node, other):
				excuse("symbol " + string(node.Kind) + ": " + layerRowsDiffer(*node, *other))
			default:
				note("symbol "+string(node.Kind)+": differs in "+layerRowsDiffer(*node, *other), fmt.Sprintf("%s build meta=%v base meta=%v", node.ID, node.Meta, other.Meta))
			}
		}
		for id, node := range below {
			note("symbol "+string(node.Kind)+": only in the base", id)
		}
		atPath := carried.baseEdgesAt(path, baseNodes[path], out, in)
		taken := make([]bool, len(atPath))
		index := builderEdgeCandidates{edges: atPath, taken: taken}
		var left []*graph.Edge
		for _, edge := range carried.edgesByPath[path] {
			matched := false
			for i, other := range index.forEdge(edge) {
				if builderEdgeEquivalent(edge, other) {
					taken[i], matched = true, true
					break
				}
			}
			if !matched {
				left = append(left, edge)
			}
		}
		if providerBelow {
			var rest []*graph.Edge
			for _, edge := range left {
				matched := false
				for i, other := range index.forEdge(edge) {
					if builderEdgeEquivalentBelow(edge, other, changed, carried.survivors) {
						taken[i], matched = true, true
						excuse("link " + string(edge.Kind) + ": " + layerRowsDiffer(*edge, *other))
						break
					}
				}
				if !matched {
					rest = append(rest, edge)
				}
			}
			left = rest
		}
		atSite := map[builderCallSite][]int{}
		for i, other := range atPath {
			if !taken[i] {
				site := builderCallSiteOf(other)
				atSite[site] = append(atSite[site], i)
			}
		}
		pair := func(edge *graph.Edge, fits func(other *graph.Edge) bool) *graph.Edge {
			for _, i := range atSite[builderCallSiteOf(edge)] {
				if !taken[i] && fits(atPath[i]) {
					taken[i] = true
					return atPath[i]
				}
			}
			return nil
		}
		for _, edge := range left {
			kind := "link " + string(edge.Kind) + ": "
			if edge.Kind == graph.EdgeImports {
				matched := false
				for i, other := range atPath {
					if !taken[i] && builderSameImportRelation(edge, other, changed) {
						taken[i], matched = true, true
						excuse(kind + "another file of the same package")
						break
					}
				}
				if matched {
					continue
				}
			}
			other := pair(edge, func(other *graph.Edge) bool { return other.To == edge.To })
			if other == nil {
				other = pair(edge, func(other *graph.Edge) bool { return other.Meta["semantic_source"] != nil })
			}
			if other == nil {
				other = pair(edge, func(*graph.Edge) bool { return true })
			}
			where := fmt.Sprintf("%s line %d\n        build %s", edge.From, edge.Line, layerRowsEdge(edge))
			if other == nil {
				what := "a target"
				if graph.IsUnresolvedTarget(edge.To) {
					what = "an open name"
				}
				note(kind+"only in the build, with "+what+", origin "+edge.Origin, where)
				continue
			}
			where += "\n        base  " + layerRowsEdge(other)
			by := fmt.Sprintf("the base's row is from %v, origin %s", other.Meta["semantic_source"], other.Origin)
			switch {
			case edge.To == other.To:
				note(kind+"same target, differs in "+layerRowsDiffer(*edge, *other)+"; "+by, where)
			case graph.IsUnresolvedTarget(edge.To):
				note(kind+"an open name in the build, a target in the base; also differs in "+layerRowsDiffer(*edge, *other)+"; "+by, where)
			default:
				note(kind+"another target; "+by, where)
			}
		}
		for i, other := range atPath {
			if taken[i] {
				continue
			}
			from := fmt.Sprint(other.Meta["semantic_source"])
			if providerBelow && builderSemanticEdgeBelow(other, changed, carried.survivors) {
				excuse("link " + string(other.Kind) + ": only in the base, from " + from)
				continue
			}
			note("link "+string(other.Kind)+": only in the base, from "+from+", origin "+other.Origin, fmt.Sprintf("%s line %d\n        base  %s", other.From, other.Line, layerRowsEdge(other)))
		}
		if same {
			equal++
			if len(found) > 0 {
				fmt.Println("    NOTE: the build calls this file equal, this check does not:", path, found)
			}
			continue
		}
		var all []string
		for reason := range found {
			if cut := strings.Index(reason, "; "); cut > 0 {
				reason = reason[:cut]
			}
			all = append(all, reason)
		}
		sort.Strings(all)
		if len(all) == 0 {
			all = []string{"no difference found by this check: " + path}
		}
		sets[strings.Join(all, " + ")]++
	}
	fmt.Printf("  COMPARED %d files: %d equal, %d not\n", len(paths), equal, len(paths)-equal)
	print := func(title string, count, in map[string]int, most int) {
		var keys []string
		for key := range count {
			keys = append(keys, key)
		}
		sort.Slice(keys, func(i, j int) bool {
			if count[keys[i]] != count[keys[j]] {
				return count[keys[i]] > count[keys[j]]
			}
			return keys[i] < keys[j]
		})
		for i, key := range keys {
			if i == most {
				fmt.Printf("    ... and %d more kinds\n", len(keys)-most)
				break
			}
			if in == nil {
				fmt.Printf("    %s %d files: %.600s\n", title, count[key], key)
				continue
			}
			fmt.Printf("    %s %d rows in %d files: %s\n", title, count[key], in[key], key)
			for _, example := range examples[key] {
				fmt.Printf("      e.g. %.900s\n", example)
			}
		}
	}
	print("DIFFERENT", rows, files, 25)
	print("TOGETHER", sets, nil, 15)
	examples = nil
	print("different, but accepted today:", excusedRows, excusedFiles, 12)
}
GO
(cd $W/src && gofmt -l internal/indexer/zz_layer_rows_test.go && git log -1 --format='new: %h %s' && go build -o $W/gortex-new ./cmd/gortex && go test -c -o $W/rows.test ./internal/indexer) || { echo "RESULT BAD build of the new version"; exit 1; }
(cd $W/src-old && git log -1 --format='old: %h %s' && go build -o $W/gortex-old ./cmd/gortex) || { echo "RESULT BAD build of v0.64.14"; exit 1; }
echo "built after $(($(date +%s) - start)) s"
mkdir $W/real && cd $W/real || exit 1
git clone -q --depth 1 --branch v1.27.0 https://github.com/uber-go/zap zap 2>&1 | tail -1
git clone -q --depth 1 --branch v3.23.8 https://github.com/colinhacks/zod zod 2>&1 | tail -1
git clone -q --depth 1 --branch 3.0.3 https://github.com/pallets/flask flask 2>&1 | tail -1
(cd zap && go mod download)
cat > $W/rows.py <<'PY'
import concurrent.futures, json, os, pathlib, queue, re, shutil, socket, sqlite3, subprocess, sys, threading, time
P = pathlib.Path
W = P(sys.argv[1])
QUIET, MIB, STARTED = 10, 2**20, time.time()
GO = {k: subprocess.run(['go', 'env', k], capture_output=True, text=True).stdout.strip() for k in ('GOMODCACHE', 'GOCACHE', 'GOROOT')}
printing = threading.Lock()


class Session:
    """One agent: its own `gortex mcp` process, started in the worktree."""

    def __init__(self, daemon, cwd):
        self.n, self.replies, self.cwd, self.lock = 0, queue.Queue(), str(cwd), threading.Lock()
        self.p = subprocess.Popen([daemon.binary, 'mcp'], cwd=cwd, env=daemon.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(daemon.root / 'mcp.err', 'a'), text=True, bufsize=1)
        threading.Thread(target=self.read, daemon=True).start()
        self.rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'rows', 'version': '1'}}, 300)
        self.send({'jsonrpc': '2.0', 'method': 'notifications/initialized'})

    def read(self):
        for text in self.p.stdout:
            try:
                m = json.loads(text)
            except ValueError:
                continue
            if 'id' in m and 'method' not in m:
                self.replies.put(m)

    def send(self, m):
        self.p.stdin.write(json.dumps(m) + '\n')
        self.p.stdin.flush()

    def rpc(self, method, params, limit):
        with self.lock:
            self.n += 1
            start = time.perf_counter()
            self.send({'jsonrpc': '2.0', 'id': self.n, 'method': method, 'params': params})
            while True:
                try:
                    m = self.replies.get(timeout=max(.01, limit - (time.perf_counter() - start)))
                except queue.Empty:
                    return {'error': {'message': f'no answer in {limit} s'}}
                if m['id'] == self.n:
                    return m

    def call(self, tool, **arguments):
        m = self.rpc('tools/call', {'name': tool, 'arguments': arguments, '_meta': {'cwd': self.cwd}}, 90)
        return '\n'.join(c.get('text', '') for c in m.get('result', {}).get('content', [])) or json.dumps(m)[:400]

    def search(self, name):
        return self.call('search', operation='symbols', query=name, output={'format': 'json'})

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(20)
        except subprocess.TimeoutExpired:
            self.p.kill()


class Daemon:
    def __init__(self, root, binary, say):
        self.root, self.binary, self.say = root, binary, say
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for d in ('home', 'tmp'):
            (root / d).mkdir(parents=True, exist_ok=True)
        self.env.update({k: str(root / 'home') for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update(GO)
        self.env.update(TMPDIR=str(root / 'tmp'), GORTEX_DAEMON_SOCKET=str(root / 's'), GORTEX_DAEMON_PIDFILE=str(root / 'p'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_POTION_DOWNLOAD='0', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=str(root / 'gitconfig'))
        (root / 'gitconfig').write_text('[user]\n\tname = t\n\temail = t@example.invalid\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n[advice]\n\tdetachedHead = false\n')
        self.store, self.out = root / 'store.sqlite', open(root / 'daemon.txt', 'a')
        start = time.time()
        self.p = subprocess.Popen([binary, 'daemon', 'start', '--backend-path', str(self.store)], cwd=root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=subprocess.STDOUT)
        while self.control('status') is None:
            if time.time() - start > 300 or self.p.poll() is not None:
                raise RuntimeError('the daemon did not answer: ' + (root / 'daemon.txt').read_text(errors='replace')[-1500:])
            time.sleep(.2)

    def control(self, kind):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(120)
        try:
            s.connect(str(self.root / 's'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'rows'}, {'kind': kind}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def processor(self):
        try:
            f = open(f'/proc/{self.p.pid}/stat').read().rsplit(')', 1)[1].split()
            return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')
        except OSError:
            return 0

    def rest(self, limit, more=lambda: False):
        """Waits until the daemon is ready and has done nothing for a while."""
        start = last = time.time()
        used = self.processor()
        while time.time() - start < limit and self.p.poll() is None:
            time.sleep(1)
            before, used = used, self.processor()
            probe = self.control('probe') or {}
            if used - before > .2 or more() or not (probe.get('ready') and probe.get('enriched')):
                last = time.time()
            if time.time() - last > QUIET:
                return last
        if self.p.poll() is not None:
            raise RuntimeError('the daemon ended')
        return None

    def git(self, cwd, *a):
        r = subprocess.run(['git', *a], cwd=cwd, env=self.env, capture_output=True, text=True)
        if r.returncode:
            raise RuntimeError('git ' + ' '.join(a)[:80] + ': ' + r.stderr[-300:])

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            self.p.wait(300)
        except subprocess.TimeoutExpired:
            self.p.kill()

    def layers(self):
        try:
            db = sqlite3.connect(f'file:{self.store}?mode=ro', uri=True, timeout=5)
            rows = db.execute('SELECT generation_id, generation_kind, coalesce(base_generation_id, 0), state FROM view_generations ORDER BY 1').fetchall()
            db.close()
            return rows
        except sqlite3.Error:
            return []

    def events(self, *starts):
        rows, seen = [], set()
        for f in (self.root / 'daemon.txt', self.root / 'daemon.log'):
            if f.exists():
                for line in open(f, errors='replace'):
                    if line in seen or not line.startswith('{'):
                        continue
                    seen.add(line)
                    try:
                        j = json.loads(line)
                    except ValueError:
                        continue
                    if any(j.get('msg', '').startswith(s) for s in starts):
                        rows.append((j.get('ts', 0), j))
        return [j for _, j in sorted(rows, key=lambda r: r[0])]


FOLDERS_OF = {300: (6, 50), 100: (4, 25), 40: (4, 10)}


def source(folders, files, folder, file, branch):
    """One module: a class whose methods call other modules, and some functions. The branch changes and adds some."""
    uses = [((folder * 7 + file * 3 + k * 11) % folders, (file * 5 + k * 17) % files) for k in range(5)]
    uses = [u for u in dict.fromkeys(uses) if u != (folder, file)]
    out = [f"import {{ Service{a}x{b}, make{a}x{b} }} from '../part{a}/module{b}';" for a, b in uses]
    me = f'{folder}x{file}'
    out += ['', f'export interface Options{me} {{ name: string; size: number; next?: Options{me}; }}', '', f'export class Service{me} {{', f'  private readonly items: Options{me}[] = [];']
    for k in range(9):
        a, b = uses[k % len(uses)]
        out += [f'  method{k}(input: Options{me}, count = {k}): number {{', f'    const other = new Service{a}x{b}();',
                f'    if (count > {k + (3 if branch else 1)}) {{', f'      return other.method{(k + 1) % 9}(make{a}x{b}(input.name), count - 1) + this.method{(k + 2) % 9}(input, count - 1);', '    }',
                '    this.items.push(input);', f'    return this.items.length + input.size * {k + 2};', '  }']
    out += ['}', '', f'export function make{me}(name: string): Options{me} {{', '  return { name, size: name.length };', '}']
    name, value = ('onlyOnBranch', 'branch') if branch else ('onlyOnMain', 'main')
    out += ['', f'export function {name}{me}(): number {{', f"  return new Service{me}().method{0 if branch else 1}(make{me}('{value}'));", '}']
    return '\n'.join(out) + '\n'


class Generated:
    ran, question = '', ('src/part2/module3.ts::Service2x3.method1', 'onlyOnMain2x3')

    def __init__(self, size):
        self.size, self.name = size, f'generated TypeScript, {size} files'
        self.folders, self.files = FOLDERS_OF[size]

    def write(self, root, branch, only=lambda a, b: True):
        for a in range(self.folders):
            (root / f'src/part{a}').mkdir(parents=True, exist_ok=True)
            for b in range(self.files):
                if only(a, b):
                    (root / f'src/part{a}/module{b}.ts').write_text(source(self.folders, self.files, a, b, branch))

    def create(self, d, repo):
        repo.mkdir()
        d.git(repo, 'init', '-q', '-b', 'main')
        self.write(repo, False)
        (repo / 'package.json').write_text('{"name": "project", "version": "1.0.0"}\n')
        (repo / 'NOTES.txt').write_text('first\n')
        d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'first')
        d.git(repo, 'checkout', '-q', '-b', 'other')
        self.write(repo, True, lambda a, b: b % 5 < 2)
        d.git(repo, 'add', '-A'); d.git(repo, 'commit', '-q', '-m', 'other'); d.git(repo, 'checkout', '-q', 'main')

    def dirty(self, repo):
        (repo / 'NOTES.txt').write_text('first\nchanged\n')

    def second(self, tree):
        (tree / 'src/part0/module4.ts').write_text(source(self.folders, self.files, 0, 4, True))

    def save(self, tree):
        (tree / 'src/part1/module4.ts').write_text(source(self.folders, self.files, 1, 4, True))


class Real:
    """The five largest source files get one more function on the branch, the sixth in a second commit, the seventh in a save."""
    ADD = {'.go': '\nfunc addedOnBranch%d() int {{ return %d }}\n', '.ts': '\nexport function addedOnBranch%d(): number {{ return %d }}\n', '.py': '\n\ndef added_on_branch_%d():\n    return %d\n'}
    question = None

    def __init__(self, project, ending, notes, ran=''):
        self.project, self.ending, self.notes, self.ran, self.name = project, ending, notes, ran, project

    def create(self, d, repo):
        shutil.copytree(W / 'real' / self.project, repo, symlinks=True)
        d.git(repo, 'checkout', '-q', '-B', 'main')
        own = [f for f in repo.rglob('*' + self.ending) if '.git' not in f.parts and not re.search(r'(_test\.go|\.test\.ts|\.d\.ts)$|(^|/)(tests?|deno|benchmarks?|examples?|docs|assets|internal/ztest)/', str(f.relative_to(repo)))]
        self.targets = [f.relative_to(repo) for f in sorted(own, key=lambda f: (-f.stat().st_size, str(f)))[:7]]
        d.git(repo, 'checkout', '-q', '-b', 'other')
        for n in range(5):
            self.add(repo, n)
        d.git(repo, 'commit', '-q', '-a', '-m', 'other'); d.git(repo, 'checkout', '-q', 'main')

    def add(self, root, n):
        with open(root / self.targets[n], 'a') as f:
            f.write((self.ADD[self.ending] % (n, n)).replace('{{', '{').replace('}}', '}'))

    def dirty(self, repo):
        with open(repo / self.notes, 'a') as f:
            f.write('\nchanged\n')

    def second(self, tree):
        self.add(tree, 5)

    def save(self, tree):
        self.add(tree, 6)


def stored(store, layer, changed):
    db = sqlite3.connect(f'file:{store}?mode=ro', uri=True, timeout=60)
    files = {r[0] for r in db.execute("SELECT DISTINCT file_path FROM nodes WHERE view_gen = ? AND kind = 'file'", (layer,))}
    nodes = db.execute('SELECT count(*) FROM nodes WHERE view_gen = ?', (layer,)).fetchone()[0]
    edges = db.execute('SELECT count(*) FROM edges WHERE view_gen = ?', (layer,)).fetchone()[0]
    db.close()
    return files, f'{len(files)} files stored ({nodes} symbols, {edges} links), {len([f for f in files if f not in changed and 'project/' + f not in changed])} of them not changed'


def one(slot, project, version, kind):
    lines = []

    def say(*a):
        lines.append(' '.join(map(str, a)))
    root = W / 'run' / slot
    root.mkdir(parents=True)
    repo, tree = root / 'project', root / 'tree'
    label = f'{project.name}, {version}, base {kind}'
    say(f'\n===== {label}')
    result, d = {'label': label, 'store': None}, None
    try:
        d = Daemon(root, str(W / ('gortex-new' if version == 'new version' else 'gortex-old')), say)
        project.create(d, repo)
        start = time.time()
        if subprocess.run([d.binary, 'track', '--loading-wait', '30m', str(repo)], cwd=repo, env=d.env, stdout=subprocess.DEVNULL, stderr=d.out).returncode:
            raise RuntimeError('the project could not be tracked')
        d.rest(900)
        dirty = subprocess.run(['git', 'status', '--short'], cwd=repo, env=d.env, capture_output=True, text=True).stdout.strip()
        say(f'    first index and rest {time.time() - start:.0f} s, store {d.store.stat().st_size >> 20} MiB' + (f'; NOT CLEAN: {dirty[:200]}' if dirty else ''))
        if kind == 'read again':
            project.dirty(repo)
            time.sleep(3)
            d.rest(120)
        d.git(repo, 'worktree', 'add', '-q', '-b', 'work', str(tree), 'other')
        prefix = repo.name + '/'

        def files_changed():
            a = subprocess.run(['git', 'diff', '--name-only', 'main'], cwd=tree, env=d.env, capture_output=True, text=True).stdout.split()
            return {prefix + f for f in a}

        def ready(kinds, after=0):
            rows = [r for r in d.layers() if r[1] in kinds and r[2] and r[3] == 'ready' and r[0] > after]
            return rows[-1] if rows else None
        if version != 'new version':
            # Without a question the worktree writes nothing, so the copy is less likely to give way to other writers.
            end = time.time() + 90
            while time.time() < end and not any(r[1] == 'dedicated' and r[3] == 'ready' for r in d.layers()):
                time.sleep(.5)
        s = Session(d, tree)
        stop = threading.Event()

        def ask():
            while not stop.wait(1):
                s.search('onlyOnBranch')
        threading.Thread(target=ask, daemon=True).start()

        def settle(find, limit=600):
            end = time.time() + limit
            while time.time() < end and d.p.poll() is None:
                if row := find():
                    d.rest(120, lambda: any(r[3] == 'building' for r in d.layers()))
                    return find()
                time.sleep(.5)
            return None
        commit = settle(lambda: ready(['commit']))
        base = next((r for r in d.layers() if r[1] == 'dedicated' and r[3] == 'ready'), None)
        plans = d.events('claimed dedicated base source plan')
        say('    base: ' + '; '.join(f"{j.get('route')} ({j.get('reason')})" for j in plans[-2:]))
        result.update(base=base and base[0], route=plans[-1].get('route') if plans else None, commit=commit and commit[0], changed=files_changed())
        if not commit:
            say('RESULT ' + label + ': no layer over the published base; layers: ' + str(d.layers()))
        else:
            files, text = stored(d.store, commit[0], result['changed'])
            say(f"RESULT {label}: FIRST LAYER, the branch changes {len(result['changed'])} files: {text}")
        if project.question:
            say('    ANSWER callers of a method that is only called behind `new`: ' + re.sub(r'\s+', ' ', s.call('find_usages', id=prefix + project.question[0]))[:700])
        copy = W / f'{slot}.sqlite'
        for end in ('', '-wal'):
            if P(str(d.store) + end).exists():
                shutil.copy(str(d.store) + end, str(copy) + end)
        result['store'] = copy
        last = max((r[0] for r in d.layers()), default=0)
        project.second(tree)
        d.git(tree, 'commit', '-q', '-a', '-m', 'second')
        commit = settle(lambda: ready(['commit'], last), 300)
        if commit:
            say(f"RESULT {label}: SECOND COMMIT, now {len(files_changed())} files: {stored(d.store, commit[0], files_changed())[1]}")
        else:
            say(f'RESULT {label}: no layer for the second commit; layers: {d.layers()}')
        last = max((r[0] for r in d.layers()), default=0)
        project.save(tree)
        saved = settle(lambda: ready(['dirty'], last), 300)
        if saved:
            now = subprocess.run(['git', 'diff', '--name-only'], cwd=tree, env=d.env, capture_output=True, text=True).stdout.split()
            say(f"RESULT {label}: SAVE of {len(now)} file: {stored(d.store, saved[0], {prefix + f for f in now})[1]}")
        else:
            say(f'RESULT {label}: no layer for the save; layers: {d.layers()}')
        for j in d.events('checkout coordinator: commit layer', 'indexer: commit layer', 'indexer: committed')[:6]:
            say('    log: ' + ' '.join(f'{k}={str(v)[:90]}' for k, v in j.items() if k not in ('ts', 'level', 'caller', 'repo', 'graph', 'checkout'))[:500])
        stop.set()
        s.close()
        d.stop()
    except Exception as e:
        say(f'RESULT BAD {label}: {type(e).__name__} {str(e)[:1500]}')
        if d:
            d.p.kill()
    with printing:
        print('\n'.join(lines), f'\n  (at {time.time() - STARTED:.0f} s)', flush=True)
    return result


def compare(title, build, base, changed, ran):
    print(f'\n##### {title}', flush=True)
    env = dict(os.environ, ROWS_BUILD=build, ROWS_BASE=base, ROWS_CHANGED=' '.join(sorted({*changed, *(f.removeprefix('project/') for f in changed)})), ROWS_RAN=ran)
    r = subprocess.run([str(W / 'rows.test'), '-test.run', 'TestLayerRows$', '-test.timeout', '10m'], cwd=W / 'src/internal/indexer', env=env, capture_output=True, text=True)
    print(re.sub(r'(?m)^.*(PASS|ok  ).*\n', '', r.stdout)[-24000:], r.stderr[-1500:] if r.returncode else '', flush=True)


def twice(store, name):
    """The same store under a second name, because one process opens both sides."""
    other = W / f'{name}-again.sqlite'
    for end in ('', '-wal'):
        if P(str(store) + end).exists():
            shutil.copy(str(store) + end, str(other) + end)
    return other


def pair(slot, make, **kw):
    project = make()
    copied = one(slot + '-copied', project, 'new version', 'copied')
    project = make()
    again = one(slot + '-again', project, 'new version', 'read again')
    return slot, project, copied, again


def old():
    for size in (300, 100, 40):
        r = one(f'old-{size}', Generated(size), 'v0.64.14', 'as it comes')
        if r.get('route') == 'copy_generation_zero':
            return r
    return None


with concurrent.futures.ThreadPoolExecutor(3) as pool:
    jobs = [pool.submit(pair, 'generated', lambda: Generated(300)), pool.submit(old),
            pool.submit(pair, 'zap', lambda: Real('zap', '.go', 'README.md', 'go')), pool.submit(pair, 'zod', lambda: Real('zod', '.ts', 'README.md')),
            pool.submit(pair, 'flask', lambda: Real('flask', '.py', 'README.md'))]
    for job in (jobs[0], jobs[2], jobs[3], jobs[4]):
        slot, project, copied, again = job.result()
        if copied['store'] and again['store'] and copied.get('base') and again.get('base'):
            if copied.get('route') != 'copy_generation_zero' or again.get('route') == 'copy_generation_zero':
                print(f"RESULT {project.name}: the two bases are not one copied and one read again: {copied.get('route')}, {again.get('route')}")
            with printing:
                compare(f'{project.name}: what a build derives for the whole main branch (base read again) against the copied base', f"{again['store']}@{again['base']}", f"{copied['store']}@{copied['base']}", (), project.ran)
        if copied['store'] and copied.get('commit'):
            with printing:
                compare(f'{project.name}: the files the branch does not change, as the first layer stores them, against the copied base below', f"{twice(copied['store'], slot)}@{copied['commit']}", f"{copied['store']}@{copied['base']}", copied['changed'], project.ran)
print(f'\nall done after {time.time() - STARTED:.0f} s')
PY
python3 -c "compile(open('$W/rows.py').read(), 'rows.py', 'exec')" && python3 $W/rows.py "$W"
