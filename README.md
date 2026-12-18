# Jahvon's Development Workspace

Personal development environment and productivity tools managed with ([flow](https://flowexec.io)).

## Organization

- `dev/` - Development Tools
- `tools/` - System & Editor Tools
- `productivity/` - Personal Productivity

## Shell

- zsh with powerlevel10k, zsh-autosuggestions, and zsh-syntax-highlighting (no framework)
- Language versions (node, go, ruby) come from [mise](https://mise.jdx.dev) shims, so they are on
  `PATH` in non-interactive shells too (flow/mochi executables)
- Dotfiles in `tools/dotfiles/templates/` are **symlinked** into `~`; edit them here. Machine-specific
  settings go in `~/.zshrc.local` / `~/.zshenv.local`
- `devflow` / `devmochi` run the local dev builds from `$FLOWEXEC/flow` and `$FLOWEXEC/mochi`
- Colors follow Everforest Dark on mochi's `#1A1E20` ground: iTerm profiles in
  `tools/preferences/iterm/`, the p10k prompt, and fzf
- Jump around with `cd <repo>` from anywhere, named dirs (`~mochi`, `~flow`, `~ico`, `~kube`,
  `~system`, `~notes`, `~ws`), or `ws [query]` to pick any repo with fzf

## New machine

```bash
# macOS (auto-detected)
curl -fsSL https://raw.githubusercontent.com/jahvon/system/main/tools/bootstrap.sh | sh

# Linux server: shell setup, mise tools, and completions, without Docker.
# The GIT_* vars skip the prompts, which is needed when there is no terminal.
curl -fsSL https://raw.githubusercontent.com/jahvon/system/main/tools/bootstrap.sh \
  | GIT_USER_NAME="..." GIT_USER_EMAIL="..." GITHUB_USER="..." BOOTSTRAP_TARGET=ubuntu-server sh
```

Re-running either command is safe, and it's how you update an existing machine.

## Common Commands

```bash
# Keep a machine current
flow update system                  # pull, packages, dotfiles, mise, flow CLI, Claude setup
flow check system:shell             # startup time, linked dotfiles, mise tools, completions

# Setup pieces
flow apply dotfiles:dotfiles        # plugins, symlinks, mise tools
flow show dotfiles:                 # what is linked where
flow install packages:completions   # regenerate flow/mochi zsh completions
flow install packages:homebrew      # brew bundle from tools/packages/Brewfile
flow setup containers:colima        # Colima as the docker runtime, started at login
flow build containers:images        # images for Mochi's container profiles; versions from mise.toml
flow apply containers:profiles      # save the go/node/terraform/aws/dev profiles in Mochi
flow run bootstrap:ubuntu-server    # Linux server setup from an existing checkout
flow install rust                   # opt-in Rust toolchain via mise
flow install opencode               # opt-in opencode CLI via mise
flow publish github:action-release  # in an action repo: release vX.Y.Z and move v1 (--dry-run first)
flow install claude:setup           # Claude Code + agent-framework (CLAUDE.md, settings, plugins)
flow apply claude:repo-plugins      # workspace plugins scoped to their target repos' checkouts (check/remove too)
flow scan mochi:history             # seed mochi's run history from local agent history: scan, import, check, remove
flow install preferences:iterm      # Everforest iTerm profiles (shell, flow library, k9s)
flow migrate flow:vault -- --target=op --to=<vault>   # copy a flow vault into 1Password/AWS SSM (dry run first)

# Separate identities (e.g. a work GitHub account) scoped to a directory; see "Identity profiles"
flow apply identity:profiles        # git, SSH alias, gh config, Claude settings for each profile root
flow check identity:profiles        # verify nothing personal applies under the root, and vice versa

# Worktrees (every repo under ~/workspaces and ~/dev; dry run unless --apply=true)
flow list worktrees
flow new worktree <name> -- --branch=feat/x    # run inside a repo; lands in .claude/worktrees/
flow update worktrees -- --apply=true          # sync .claude/settings.local.json both ways
flow clean worktrees -- --apply=true           # remove merged worktrees and stale Claude project dirs

# Disk (dry run unless --apply=true; setup installs an hourly low-space alert and a Monday 10:00 clean)
flow clean disk -- --apply=true     # Go/Homebrew/uv caches, old Docker images, Colima disk trim, merged worktrees
flow check disk                     # free space; notifies under 15%
flow setup disk                     # macOS launchd agents for both

# Go
flow build go:module                # also test/lint go:module; run from the module directory
flow install go:tools               # gopls, dlv, mockgen, linters, codegen
flow template generate <name> --template module   # new Go module scaffold

# Agent coordinator (devbox): agent-ready Linear tickets -> author -> independent review -> git:ship,
# plus safe Dependabot PRs. Settings in tools/agents/coordinator.yaml; state in
# ~/.local/state/agent-coordinator. Never tags or releases.
flow run agents:coordinator -- --dry-run=true   # what the next pass would pick
flow run agents:coordinator -- --ticket=DEV-51  # one supervised pass on a single ticket
flow run agents:dependabot -- --dry-run=true    # which Dependabot PRs would merge or wait on you
flow show agents:coordinator                    # running, pending, has run, running log
flow setup agents:coordinator -- --enable=true  # systemd timer at the `schedule` times (09:00, 15:00 ET)

# Editors and notes
flow open vscode
flow open jetbrains:goland
flow create daily
```

## Identity profiles

A profile gives every checkout under one directory its own identity. It is a file,
`~/.config/system/profiles/<name>.env`, kept on each machine (format in `tools/profiles/profile.sh`).
It holds no secrets but never goes in this repo. Under the profile's root:

- git uses the profile's name and email (`includeIf gitdir`). The profile's GitHub owners are
  rewritten to a `github-<profile>` SSH alias that offers only the profile's key, and no
  credential helper applies there.
- The SSH key stays in 1Password. On macOS the 1Password agent serves it. On Linux it is read with
  the profile's own service account token, kept at `~/.config/op/<profile>-service-account-token`.
- `gh` uses `~/.config/gh-<profile>`, through a zsh hook for shells and Claude settings for agents.
- Claude Code keeps the checkout's own `.mcp.json` servers, turns off claude.ai connectors, and
  denies every other MCP server unless the profile allows it. Worktrees inherit these settings
  from their main checkout.

`flow update system` re-applies profiles. `apply` prints any manual step still missing.
