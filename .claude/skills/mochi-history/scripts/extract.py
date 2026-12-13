#!/usr/bin/env python3
"""Turn local agent and shell history into flow run records.

  extract.py summary [--days N]            per-workspace command signatures, for review
  extract.py records [--map MAP] [--days N]  JSONL execution records for the mapped commands

A workspace maps commands to its executables in mochi-history.json at its root:
  [{"match": "^dev/scripts/worktree\\.sh create$", "ref": "start ws/task"}]
`match` is a regex over the command signature that `summary` prints.

mochi and flow invocations are never imported: mochi recorded them when they ran.

Sources: Claude Code transcripts (~/.claude/projects), Codex sessions (~/.codex/sessions) and
~/.zsh_history. Only Claude transcripts record each command's outcome, so only they produce run
records; the others count toward the summary. Commands that look like they carry secrets are
dropped before anything else sees them.
"""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

HOME = Path.home()
ROOTS = [Path(p) for p in os.environ.get('WORKTREE_ROOTS', f'{HOME}/workspaces:{HOME}/dev').split(':')]
SECRET = re.compile(
    r'(?i)(passw(or)?d|secret|token|api[_-]?key|authorization:|bearer\s|private[_-]?key|'
    r'AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abpr]-|sk-[A-Za-z0-9_-]{20,}|'
    r'(^|[;&|(]\s*)export\s)')
# A credential-shaped word: long, mixing letters and digits, not a path and not a commit hash.
TOKEN = re.compile(r'(?<![\w/.~-])(?=[\w+=-]*\d)(?=[\w+=-]*[A-Za-z])[\w+=-]{32,}(?![\w/.-])')


def secret_shaped(command):
    if SECRET.search(command):
        return True
    return any(not re.fullmatch(r'[0-9a-f]{7,64}', m.group()) for m in TOKEN.finditer(command))
MOCHI_CLIS = {'mochi', 'flow', 'devmochi', 'devflow'}
# CLI commands that are not executable verbs
MOCHI_BUILTINS = {
    'ai', 'browse', 'cache', 'cli', 'completion', 'config', 'container', 'desktop', 'digest',
    'discover', 'exec', 'executable', 'favorite', 'help', 'license', 'logs', 'log', 'history',
    'mcp', 'onboard', 'schema', 'search', 'secret', 'session', 'sessions', 'stats', 'sync',
    'telemetry', 'template', 'trust', 'vault', 'views', 'workspace', 'ws', 'worktree', 'version'}
WORKSPACE_PATHS = {}
WRAPPERS = {'sudo', 'timeout', 'time', 'env', 'nohup', 'command', 'exec'}


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ''


def normalize_remote(url):
    url = re.sub(r'^[a-z+]+://', '', url.strip())
    url = re.sub(r'^[^@/]+@', '', url).replace(':', '/', 1)
    return re.sub(r'\.git$', '', url).rstrip('/')


def workspaces():
    """(name, prefixes) for each registered workspace: its own path plus local clones of its remote."""
    cli = 'mochi' if run('sh', '-c', 'command -v mochi') else 'flow'
    data = json.loads(run(cli, 'workspace', 'list', '-o', 'json') or '{}')
    entries = data.get('workspaces', data) if isinstance(data, dict) else data
    clones = {}
    for root in ROOTS:
        for top, dirs, _ in os.walk(root):
            depth = len(Path(top).relative_to(root).parts)
            if '.git' in dirs:
                remote = run('git', '-C', top, 'remote', 'get-url', 'origin')
                if remote:
                    clones.setdefault(normalize_remote(remote), []).append(Path(top))
                dirs[:] = []  # a repo's own tree holds no further clones worth finding
            elif depth >= 4:
                dirs[:] = []
            else:
                dirs[:] = [d for d in dirs if not d.startswith('.') and d != 'node_modules']
    out = []
    for e in entries:
        remote = e.get('gitRemote') or (e.get('workspace') or {}).get('gitRemote', '')  # mochi flattens, flow nests
        prefixes = [Path(e['path'])]
        for clone in clones.get(normalize_remote(remote), []) if remote else []:
            prefixes += [clone, Path(f'{clone}-worktrees'), clone / '.claude/worktrees']
        out.append((e['name'], [str(p) for p in prefixes]))
        WORKSPACE_PATHS[e['name']] = Path(e['path'])
    return out


def owner(cwd, table):
    best = None
    for name, prefixes in table:
        for p in prefixes:
            if (cwd == p or cwd.startswith(p + '/')) and (best is None or len(p) > len(best[1])):
                best = (name, p)
    return best


SUBWORD = re.compile(r'^[a-z][a-z0-9:_-]*$')
# CLIs whose first two words name the operation (gh pr view, kubectl get pods)
TWO_LEVEL = {'gh', 'aws', 'kubectl', 'docker', 'indeploy', 'gcloud', 'helm', 'mise', 'just'}
SHELLS = {'bash', 'sh', 'zsh'}
UV_VALUE_FLAGS = {'--with', '-w', '--python', '-p', '--project', '--directory', '--extra', '--group', '--env-file'}
CONTROL = {'cd', 'pushd', 'popd', 'echo', 'printf', 'true', 'false', 'set', 'source', '.', 'for', 'while',
           'if', 'then', 'do', 'done', 'fi', 'until', 'else', 'export', 'unset', 'sleep', 'wait', 'read', 'local'}


def signature(command, base):
    """A short, stable form of a command: program plus subcommand, paths relative to the repo."""
    for part in re.split(r'\s*(?:&&|\|\||;|\|)\s*', command.strip()):
        try:
            words = shlex.split(part.split('<<')[0])
        except ValueError:
            words = part.split('<<')[0].split()
        while words and (re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', words[0]) or words[0] in WRAPPERS
                         or words[0].startswith('-') or re.match(r'^\d+[smh]?$', words[0])):
            words = words[1:]
        if words and words[0] in SHELLS and len(words) > 1 and not words[1].startswith('-'):
            words = words[1:]
        if not words or words[0] in CONTROL:
            continue
        words = [w[len(base) + 1:] if base and w.startswith(base + '/') else w for w in words]
        words = [re.sub(rf'^{re.escape(str(HOME))}', '~', w) for w in words]
        prog, rest = words[0], words[1:]
        if prog in MOCHI_CLIS:
            return ' '.join(words[:3])
        if prog == 'git':  # global options that take a value
            while rest and rest[0] in ('-C', '-c', '--git-dir', '--work-tree'):
                rest = rest[2:]
        if prog == 'uv' and rest[:1] == ['run']:
            rest = rest[1:]
            while rest and rest[0].startswith('-'):
                rest = rest[2:] if rest[0] in UV_VALUE_FLAGS else rest[1:]
            if not rest:
                return 'uv run'
            prog, rest = rest[0], rest[1:]
        if prog.split('/')[-1].startswith('python'):
            while rest and rest[0].startswith('-') and rest[0] != '-m':
                rest = rest[1:]
            if rest[:1] == ['-m'] and len(rest) > 1:
                return f'python -m {rest[1]}'
            if rest and rest[0].endswith('.py'):
                prog, rest = rest[0], rest[1:]
            else:
                return 'python'
        subs = []
        for w in rest:
            if w.startswith('-'):
                continue
            if not SUBWORD.match(w):
                break
            subs.append(w)
            if len(subs) == (2 if prog in TWO_LEVEL else 1):
                break
        return ' '.join([prog] + subs)
    return ''


def ts(value):
    return dt.datetime.fromisoformat(value.replace('Z', '+00:00'))


def claude_commands(since):
    for path in (HOME / '.claude/projects').glob('*/*.jsonl'):
        uses = {}
        for line in path.open(errors='replace'):
            try:
                e = json.loads(line)
            except ValueError:
                continue
            msg = e.get('message') or {}
            content = msg.get('content') if isinstance(msg.get('content'), list) else []
            for c in content:
                if c.get('type') == 'tool_use' and c.get('name') == 'Bash':
                    uses[c['id']] = (e, c.get('input', {}).get('command', ''))
                elif c.get('type') == 'tool_result' and c.get('tool_use_id') in uses:
                    start, command = uses.pop(c['tool_use_id'])
                    if not start.get('timestamp') or ts(start['timestamp']) < since:
                        continue
                    text = c.get('content')
                    text = text if isinstance(text, str) else json.dumps(text)
                    result = e.get('toolUseResult') if isinstance(e.get('toolUseResult'), dict) else {}
                    code = re.search(r'Exit code (-?\d+)', text or '')
                    status = ('cancelled' if result.get('interrupted') else
                              'failed' if c.get('is_error') else 'completed')
                    yield {
                        'source': 'claude', 'client': 'claude-code', 'session': start.get('sessionId', ''),
                        'id': c['tool_use_id'], 'cwd': start.get('cwd', ''), 'command': command,
                        'started': start['timestamp'], 'completed': e.get('timestamp') or start['timestamp'],
                        'status': status, 'exitCode': int(code.group(1)) if code else (1 if status == 'failed' else 0)}


def codex_commands(since):
    for path in (HOME / '.codex/sessions').rglob('*.jsonl'):
        cwd, session = '', ''
        for line in path.open(errors='replace'):
            try:
                e = json.loads(line)
            except ValueError:
                continue
            p = e.get('payload') or {}
            if e.get('type') in ('session_meta', 'turn_context'):
                cwd, session = p.get('cwd', cwd), p.get('id', session) or session
            if p.get('type') == 'custom_tool_call' and p.get('name') == 'exec' and e.get('timestamp'):
                if ts(e['timestamp']) < since:
                    continue
                for m in re.finditer(r'cmd:\s*"((?:[^"\\]|\\.)*)"(?:[^}]*?workdir:\s*"((?:[^"\\]|\\.)*)")?', p.get('input', '')):
                    try:
                        command = json.loads(f'"{m.group(1)}"', strict=False)
                    except ValueError:
                        continue
                    yield {'source': 'codex', 'session': session, 'cwd': m.group(2) or cwd,
                           'command': command, 'started': e['timestamp']}


def zsh_commands(since):
    path = HOME / '.zsh_history'
    if not path.exists():
        return
    for line in path.read_bytes().decode(errors='replace').splitlines():
        m = re.match(r'^: (\d+):\d+;(.*)', line)
        if m and dt.datetime.fromtimestamp(int(m.group(1)), dt.timezone.utc) >= since:
            yield {'source': 'zsh', 'cwd': '', 'command': m.group(2),
                   'started': dt.datetime.fromtimestamp(int(m.group(1)), dt.timezone.utc).isoformat()}


def collect(days):
    since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days) if days else dt.datetime.min.replace(tzinfo=dt.timezone.utc)
    table = workspaces()
    dropped = 0
    for gen in (claude_commands(since), codex_commands(since), zsh_commands(since)):
        for c in gen:
            if not c['command'].strip() or secret_shaped(c['command']):
                dropped += 1
                continue
            hit = owner(c['cwd'], table)
            c['workspace'], base = (hit if hit else (None, ''))
            c['signature'] = signature(c['command'], base)
            if c['signature']:
                yield c
    print(f'dropped {dropped} empty or secret-shaped commands', file=sys.stderr)


def mochi_ref(sig, workspace):
    """The executable ref a mochi/flow invocation ran, or None for a built-in command."""
    words = sig.split()
    if len(words) < 2 or words[0] not in MOCHI_CLIS or words[1] in MOCHI_BUILTINS or not SUBWORD.match(words[1]):
        return None
    target = words[2] if len(words) > 2 else ''
    if '/' not in target and workspace:
        target = f'{workspace}/{target}'
    return f'{words[1]} {target}'.strip()


def summary(args):
    counts = {}
    for c in collect(args.days):
        key = (c['workspace'] or '(none)', c['signature'])
        s = counts.setdefault(key, {'workspace': key[0], 'signature': key[1], 'count': 0, 'sources': set(),
                                    'failed': 0, 'last': ''})
        s['count'] += 1
        s['sources'].add(c['source'])
        s['failed'] += c.get('status') == 'failed'
        s['last'] = max(s['last'], c['started'])
    rows = sorted(counts.values(), key=lambda r: (r['workspace'], -r['count']))
    for r in rows:
        if r['count'] >= args.min:
            r['sources'] = sorted(r['sources'])
            r['mochiRef'] = mochi_ref(r['signature'], r['workspace'] if r['workspace'] != '(none)' else None)
            print(json.dumps(r))


def records(args):
    commands = list(collect(args.days))  # also fills WORKSPACE_PATHS
    rules = []
    for name, path in WORKSPACE_PATHS.items():
        if (path / 'mochi-history.json').is_file():
            rules += [(name, re.compile(m['match']), m['ref']) for m in json.loads((path / 'mochi-history.json').read_text())]
    if args.map:
        rules += [(m['workspace'], re.compile(m['match']), m['ref']) for m in json.loads(Path(args.map).read_text())]
    written = 0
    for c in commands:
        if c['source'] != 'claude' or not c['workspace']:
            continue
        if c['signature'].split()[0] in MOCHI_CLIS:
            continue  # mochi recorded these itself when they ran
        ref = next((r for w, rx, r in rules if w == c['workspace'] and rx.search(c['signature'])), None)
        if not ref:
            continue
        started, completed = ts(c['started']), ts(c['completed'])
        label = c['command'].replace('\n', ' ')
        print(json.dumps({
            'id': 'import-' + hashlib.sha1(f"claude|{c['session']}|{c['id']}".encode()).hexdigest()[:24],
            'ref': ref, 'startedAt': started.isoformat(), 'completedAt': completed.isoformat(),
            'duration': max(0, int((completed - started).total_seconds() * 1e9)),
            'status': c['status'], 'exitCode': c['exitCode'],
            'error': f"exit code {c['exitCode']}" if c['status'] == 'failed' else '',
            'label': 'imported from claude: ' + (label[:117] + '...' if len(label) > 120 else label),
            'source': 'cli', 'clientName': c['client'], 'sessionId': c['session'], 'workingDir': c['cwd']}))
        written += 1
    print(f'{written} records', file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='mode', required=True)
    s = sub.add_parser('summary')
    s.add_argument('--days', type=int, default=0)
    s.add_argument('--min', type=int, default=3, help='hide signatures seen fewer times')
    r = sub.add_parser('records')
    r.add_argument('--map', help='extra rules, each with a workspace field')
    r.add_argument('--days', type=int, default=0)
    args = ap.parse_args()
    summary(args) if args.mode == 'summary' else records(args)


if __name__ == '__main__':
    main()
