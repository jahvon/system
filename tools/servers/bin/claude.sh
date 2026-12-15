#!/bin/sh
# Sets up and runs persistent Remote Control servers on a server, one per workspace in its registry entry.
# Each is a systemd user service running tmux, so it starts at boot and survives disconnects. New
# sessions can be started on it, each in its own worktree, from the desktop app, claude.ai, or mobile.
# Servers run in auto mode. Workspaces in the server's claudeBypass list also get a <ws>-bypass server,
# because Remote Control sessions can't be switched into bypass from the app.
# Without a workspace, acts on all of them; connect takes the first.
#   usage: claude.sh <install|start|status|connect|stop> <server> [workspace]
set -eu
SERVERS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$SERVERS_DIR/lib/registry.sh"

action="${1:-}"
name=$(reg_require_server "${2:-}")

workspaces() { N="$name" yq -r '(.servers[env(N)].workspaces // [])[]' "$INVENTORY"; }
bypassed() { N="$name" yq -r '(.servers[env(N)].claudeBypass // [])[]' "$INVENTORY"; }
git_for() { W="$1" yq -r '.workspaces[env(W)].git' "$INVENTORY"; }
# The registry's checkout, else ~/workspaces/<host>/<owner>/<repo> from the git URL. ~ is left for the server.
checkout_for() {
    W="$1" yq -r '.workspaces[env(W)].checkout // ""' "$INVENTORY" | grep . \
        || git_for "$1" | sed -E 's|^git@([^:]+):|\1/|; s|^https?://||; s|\.git$||; s|^|~/workspaces/|'
}

[ -n "$(workspaces)" ] || { echo "'$name' has no workspaces in the registry" >&2; exit 2; }
if [ -n "${3:-}" ]; then
    workspaces | grep -qxF "$3" || { echo "'$3' isn't one of $name's workspaces: $(workspaces | tr '\n' ' ')" >&2; exit 2; }
    targets="$3"
else
    targets=$(workspaces)
fi
for ws in $(bypassed); do
    workspaces | grep -qxF "$ws" || { echo "claudeBypass lists '$ws', which isn't one of $name's workspaces" >&2; exit 2; }
done
# Unit suffixes: claude-<ws> for every target, plus claude-<ws>-bypass for bypassed ones.
units() {
    for ws in $targets; do
        echo "$ws"
        if bypassed | grep -qxF "$ws"; then echo "$ws-bypass"; fi
    done
}

# Remote snippets run under sh, so zsh's special variables don't apply.
remote() { ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" 'sh -s' -- "$@"; }
preamble='set -eu; export PATH="$HOME/.local/bin:/usr/local/bin:$PATH" XDG_RUNTIME_DIR="/run/user/$(id -u)"'

case "$action" in
    install)
        all=false; [ -z "${3:-}" ] && all=true
        set --
        for u in $(units); do
            ws=${u%-bypass}
            mode=auto; [ "$u" = "$ws" ] || mode=bypassPermissions
            set -- "$@" "$u" "$(checkout_for "$ws")" "$(git_for "$ws")" "$mode"
        done
        remote "$all" "$@" <<EOF
$preamble
# First whether every workspace is being installed, then fours: unit suffix, checkout, git URL, permission mode.
expand() { printf '%s' "\$1" | sed "s|^~|\$HOME|"; }
all=\$1; shift
args="\$*"
bypass=false
while [ \$# -ge 4 ]; do
    [ "\$4" = bypassPermissions ] && bypass=true
    checkout=\$(expand "\$2")
    if [ -d "\$checkout/.git" ]; then
        echo "[OK] \$1 checkout at \$checkout"
    elif [ -d "\$checkout" ] && [ -n "\$(ls -A "\$checkout")" ]; then
        echo "[ERROR] \$checkout has files but isn't a git repo" >&2
        exit 1
    else
        GIT_TERMINAL_PROMPT=0 git clone -q "\$3" "\$checkout"
        echo "[DONE] cloned \$3"
    fi
    shift 4
done
set -- \$args

# Auto mode by default. Ad hoc flow commands are denied, through flow or mochi, because project settings
# pre-approve them; deny rules still hold in bypass. Bypass servers run unattended, so the dialog that
# confirms bypass mode is pre-accepted on servers that have them.
# With mochi installed, agent-framework hides the project flow server in favor of mochi's, so only approve it without mochi.
overlay="\$HOME/.claude/settings.overlay.json"
[ -f "\$overlay" ] || echo '{}' > "\$overlay"
mochi=false
{ command -v mochi || [ -x "\$HOME/.mochi/bin/mochi" ]; } >/dev/null 2>&1 && mochi=true
tmp=\$(mktemp)
jq --argjson mochi "\$mochi" --argjson bypass "\$bypass" '.permissions.defaultMode = "auto"
    | if \$bypass then .skipDangerousModePermissionPrompt = true else . end
    | .permissions.deny = (((.permissions.deny // []) + [("flow", "mochi") as \$s | "run_command", "run_python", "run_executable" | "mcp__\(\$s)__\(.)"]) | unique)
    | if \$mochi then .enabledMcpjsonServers = ((.enabledMcpjsonServers // []) - ["flow"])
      else .enabledMcpjsonServers = (((.enabledMcpjsonServers // []) + ["flow"]) | unique) end' \
    "\$overlay" > "\$tmp" && mv "\$tmp" "\$overlay"
echo "[DONE] permission mode: auto\$([ "\$bypass" = true ] && echo ', bypass servers allowed'), ad hoc flow and mochi commands denied, \$([ "\$mochi" = true ] && echo 'mochi MCP in use' || echo 'flow MCP approved')"

af=\$(flow workspace list -o json | jq -r '.workspaces[] | select(.name == "agent-framework") | .path')
if [ -n "\$af" ]; then
    (cd "\$af" && flow update agent:global 2>&1 | tail -2)
    echo "[DONE] agent-framework at \$(git -C "\$af" log --oneline -1 | cut -c1-60)"
else
    echo "[WARN] agent-framework isn't registered; run flow update server:workspaces"
fi

system=\$(flow workspace list -o json | jq -r '.workspaces[] | select(.name == "system") | .path')
mkdir -p "\$HOME/.claude/skills"
for skill in "\$system"/.claude/skills/*/; do
    ln -sfn "\${skill%/}" "\$HOME/.claude/skills/\$(basename "\$skill")"
done
echo "[DONE] linked system skills"

[ -f "\$HOME/.tmux.conf" ] || printf 'set -g mouse on\nset -g history-limit 50000\n' > "\$HOME/.tmux.conf"

# Trust is per project and isn't inherited from a parent, so mark every repo in the workspace directory.
# The user chose to trust everything there. Stop every Claude server first, because Claude rewrites this file.
running=\$(systemctl --user list-units --plain --no-legend --state=active 'claude-*.service' | cut -d' ' -f1)
for unit in \$running; do systemctl --user stop "\$unit"; done
tmux ls -F '#S' 2>/dev/null | grep '^claude-' | xargs -r -n1 tmux kill-session -t
sleep 1
cp -p "\$HOME/.claude.json" "\$HOME/.claude.json.bak-trust"
find "\$HOME/workspaces" -maxdepth 6 -type d -name .git -prune 2>/dev/null | sed 's|/.git\$||' | jq -R . | jq -s . > "\$tmp"
jq --slurpfile dirs "\$tmp" 'reduce \$dirs[0][] as \$d (.; .projects[\$d].hasTrustDialogAccepted = true)' "\$HOME/.claude.json" > "\$tmp.new"
mv "\$tmp.new" "\$HOME/.claude.json"
chmod 600 "\$HOME/.claude.json"
echo "[DONE] trusted \$(jq length "\$tmp") repos under ~/workspaces"
rm -f "\$tmp"

# Waits for claude.ai first, because Remote Control doesn't retry if the network isn't up when Claude starts.
# Restarts the server if it exits; it gives up after about 10 minutes offline.
# No session is pre-created, so idle servers don't each hold a Claude process.
mkdir -p "\$HOME/.config/systemd/user"
units=
while [ \$# -ge 4 ]; do
ws=\$1 checkout=\$(expand "\$2") unit=claude-\$1 mode=\$4
# Bypass sessions are named <host>-bypass-… so they stand apart from auto ones in the session list.
prefix=\$(hostname); [ "\$mode" = bypassPermissions ] && prefix="\$prefix-bypass"
cat > "\$HOME/.config/systemd/user/\$unit.service" <<UNIT
[Unit]
Description=Claude Code Remote Control server for \$ws

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PATH=\$HOME/.local/bin:\$HOME/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/bin/tmux new-session -d -s \$unit -c \$checkout "zsh -lc 'until curl -s -o /dev/null -m 5 https://claude.ai; do sleep 5; done; while true; do claude remote-control --name \$ws --remote-control-session-name-prefix \$prefix --spawn worktree --capacity 8 --no-create-session-in-dir --permission-mode \$mode; sleep 5; done'"
ExecStop=/usr/bin/tmux kill-session -t \$unit

[Install]
WantedBy=default.target
UNIT
units="\$units \$unit.service"
shift 4
done
# A workspace taken off claudeBypass loses its bypass server.
if [ "\$all" = true ]; then
    for f in "\$HOME"/.config/systemd/user/claude-*-bypass.service; do
        [ -f "\$f" ] || continue
        case " \$units " in *" \$(basename "\$f") "*) continue ;; esac
        systemctl --user disable --now "\$(basename "\$f")" 2>/dev/null || true
        rm -f "\$f"
        running=\$(printf '%s\n' \$running | grep -vxF "\$(basename "\$f")" || true)
        echo "[DONE] removed \$(basename "\$f" .service)"
    done
fi
systemctl --user daemon-reload
systemctl --user enable \$units 2>&1 | grep -v '^Created symlink' || true
# Start what was installed, and restart what was stopped for the trust edit.
systemctl --user start \$units \$running
echo "[DONE] running:\$units \$running (start at boot; linger: \$(loginctl show-user "\$(id -un)" -p Linger --value))"
jq -c '{defaultMode: .permissions.defaultMode, skipDangerousModePermissionPrompt, attribution: .attribution}' "\$HOME/.claude/settings.json"
EOF
        ;;
    start)
        remote $(units) <<EOF
$preamble
for ws in "\$@"; do
    unit=claude-\$ws
    systemctl --user cat "\$unit.service" >/dev/null 2>&1 || { echo "[ERROR] \$unit isn't installed. Run: flow install server:claude $name" >&2; exit 1; }
    if systemctl --user is-active --quiet "\$unit.service"; then
        echo "[OK] \$unit is already running"
    else
        systemctl --user start "\$unit.service"
        echo "[DONE] started \$unit"
    fi
done
EOF
        ;;
    status)
        remote $(units) <<EOF
$preamble
down=0
for ws in "\$@"; do
    unit=claude-\$ws
    echo "== \$unit service: \$(systemctl --user is-active "\$unit.service" 2>&1 || true) enabled: \$(systemctl --user is-enabled "\$unit.service" 2>&1 || true)"
    if ! tmux has-session -t "\$unit" 2>/dev/null; then
        echo "\$unit is not running"
        down=1
        continue
    fi
    tmux capture-pane -p -t "\$unit" | grep -v '^ *\$' | tail -6
done
exit \$down
EOF
        ;;
    connect)
        open_interactive "ssh -t $name tmux attach -t claude-$(printf '%s\n' $targets | head -1)"
        ;;
    stop)
        remote $(units) <<EOF
$preamble
for ws in "\$@"; do
    systemctl --user stop "claude-\$ws.service" && echo "[DONE] stopped claude-\$ws. It starts again at the next boot."
done
EOF
        ;;
    *)
        sed -n 5p "$0" >&2
        exit 2
        ;;
esac
