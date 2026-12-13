---
name: mochi-history
description: Seed mochi's run history, search ranking and task list from this machine's Claude Code, Codex and shell history, so a new mochi user starts with a useful base. Use when asked to import, backfill or seed mochi history, after setting mochi up on a machine, or when a workspace's frequent commands have no task yet.
---

# Import local history into mochi

Mochi learns from its run history: search ranks tasks by how often and recently they ran, and
stats and insights come from the same records. This skill backfills that history from commands
already run on this machine, and turns frequent commands that no task covers into tasks. Run it
once per machine; the history store is local.

Everything runs through the `system` workspace's `mochi:history` executables. Prefix refs with
`system/` outside the system repo (`flow scan system/mochi:history`).

## How flow stores runs

This is flow's public storage format (`pkg/store` in flowexec/flow); mochi uses the same file.

- `store.db` in flow's cache dir (`$FLOW_CACHE_DIR`, else the OS cache dir + `/flow`) is a
  bbolt database. Bucket `history` holds one sub-bucket per executable ref (`verb ws/ns:name`).
  Each value is a JSON `ExecutionRecord`, keyed by run ID: `ref`, `startedAt`, `completedAt`,
  `duration` (ns), `status` (`completed|failed|cancelled`), `exitCode`, `error`, `label`,
  `source` (`cli|desktop|mcp`), `clientName`, `sessionId`, `workingDir`.
- Flow locks the file per transaction, so writing while mochi runs is safe.
- Search, `mochi stats` and per-task `mochi logs <ref>` read every record. Cross-task listings
  (`mochi logs`, `--session`) load only the newest 10 runs per task, so most imported runs
  won't show there. That's expected.

Imported records use IDs starting `import-` derived from the transcript, so re-importing
replaces them and `remove mochi:history` takes out exactly those. `import` copies the store to
`<cache>/history-backups/` first. `scripts/store` refuses to write when existing records lack
the fields above; if it does, flow changed its layout, so stop and re-read `pkg/store`.

## What gets imported

| Source | Used for |
| --- | --- |
| Claude Code transcripts (`~/.claude/projects`) | Runs, with real outcome, duration and session |
| Codex sessions (`~/.codex/sessions`) | Review only: they record no exit codes |
| `~/.zsh_history` | Review only: no exit codes |

- A command becomes a run only when its workspace's `mochi-history.json` maps it to an
  executable that wraps exactly that command. It's labeled `imported from claude: <command>`,
  with `source: cli` and `clientName: claude-code`, as mochi records Claude's own CLI runs.
- `mochi`/`flow` invocations are never imported: mochi recorded them when they ran.
- Commands that look like they carry credentials (`export`, token/password words, long
  token-shaped strings) are dropped before anything sees them.
- A command belongs to a workspace when its directory is in the workspace or in a local clone
  (or worktree) of the workspace's git remote.

## Procedure

1. **Check the store.** `flow check system/mochi:history`. Stop on a layout error.
2. **Discover tasks.** For each workspace that will be reviewed, preview with
   `mochi discover <ws> --dry-run`, then run `mochi discover <ws>` to add Make, just, npm,
   script and workflow tasks. Discover scans the workspace's own directory, so a task
   workspace bound to a separate checkout gets nothing from it; its curated tasks are the
   base. Never `mochi workspace add` a repo just to discover it: that writes a `flow.yaml`
   into the repo. Ask first.
3. **Scan.** `flow scan system/mochi:history -- --min 5` prints one JSON line per command
   signature (program plus subcommand) with workspace, count, failures and sources.
4. **Map.** For each frequent signature, find an executable (curated or discovered) whose
   command runs exactly that program and subcommand: read it with `get_executable` or the
   flowfile. Add a rule to that workspace's `mochi-history.json` at its root:
   `[{"match": "^dev/scripts/build\\.sh run$", "ref": "build ws/app"}]` (`match` is a regex
   over the signature). Leave out near-misses; a wrong mapping skews that task's stats.
5. **Propose new tasks.** List frequent, task-shaped signatures with no executable: count,
   failure rate, what they do. Skip one-off utilities (`grep`, `sed`, `git status`). Create
   only the ones the user approves, following the workspace's own conventions and skills
   (`flow:flow-authoring`), then map them.
6. **Commit** `mochi-history.json` and any new tasks in the workspace's repo, the way that
   repo takes changes, so other machines reuse the mapping.
7. **Import.** `flow import system/mochi:history`. Confirm with `flow check system/mochi:history`,
   `mochi stats` and `mochi search`.

To take it back: `flow remove system/mochi:history` (imported runs only), or restore a backup
from `history-backups/` while mochi is closed.
