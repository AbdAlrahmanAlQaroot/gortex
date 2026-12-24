#!/bin/bash
# Three tiny projects, with v0.64.14 and with the commit below this branch's own one: does one save lose links from code to its
# annotations (Java, Python), and does it mix up nested C# classes that have the same name?
set -uo pipefail
work=${RUNNER_TEMP:-/tmp}/annotations
mkdir -p "$work"
new=$(git rev-parse HEAD^) old=v0.64.14
git fetch -q --no-tags origin "refs/tags/$old:refs/tags/$old" 2> /dev/null
echo "$old, then $new"
cat > "$work/annot.py" <<'PY'
"""What does one save do to the links from code to its annotations, and to nested C# classes that have the same name?

annot.py <folder> <name>=<binary> ...

Three tiny projects, each with an index of its own per version. After every step the script asks the question that an
agent would ask, and reads the stored links.
"""
import json, os, pathlib, re, shutil, socket, sqlite3, subprocess, sys, time

P = pathlib.Path
JUNIT = '''package app;

import org.junit.jupiter.api.Test;

class %sTest {
    @Test
    void one() {
    }

    @Test
    void two() {
    }
}
'''
NESTED = '''namespace Samples
{
    public class %s
    {
        public class Person
        {
            public string Name() { return "%s"; }
        }

        public class Employee : Person
        {
            public string Title() { return Name(); }
        }
    }
}
'''
PYTHON = '''from app.deco import retry


@retry
def %s():
    pass
'''
PROJECTS = {
    'java': {f'src/app/{n}Test.java': JUNIT % n for n in ('First', 'Second', 'Third')},
    'python': {'app/deco.py': 'def retry(f):\n    return f\n', 'app/first.py': PYTHON % 'one', 'app/second.py': PYTHON % 'two'},
    'csharp': {'One.cs': NESTED % ('One', 'one'), 'Two.cs': NESTED % ('Two', 'two')},
}
# The files that are saved one after the other. Each save adds a comment line at the end of the file.
SAVES = {'java': ['src/app/FirstTest.java'] * 2 + ['src/app/SecondTest.java', 'src/app/ThirdTest.java'], 'python': ['app/first.py'] * 2 + ['app/second.py'], 'csharp': ['Two.cs', 'One.cs']}
SIGN = {'java': '//', 'python': '#', 'csharp': '//'}
# The name of the annotation, and what a complete list of its uses contains.
ASKED = {'java': ('Test', r'(\w+Test)\.java::(?:\w+Test\.)?(one|two)\b', 6), 'python': ('retry', r'(first|second)\.py::(one|two)\b', 2)}


def say(*a):
    print(*a, flush=True)


class Daemon:
    def __init__(self, root, binary, files):
        self.root, self.binary, self.repo = root, binary, root / 'repo'
        drop = ('GORTEX_', 'GIT_', 'XDG_', 'GITHUB_', 'RUNNER_', 'ACTIONS_')
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
        for folder in ('home', 'tmp', 'repo'):
            (root / folder).mkdir(parents=True)
        home, tmp = str(root / 'home'), str(root / 'tmp')
        self.env.update({k: home for k in ('HOME', 'XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'XDG_RUNTIME_DIR')})
        self.env.update({k: tmp for k in ('TMPDIR', 'TMP', 'TEMP')})
        self.env.update(GORTEX_DAEMON_SOCKET=str(root / 'd.sock'), GORTEX_DAEMON_PIDFILE=str(root / 'd.pid'), GORTEX_DAEMON_LOGFILE=str(root / 'daemon.log'),
                        GORTEX_AUTOSTART='0', GORTEX_POTION_DOWNLOAD='0')
        for name, text in files.items():
            (self.repo / name).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / name).write_text(text, encoding='utf-8', newline='\n')
        for a in (['init', '-q', '-b', 'start', '.'], ['add', '-A'], ['commit', '-q', '-m', 'start']):
            subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'commit.gpgsign=false', *a], cwd=self.repo, env=self.env, check=True)
        self.out = open(root / 'out.txt', 'a')
        self.start()
        if subprocess.run([binary, 'track', '--loading-wait', '10m', str(self.repo)], cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=self.out, timeout=700).returncode:
            self.fail('the project could not be indexed')
        self.rest()

    def start(self):
        self.p = subprocess.Popen([self.binary, 'daemon', 'start', '--backend-path', str(self.root / 'store.sqlite')], cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, stdout=self.out, stderr=self.out)
        begin = time.time()
        while not (self.probe() or {}).get('ready'):
            if time.time() - begin > 120 or self.p.poll() is not None:
                self.fail('the daemon did not get ready')
            time.sleep(.2)

    def probe(self):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(30)
        try:
            s.connect(str(self.root / 'd.sock'))
            f = s.makefile('rw')
            for m in ({'version': 1, 'mode': 'control', 'client': 'small-check'}, {'kind': 'probe'}):
                f.write(json.dumps(m) + '\n')
                f.flush()
                r = json.loads(f.readline() or '{}')
            return r.get('result')
        except (OSError, ValueError):
            return None
        finally:
            s.close()

    def fail(self, why):
        say('RESULT not valid:', why, (self.root / 'out.txt').read_text(errors='replace')[-2500:])
        os._exit(2)

    def busy(self):
        f = open(f'/proc/{self.p.pid}/stat').read().rsplit(')', 1)[1].split()
        return sum(map(int, f[11:15])) / os.sysconf('SC_CLK_TCK')

    def rest(self, seconds=8):
        """Waits until the daemon has used hardly any processor time for some seconds."""
        begin = calm = time.time()
        used = self.busy()
        while time.time() - calm < seconds and time.time() - begin < 180:
            time.sleep(1)
            before, used = used, self.busy()
            if used - before > .15 or not (self.probe() or {}).get('enriched'):
                calm = time.time()

    def stop(self):
        subprocess.run([self.binary, 'daemon', 'stop'], cwd=self.root, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        self.p.wait(120)

    def rows(self, sql):
        db = sqlite3.connect(f'file:{self.root}/store.sqlite?mode=ro', uri=True, timeout=30)
        found = db.execute(sql).fetchall()
        db.close()
        return found

    def call(self, tool, **arguments):
        r = subprocess.run([self.binary, 'call', tool, '--json', json.dumps(arguments), '--format', 'json'], cwd=self.repo, env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
        return r.stdout.strip() or r.stderr.strip()


def look(d, language, title):
    plain = lambda x: x.removeprefix('repo/')
    if language == 'csharp':
        for a, b, k, f, l in d.rows("SELECT from_id, to_id, kind, file_path, line FROM edges WHERE view_gen = 0 AND (kind = 'extends' OR to_id LIKE '%::Person' OR to_id LIKE '%::Employee') AND kind != 'defines' ORDER BY file_path, line, kind"):
            say(f'    stored: {plain(f)}:{l} {plain(a)} {k} {plain(b)}')
        for file in ('One.cs', 'Two.cs'):
            text = d.call('get_class_hierarchy', id=f'repo/{file}::Person')
            say(f'    asked for the class hierarchy of {file}::Person: names', sorted(set(re.findall(r'\w+\.cs::\w+', text))), '|', re.sub(r'\s+', ' ', text)[:700])
        return
    name, pattern, all_of_them = ASKED[language]
    nodes = d.rows(f"SELECT id, file_path FROM nodes WHERE view_gen = 0 AND id LIKE '%annotation::{language}::{name}'")
    stored = d.rows(f"SELECT from_id, file_path, line FROM edges WHERE view_gen = 0 AND kind = 'annotated' AND to_id LIKE '%annotation::{language}::{name}' ORDER BY 2, 3")
    asked = nodes[0][0] if nodes else f'annotation::{language}::{name}'
    text = d.call('find_usages', id=asked)
    uses = sorted({'.'.join(x) for x in re.findall(pattern, text)})
    say(f'RESULT {title} | uses of @{name}: {len(uses)} of {all_of_them} {uses} | stored links {len(stored)}: {[f"{plain(a)}:{l}" for a, _, l in stored]} | the node {[(i, plain(f)) for i, f in nodes]}')
    if len(uses) != all_of_them or title.endswith('new index'):
        say('    the answer:', re.sub(r'\s+', ' ', text)[:900])


def main():
    folder = P(sys.argv[1]).resolve()
    for language, files in PROJECTS.items():
        for name, binary in (x.split('=', 1) for x in sys.argv[2:]):
            say(f'######## {language}, {name}')
            d = Daemon(folder / f'{language}-{name}', binary, files)
            if language != 'csharp':
                say('    search for the name:', re.sub(r'\s+', ' ', d.call('search_symbols', query=ASKED[language][0], limit=5))[:700])
            look(d, language, f'{language}, {name}, new index')
            for n, file in enumerate(SAVES[language], 1):
                with open(d.repo / file, 'a', encoding='utf-8', newline='\n') as f:
                    f.write(f'{SIGN[language]} save {n}\n')
                time.sleep(4)
                d.rest()
                if language == 'csharp':
                    say(f'  {language}, {name}, save {n}: {file}')
                look(d, language, f'{language}, {name}, save {n}: {file}')
            d.stop()
            d.start()
            d.rest()
            if language == 'csharp':
                say(f'  {language}, {name}, after a restart')
            look(d, language, f'{language}, {name}, after a restart')
            d.stop()
            shutil.rmtree(d.root)


main()
PY
go mod download
for version in "$old" "$new"; do
  dir=$work/$version; mkdir -p "$dir"
  git worktree add -q --detach "$dir/src" "$version" && (cd "$dir/src" && go mod download && go build -o "$dir/gortex.exe" ./cmd/gortex 2> "$dir/build.txt") || { tail -20 "$dir/build.txt"; echo "RESULT BAD build of $version"; exit 2; }
  git worktree remove --force "$dir/src"
done
python3 "$work/annot.py" "$work/run" "v0.64.14=$work/$old/gortex.exe" "new=$work/$new/gortex.exe"
